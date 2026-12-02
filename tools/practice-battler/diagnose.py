#!/usr/bin/env python3
"""Diagnose recorded bot battles: what the bot believed, what it decided and why, and where a loss came from.

    diagnose.py <session folder>…      writes diagnosis.md + diagnosis.json into each session, prints a summary

Reads a session's decisions.jsonl (beliefs at each observation and input), shadow.json (the live calls with their
decider and scored options; replay-shadow.json, recomputed by `bin/replay`, when the live one is missing), team.json,
opponents.json and the game master. Nothing here sees hidden state: checks compare beliefs with what the screen later
showed, so a flag is a lead to look at in the frames, not a proven error.
"""
import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import re
import sys
import unicodedata

ROOT = Path(__file__).resolve().parents[2]
GAMEMASTER = ROOT/'PokeParty/Resources/seed_gamemaster.json'
# Cyrillic/Greek lookalikes Vision sometimes returns for Latin names (SwitchTracker.latinLookalikes).
LOOKALIKES = str.maketrans('АВЕКМНОРСТХаеорсухіјΑΒΕΗΙΚΜΝΟΡΤΧΥΖ', 'ABEKMHOPCTXaeopcyxijABEHIKMNOPTXYZ')
# A shield count or HP level rising by more than this between readings is not something the game does.
HP_RISE = .15
# Perception flags this close before a faint of ours or the game turning lost are tied to it.
LEAD_WINDOW = 15
# Rollout scores closer than this are within sampling noise (BattleAdvisor.rolloutMargin is 0.03).
CLOSE_MARGIN = .03


def name_key(name):
    """Letters only, lookalikes mapped to Latin: "Hо-Оh" and "Ho-Oh", "Shellos41" and "Shellos" compare equal."""
    if not name:
        return ''
    name = unicodedata.normalize('NFKD', name.translate(LOOKALIKES))
    return re.sub(r'[^a-z]', '', name.lower())


def move_key(name):
    return re.sub(r'[^a-z]', '', (name or '').lower())


def load_moves(path=GAMEMASTER):
    moves = json.loads(path.read_text())['moves']
    by_id = {m['moveId']: m for m in moves}
    by_name = {move_key(m.get('name', m['moveId'])): m for m in moves}
    by_name.update({move_key(m['moveId']): m for m in moves})
    return by_id, by_name


def read_jsonl(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()] if path.exists() else []


def load_session(folder):
    folder = Path(folder)
    frames = read_jsonl(folder/'decisions.jsonl')
    trace_path = next((p for p in [folder/'shadow.json', folder/'replay-shadow.json'] if p.exists()), None)
    trace = json.loads(trace_path.read_text()) if trace_path else None
    load = lambda name: json.loads((folder/name).read_text()) if (folder/name).exists() else []
    outcomes = [f['outcome'] for f in frames if f.get('outcome')]
    return dict(name=folder.name, folder=folder, frames=frames,
                observations=[f for f in frames if f['source'] == 'observation'],
                trace=trace, traceSource=trace_path.name if trace_path else None,
                team=load('team.json'), opponents=load('opponents.json'),
                outcome=outcomes[-1] if outcomes else None)


def timeline(observations):
    """State changes worth reading: who's out, shields and Pokémon left per side."""
    events, last = [], {}
    for f in observations:
        s = f['state']
        now = dict(mine=name_key(s.get('myName')), theirs=name_key(s.get('opponent')),
                   myShields=s.get('myShields'), theirShields=s.get('opponentShields'),
                   myAlive=s.get('myAlive'), theirAlive=s.get('opponentAlive'))
        for key, value in now.items():
            if value in (None, '') or last.get(key) == value:
                continue
            if key in last:
                events.append(dict(t=f['t'], what=key, before=last[key], after=value,
                                   myName=s.get('myName'), opponent=s.get('opponent')))
            last[key] = value
    return events


def perception_flags(observations, moves_by_id, opponents):
    """Readings that contradict the game's rules, and beliefs the screen later contradicted."""
    flags = []
    lowest = {}
    hp_seen, low_since = {}, {}
    for f in observations:
        s, t = f['state'], f['t']
        for side, key in [('our', 'myShields'), ('their', 'opponentShields'), ('our', 'myAlive'), ('their', 'opponentAlive')]:
            value = s.get(key)
            if value is None:
                continue
            if key in lowest and value > lowest[key]:
                flags.append(dict(t=t, kind='count-rose', detail=f'{side} {key} {lowest[key]} → {value}'))
            lowest[key] = min(lowest.get(key, value), value)
        for side, name, hp in [('our', s.get('myName'), s.get('myHP')), ('their', s.get('opponent'), s.get('opponentHP'))]:
            key = (side, name_key(name))
            if hp is None or not key[1]:
                continue
            before = hp_seen.get(key)
            if before is not None and hp - before[1] > HP_RISE and t - before[0] < 20:
                # The low value was believed from when it first appeared until this reading.
                flags.append(dict(t=t, kind='hp-rose', detail=f'{side} {name} {before[1]:.2f} → {hp:.2f} in {t - before[0]:.1f}s',
                                  wrongFrom=low_since.get(key, before[0])))
            if before is None or abs(hp - before[1]) > 1e-9:
                low_since[key] = t
            hp_seen[key] = (t, hp)
        for name in [s.get('myName'), s.get('opponent')]:
            if name and name != name.translate(LOOKALIKES):
                flags.append(dict(t=t, kind='name-lookalike', detail=name))
    # Their throws at us: did we believe they could afford one? (Shield offers carry the energy before the throw.)
    costs = {name_key(o['speciesName']): sorted(moves_by_id[m]['energy'] for m in o['chargedMoveIds'] if m in moves_by_id)
             for o in opponents}
    return flags, costs


def throw_energy_checks(session, costs):
    """At each shield call, the opponent's believed energy before the throw against its cheapest known move."""
    checks = []
    trace = session['trace'] or {}
    obs = session['observations']
    for call in trace.get('calls', []):
        if call['kind'] != 'shield':
            continue
        state = nearest(obs, call['t'])
        if state is None:
            continue
        s = state['state']
        cheapest = (costs.get(name_key(s.get('opponent'))) or [None])[0]
        believed = s.get('opponentEnergy')
        if cheapest is None or believed is None:
            continue
        checks.append(dict(t=call['t'], opponent=s.get('opponent'), believed=round(believed, 1), cheapest=cheapest,
                           short=believed + 1e-9 < cheapest))
    return checks


def nearest(observations, t, before=True):
    best = None
    for f in observations:
        if before and f['t'] > t + .25:
            break
        best = f
    return best


def margin(call):
    """Best option's lead over the runner-up, for calls that scored alternatives on one scale."""
    options = call.get('options') or []
    if call.get('decider') == 'rollout' and call['kind'] in ('switch', 'forcedSwitch') and len(options) >= 2:
        scores = sorted((o['score'] for o in options), reverse=True)
        return scores[0] - scores[1]
    if call.get('decider') == 'rollout' and call['kind'] == 'shield':
        by_move = defaultdict(dict)
        for o in options:
            move, choice = o['label'].rsplit(' ', 1)
            by_move[move][choice] = o['score']
        gaps = [abs(v['shield'] - v['tank']) for v in by_move.values() if {'shield', 'tank'} <= v.keys()]
        return max(gaps) if gaps else None
    return None


def diagnose(session, moves_by_id):
    obs = session['observations']
    trace = session['trace'] or dict(calls=[], endgame=[], hpEstimates=[])
    events = timeline(obs)
    flags, costs = perception_flags(obs, moves_by_id, session['opponents'])
    energy = throw_energy_checks(session, costs)
    for check in energy:
        if check['short']:
            flags.append(dict(t=check['t'], kind='energy-undercount',
                              detail=f"{check['opponent']} threw at a believed {check['believed']} (cheapest move {check['cheapest']})"))
    calls = []
    for call in trace['calls']:
        item = {k: call.get(k) for k in ['t', 'kind', 'intended', 'reason', 'decider', 'human', 'agrees', 'net', 'netP']}
        item['margin'] = margin(call)
        item['close'] = item['margin'] is not None and item['margin'] < CLOSE_MARGIN
        # The bot was driving: a call it didn't carry out is an execution problem (or advice that changed too late).
        item['notExecuted'] = call.get('agrees') is False or (call.get('human') or '').startswith('tap didn')
        # Made while an HP belief was wrong (the screen soon showed far more HP than believed).
        item['onWrongHP'] = any(f['kind'] == 'hp-rose' and f['wrongFrom'] <= call['t'] <= f['t'] for f in flags)
        calls.append(item)
    faints = [e for e in events if e['what'] == 'myAlive' and e['after'] < e['before']]
    their_faints = [e for e in events if e['what'] == 'theirAlive' and e['after'] < e['before']]
    lost_at = None
    for e in trace.get('endgame', []):
        if e.get('winnable') is False and lost_at is None:
            lost_at = e['t']
        elif e.get('winnable') is True:
            lost_at = None
    decisive = [f['t'] for f in faints] + ([lost_at] if lost_at is not None else [])
    # A lost game's last faint isn't in the stream (the result screen comes first): its end counts too.
    if session['outcome'] == 'loss' and obs:
        decisive.append(next((f['t'] for f in session['frames'] if f.get('outcome')), obs[-1]['t']))
    for flag in flags:
        flag['nearDecisive'] = any(0 <= d - flag['t'] <= LEAD_WINDOW for d in decisive)
    last = obs[-1]['state'] if obs else {}
    causes = []
    if session['outcome'] == 'loss':
        if any(f['nearDecisive'] and f['kind'] != 'name-lookalike' for f in flags):
            causes.append('perception: a reading contradicted the rules or a belief shortly before a faint / the game turning lost')
        if any(c['onWrongHP'] for c in calls):
            causes.append('belief: a call was made while an HP belief was wrong')
        if any(c['notExecuted'] for c in calls):
            causes.append('execution: the bot did not carry out one of its own calls')
        if (last.get('myShields') or 0) == 0 and (last.get('opponentShields') or 0) > 0:
            causes.append(f"shields: none left for us, {last.get('opponentShields')} for them at the end")
        if lost_at is not None:
            causes.append(f'endgame: the search found no win con from {lost_at:.1f}s on (given its beliefs)')
        if any(c['close'] for c in calls):
            causes.append('close calls: some rollout decisions were within sampling noise')
        if not causes:
            causes.append('unexplained by these checks: candidate for the hindsight sim')
    by_decider = Counter((c['kind'], c['decider'] or 'built-in') for c in calls)
    return dict(session=session['name'], outcome=session['outcome'], traceSource=session['traceSource'],
                team=[m.get('speciesId') for m in session['team']], opponents=[o.get('speciesId') for o in session['opponents']],
                events=events, faints=[f['t'] for f in faints], theirFaints=[f['t'] for f in their_faints],
                noWinConFrom=lost_at, flags=flags, energyChecks=energy, calls=calls,
                deciders={f'{k} {d}': n for (k, d), n in sorted(by_decider.items())},
                inputs=Counter(f['source'] for f in session['frames'] if f['source'] != 'observation'),
                inputFailures=sum(f['source'] == 'inputFailed' for f in session['frames']),
                endShields=(last.get('myShields'), last.get('opponentShields')), causes=causes)


def markdown(d):
    lines = [f"# {d['session']}: {d['outcome'] or 'outcome unknown'}", '',
             f"Team {', '.join(d['team'])} vs {', '.join(d['opponents'])}. Calls from `{d['traceSource'] or 'no trace'}`.", '']
    if d['causes']:
        lines += ['## Likely causes', ''] + [f'- {c}' for c in d['causes']] + ['']
    lines += ['## Timeline', '']
    for e in d['events']:
        lines.append(f"- {e['t']:7.1f}s {e['what']}: {e['before']} → {e['after']} ({e['myName']} vs {e['opponent']})")
    lines += ['', '## Calls', '', '| t | kind | decider | intended | done | margin | reason |', '| --- | --- | --- | --- | --- | --- | --- |']
    for c in d['calls']:
        done = (c['human'] or '…') + (' ⚠︎' if c['notExecuted'] else '') + (' (wrong HP)' if c['onWrongHP'] else '')
        m = '' if c['margin'] is None else f"{c['margin']:.3f}" + (' close' if c['close'] else '')
        reason = (c['reason'] or '').replace('|', '/')
        lines.append(f"| {c['t']:.1f} | {c['kind']} | {c['decider'] or 'built-in'} | {c['intended']} | {done} | {m} | {reason} |")
    lines += ['', '## Perception flags', '']
    lines += [f"- {f['t']:7.1f}s {f['kind']}: {f['detail']}" + (' **(near a faint / lost position)**' if f['nearDecisive'] else '')
              for f in d['flags']] or ['- none']
    if d['noWinConFrom'] is not None:
        lines += ['', f"No win con from {d['noWinConFrom']:.1f}s (endgame search, under the bot's beliefs)."]
    return '\n'.join(lines) + '\n'


def summary(results):
    wins = sum(r['outcome'] == 'win' for r in results)
    losses = [r for r in results if r['outcome'] == 'loss']
    lines = [f'{len(results)} sessions: {wins} wins, {len(losses)} losses, {len(results) - wins - len(losses)} unknown', '']
    cause_counts = Counter(c.split(':')[0] for r in losses for c in r['causes'])
    lines += ['| cause in losses | battles |', '| --- | --- |'] + [f'| {k} | {v} |' for k, v in cause_counts.most_common()] + ['']
    kinds = Counter(f['kind'] for r in results for f in r['flags'])
    near = Counter(f['kind'] for r in results for f in r['flags'] if f['nearDecisive'])
    lines += ['| perception flag | all | near a faint / lost position |', '| --- | --- | --- |']
    lines += [f'| {k} | {v} | {near[k]} |' for k, v in kinds.most_common()] + ['']
    not_done = Counter(c['kind'] for r in results for c in r['calls'] if c['notExecuted'])
    total = Counter(c['kind'] for r in results for c in r['calls'])
    lines += ['| call kind | calls | not carried out | close | on a wrong HP |', '| --- | --- | --- | --- | --- |']
    close = Counter(c['kind'] for r in results for c in r['calls'] if c['close'])
    wrong = Counter(c['kind'] for r in results for c in r['calls'] if c['onWrongHP'])
    lines += [f'| {k} | {n} | {not_done[k]} | {close[k]} | {wrong[k]} |' for k, n in total.most_common()] + ['']
    deciders = Counter(d for r in results for c in r['calls'] for d in [f"{c['kind']} {c['decider'] or 'built-in'}"])
    lost = Counter(d for r in results if r['outcome'] == 'loss' for c in r['calls'] for d in [f"{c['kind']} {c['decider'] or 'built-in'}"])
    lines += ['| call / decider | calls | in losses |', '| --- | --- | --- |'] + [f'| {k} | {n} | {lost[k]} |' for k, n in deciders.most_common()] + ['']
    lines += ['| session | result | our faints | their faints | end shields (us/them) | no win con from |', '| --- | --- | --- | --- | --- | --- |']
    for r in results:
        lost = '' if r['noWinConFrom'] is None else f"{r['noWinConFrom']:.0f}s"
        lines.append(f"| {r['session']} | {r['outcome']} | {len(r['faints'])} | {len(r['theirFaints'])} | "
                     f"{r['endShields'][0]}/{r['endShields'][1]} | {lost} |")
    return '\n'.join(lines) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('sessions', nargs='+', type=Path)
    parser.add_argument('--summary', type=Path, help='Also write the cross-session summary here')
    args = parser.parse_args()
    moves_by_id, _ = load_moves()
    results = []
    for folder in args.sessions:
        session = load_session(folder)
        if not session['frames']:
            print(f'skip {folder.name}: no decisions.jsonl', file=sys.stderr)
            continue
        result = diagnose(session, moves_by_id)
        (folder/'diagnosis.md').write_text(markdown(result))
        (folder/'diagnosis.json').write_text(json.dumps(result, indent=2, default=dict) + '\n')
        results.append(result)
    text = summary(results)
    if args.summary:
        args.summary.write_text(text)
    print(text)


if __name__ == '__main__':
    main()
