#!/usr/bin/env python3
"""Bounded switch-planning pilot; development evidence, never policy promotion."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import time

import numpy as np

import coach_iteration as ci
from start_verified_training import digest, verify_frozen


def validate_episode(packet, *, depth, queries, worlds, followup_worlds, search, backline_prior=None, independent_streams=None, schedule=None, max_overrides=None):
    ci.require_rules(packet)
    if backline_prior is not None and packet.get('backlinePrior') != backline_prior:
        raise ValueError('native back-line prior mismatch')
    if independent_streams is not None and packet.get('independentPriorStreams') != independent_streams:
        raise ValueError('native resource sampling stream mismatch')
    if max_overrides is not None and packet['searchOverrides'] > max_overrides:
        raise ValueError('override budget exceeded')
    if schedule is not None:
        if packet.get('querySchedule') != schedule:
            raise ValueError('native query schedule mismatch')
        trace = packet.get('searchQueryTrace', [])
        if len(trace) != packet['searchQueries']:
            raise ValueError('query trace misses roots')
        if schedule == 'spaced':
            for before, after in zip(trace, trace[1:]):
                if after['living'] >= before['living'] and after['clock'] < max(60000, before['clock'] + 30000):
                    raise ValueError('reserved query spent before a public phase change')
    if packet['score'] not in (0, .5, 1):
        raise ValueError('invalid complete-game score')
    if packet['searchDepth'] != depth or packet['followupWorlds'] != followup_worlds:
        raise ValueError('native planner configuration mismatch')
    if packet['maximumQueries'] != queries or not 0 <= packet['searchQueries'] <= queries:
        raise ValueError('root query budget exceeded')
    if not 0 <= packet['searchOverrides'] <= packet['searchQueries']:
        raise ValueError('invalid executed override count')
    # One child search for each sampled root/action, never an unbounded tree.
    if not 0 <= packet['followupSearches'] <= packet['searchQueries'] * worlds * 3:
        raise ValueError('follow-up search budget exceeded')
    if (depth == 0 or not search) and packet['followupSearches']:
        raise ValueError('unexpected nested search')
    if not search and (packet['searchQueries'] or packet['searchOverrides']):
        raise ValueError('baseline unexpectedly searched')
    if len(packet['searchDecisionMilliseconds']) != packet['searchQueries']:
        raise ValueError('root latency includes nested queries or misses roots')
    if any(not np.isfinite(t) or t < 0 for t in packet['searchDecisionMilliseconds']):
        raise ValueError('invalid root timing')



def validate_confirmation(packet, enabled, proposal_seed=None, opening=False):
    if packet.get('confirmLater') != enabled or packet.get('confirmOpening', False) != opening:
        raise ValueError('native confirmation mode mismatch')
    confirmations = packet.get('laterConfirmations', [])
    if not (enabled or opening) and confirmations:
        raise ValueError('unfiltered control unexpectedly confirmed actions')
    allowed = ({1} if opening else set()) | ({2} if enabled else set())
    queries = [event['query'] for event in confirmations]
    if len(queries) != len(set(queries)) or not set(queries).issubset(allowed):
        raise ValueError('confirmation scope or budget exceeded')
    for event in confirmations:
        if event['query'] > len(packet['searchQueryTrace']) or event['clock'] != packet['searchQueryTrace'][event['query']-1]['clock']:
            raise ValueError('confirmation affected an opening or wrong query')
        if event['coach'] == event['proposed'] or not {event['coach'], event['proposed']}.issubset(event['legal']):
            raise ValueError('confirmation did not freeze a legal alternative')
        if len(event['seeds']) != 2 or len(set(event['seeds'])) != 2 or proposal_seed in event['seeds']:
            raise ValueError('confirmation reused a proposal or batch seed')
        scores = np.asarray(event['scores'], dtype=float)
        if scores.shape != (2, 32, 2) or not np.isin(scores, [0, .5, 1]).all():
            raise ValueError('invalid matched confirmation outcomes')
        differences = scores[:, :, 1] - scores[:, :, 0]
        batch_means = differences.mean(axis=1)
        mean = differences.mean()
        lower = mean - 1.96 * differences.std(ddof=1) / np.sqrt(differences.size)
        accepted = bool((batch_means > 0).all() and mean >= .05-1e-12 and lower > 0)
        if (not np.allclose(event['batchMeans'], batch_means, atol=1e-12, rtol=0)
                or abs(event['mean'] - mean) > 1e-12 or abs(event['lower95'] - lower) > 1e-12
                or event['accepted'] != accepted):
            raise ValueError('native confidence rule does not match raw outcomes')


def check_confirmation_actions(control, filtered):
    if not 1 <= len(control['labels']) <= 2 or len(control['labels']) != len(filtered['labels']):
        raise ValueError('confirmation comparison requires matching reached roots')
    if control['labels'][0] != filtered['labels'][0] or control['searchQueryTrace'] != filtered['searchQueryTrace']:
        raise ValueError('confidence gate changed the opening or query schedule')
    if len(control['labels']) == 1:
        if any(e.get('query', 2) == 2 for e in filtered['laterConfirmations']) or control['score'] != filtered['score']:
            raise ValueError('unreached later query changed the game')
        return
    before, after = control['labels'][1], filtered['labels'][1]
    if {k:v for k,v in before.items() if k not in ['chosen', 'y']} != {k:v for k,v in after.items() if k not in ['chosen', 'y']}:
        raise ValueError('confirmation changed the proposal input or eight-world values')
    events = [e for e in filtered['laterConfirmations'] if e.get('query', 2) == 2]
    if before['chosen'] == before['c']:
        if events or after['chosen'] != before['chosen']:
            raise ValueError('gate changed a coach-following decision')
    else:
        if len(events) != 1 or events[0]['proposed'] != before['chosen'] or events[0]['coach'] != before['c']:
            raise ValueError('validation sample selected a new proposal')
        expected = before['chosen'] if events[0]['accepted'] else before['c']
        if after['chosen'] != expected:
            raise ValueError('confirmation failed to accept or veto its frozen proposal')
    if before['chosen'] == after['chosen'] and control['score'] != filtered['score']:
        raise ValueError('same decisions produced a different terminal score')


def check_scoped_confirmation(packet):
    """Validate each root against its pre-gate proposal, including divergent games."""
    labels, proposals = packet['labels'], packet['searchProposals']
    if len(labels) != packet['searchQueries'] or len(proposals) != len(labels):
        raise ValueError('missing frozen proposal trace')
    events = {e['query']: e for e in packet['laterConfirmations']}
    for query, (label, proposal) in enumerate(zip(labels, proposals), 1):
        coach, values, legal = label['c'], label['v'], label['legal']
        if proposal not in legal:
            raise ValueError('illegal frozen proposal')
        best_value = max(values[a] for a in legal)
        if best_value - values[coach] > .05:
            if values[proposal] != best_value:
                raise ValueError('proposal differs from eight-world maximum')
        elif proposal != coach:
            raise ValueError('proposal below fixed margin')
        enabled = packet['confirmOpening'] if query == 1 else packet['confirmLater']
        event = events.get(query)
        if bool(event) != (enabled and proposal != coach):
            raise ValueError('missing or unexpected proposal confirmation')
        if event and (event['proposed'] != proposal or event['coach'] != coach or event['legal'] != legal):
            raise ValueError('validation selected a new proposal')
        expected = coach if event and not event['accepted'] else proposal
        if label['chosen'] != expected or label['y'] != expected:
            raise ValueError('gate did not accept or veto the frozen proposal')


def check_opening_inputs(control, filtered):
    # Later states may diverge after an opening veto; the first input must match.
    before, after = control['labels'][0], filtered['labels'][0]
    if {k:v for k,v in before.items() if k not in ['chosen', 'y']} != {k:v for k,v in after.items() if k not in ['chosen', 'y']}:
        raise ValueError('opening gate changed the proposal input')
    if control['searchProposals'][0] != filtered['searchProposals'][0]:
        raise ValueError('opening gate changed the frozen proposal')
    if before['chosen'] == after['chosen']:
        if control['searchQueryTrace'] != filtered['searchQueryTrace']:
            raise ValueError('same opening changed later query schedule')
        for a, b in zip(control['labels'][1:], filtered['labels'][1:]):
            if {k:v for k,v in a.items() if k not in ['chosen', 'y']} != {k:v for k,v in b.items() if k not in ['chosen', 'y']}:
                raise ValueError('same opening changed later proposal input')


def summarize(rows, seed, variants=("root", "nested")):
    result = {}
    for name in ['coach', 'adapter', *variants]:
        scores = [r[name]['score'] for r in rows]
        result[name] = dict(score=float(np.mean(scores)), byStyle={
            style: float(np.mean([r[name]['score'] for r in rows if r['game']['style'] == style]))
            for style in ci.STYLES})
        if name in variants:
            # Each contiguous block shares the same roster pair across seats/styles.
            differences = np.array([r[name]['score'] - r['coach']['score'] for r in rows]).reshape(-1, 8).mean(1)
            rng = np.random.default_rng(seed)
            sampled = differences[rng.integers(len(differences), size=(2000, len(differences)))].mean(1)
            times = [t for r in rows for t in r[name]['searchDecisionMilliseconds']]
            result[name].update(gainVsCoach=float(differences.mean()),
                descriptivePairedInterval95=np.quantile(sampled, [.025, .975]).tolist(),
                overrides=sum(r[name]['searchOverrides'] for r in rows),
                queries=sum(r[name]['searchQueries'] for r in rows),
                followupSearches=sum(r[name]['followupSearches'] for r in rows),
                p95DecisionMilliseconds=float(np.quantile(times, .95)) if times else None)
            traces = [q for r in rows for q in r[name].get('searchQueryTrace', [])]
            if traces:
                result[name]['queryPhases'] = {phase: sum(q['phase'] == phase for q in traces)
                                               for phase in ['opening', 'midgame', 'endgame']}
                result[name]['gamesWithTwoQueries'] = sum(len(r[name]['searchQueryTrace']) == 2 for r in rows)
    result['adapterCoachOutcomeMismatches'] = sum(r['adapter']['score'] != r['coach']['score'] for r in rows)
    if 'nested' in variants:
        result['nestedMinusRoot'] = float(np.mean([r['nested']['score'] - r['root']['score'] for r in rows]))
    result['gainVsUniform'] = {name: float(np.mean([r[name]['score'] - r['root']['score'] for r in rows]))
                               for name in variants if name != 'root'}
    return result



def validate_games(games):
    if not games or len(games) % 8:
        raise ValueError('complete mirrored four-style matchup blocks required')
    expected = {(actor, style) for actor in (0, 1) for style in ci.STYLES}
    for start in range(0, len(games), 8):
        block = games[start:start+8]
        if {(g['actor'], g['style']) for g in block} != expected:
            raise ValueError('missing or duplicate style/seat control')
        if any(g['teams'] != block[0]['teams'] or g['seed'] != block[0]['seed'] for g in block):
            raise ValueError('paired block must share roster and seed')


def audit_prior_queries(packets, observation, top_ids):
    """Native sampling checks: resource matching, legal rosters and conditionality."""
    energies = packets['uniform']['sampledActiveEnergy']
    top_counts = {}
    for name, packet in packets.items():
        if packet['backlinePrior'] != name or not packet['independentPriorStreams']:
            raise ValueError('wrong prior query configuration')
        rosters = packet['sampledRosters']
        if len(rosters) != 64 or len(energies) != 64 or packet['sampledActiveEnergy'] != energies:
            raise ValueError('prior comparison changed energy samples or world count')
        for team in rosters:
            if team[0] != observation['opponent']['species'] or len(team) != observation['opponentOthers'] + 1:
                raise ValueError('sampled roster conflicts with visible active or remaining slots')
            if len({s.removesuffix('_shadow') for s in team}) != len(team):
                raise ValueError('duplicate sampled species')
        top_counts[name] = sum(s in top_ids for team in rosters for s in team[1:])
    if top_counts['rank'] <= top_counts['uniform']:
        raise ValueError('rank prior did not increase high-ranked sampling in native control')
    if packets['rank']['sampledRosters'] == packets['rank-coverage']['sampledRosters']:
        raise ValueError('coverage prior did not exercise conditional team sampling')
    return dict(matchedActiveEnergy=True, legalPublicRosters=True, topTenUnseenDraws=top_counts,
                worldsPerPrior=64, coverageChangedDraws=True,
                interpretation='Sampler controls, not calibration against actual meta usage.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--generator', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--pairings', type=int, default=8)
    parser.add_argument('--worlds', type=int, default=8)
    parser.add_argument('--followup-worlds', type=int, default=4)
    parser.add_argument('--queries', type=int, default=2)
    parser.add_argument('--workers', type=int, default=2)
    parser.add_argument('--seed', type=int, default=12000101)
    parser.add_argument('--backline-ablation', action='store_true', help='hold depth at zero; compare uniform, rank, rank/coverage')
    parser.add_argument('--opening-confidence-ablation', action='store_true', help='compare ungated, later, opening and both-stage confirmation')
    parser.add_argument('--confidence-ablation', action='store_true', help='compare spaced search with a fixed independent later-action check')
    parser.add_argument('--phase-ablation', action='store_true', help='compare early and spaced schedules with matched query/override budgets')
    parser.add_argument('--games', type=Path, help='reuse a captured paired field; consumed development evidence')
    args = parser.parse_args()
    if not (1 <= args.pairings <= 100 and 1 <= args.worlds <= 64
            and 1 <= args.followup_worlds <= 8 and 1 <= args.queries <= 8 and 1 <= args.workers <= 4):
        parser.error('invalid bounded pilot configuration')
    if args.opening_confidence_ablation and (args.confidence_ablation or args.phase_ablation or args.backline_ablation or args.queries != 2):
        parser.error('opening confidence comparison requires two queries and no other ablation')
    scope_ablation = args.opening_confidence_ablation
    args.confidence_ablation = args.confidence_ablation or scope_ablation
    if args.confidence_ablation and (args.phase_ablation or args.backline_ablation or args.queries != 2):
        parser.error('confidence comparison requires two queries and no other ablation')
    if args.phase_ablation and (args.backline_ablation or args.queries != 2):
        parser.error('phase comparison requires two queries and cannot combine prior ablations')
    source, output = args.source.resolve(), args.output.resolve()
    parent = json.loads((source / 'training.json').read_text())
    verify_frozen(source, parent)
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    shutil.copytree(args.generator.resolve().parent, output / 'engine')
    shutil.copytree(source / 'engine', output / 'reference-engine')
    shutil.copy2(source / 'reference-hint.json', output / 'reference-hint.json')
    scripts = output / 'source'
    scripts.mkdir()
    root = Path(__file__).resolve().parent.parent
    for file in ['rl/evaluate_search_teacher.py', 'rl/BeliefSwitchLab.swift',
                 'rl/PublicChampionPilot.swift', 'rl/PublicTrackerAudit.swift', 'rl/PublicOpponentStyle.swift',
                 'rl/PublicBattleAgent.swift', 'rl/main.swift',
                 'Core/Sources/BattleCore/BattleRules.swift', 'Core/Sources/BattleCore/Battle.swift',
                 'Core/Sources/BattleCore/ThreeVThreeBattle.swift']:
        shutil.copy2(root / file, scripts / Path(file).name)
    banks = json.loads((source / 'team_banks.json').read_text())
    games = json.loads(args.games.read_text()) if args.games else ci.field(banks['heldOut'], args.pairings, random.Random(args.seed))
    validate_games(games)
    variants = [('adapter', 0, False, 'uniform'), ('root', 0, True, 'uniform')]
    if args.confidence_ablation:
        variants += [('spaced', 0, True, 'uniform'), ('confirmed', 0, True, 'uniform')]
        if scope_ablation:
            variants += [('opening-confirmed', 0, True, 'uniform'), ('both-confirmed', 0, True, 'uniform')]
    elif args.phase_ablation:
        variants += [('early-two', 0, True, 'uniform'), ('spaced', 0, True, 'uniform')]
    else:
        variants += [('rank', 0, True, 'rank'), ('coverage', 0, True, 'rank-coverage')] if args.backline_ablation else [('nested', 1, True, 'uniform')]
    search_names = [name for name, _, search, _ in variants if search]
    ci.write_json(output / 'games.json', games)
    frozen = {str(p.relative_to(output)): digest(p) for directory in ['inputs', 'engine', 'reference-engine', 'source']
              for p in (output / directory).rglob('*') if p.is_file()}
    frozen['reference-hint.json'] = digest(output / 'reference-hint.json')
    manifest = dict(status='running', sourceRun=str(source), configuration={
        k: str(v) if isinstance(v, Path) else v for k, v in vars(args).items()},
        rulesVersion=ci.RULES_VERSION, frozenSHA256=frozen, completed=0, total=len(games),
        variants=variants, actualPairings=len(games)//8,
        interpretation='Consumed development roster bank, small switch-only pilot; no promotion or independent final test.',
        limitations=['One follow-up switch query per rollout, not full MCTS or POMCP.',
            'At most two root queries by default; throws/shields retain the coach.',
            'Broad ranked hidden-state priors; opponent continuation is the coach, not the actual style label.',
            'Reconstructed rollout boundary/state can differ from a live continuation.',
            'Small clustered descriptive interval; no evidence of superiority without larger fresh tests.',
            'Rank and coverage are heuristics, not observed team usage or a calibrated posterior.'])
    ci.write_json(output / 'evaluation.json', manifest)

    def execute(command, folder, name):
        argv = list(map(str, command))
        ci.write_json(folder / f'{name}-command.json', argv)
        with (folder / f'{name}.log').open('w') as log:
            subprocess.run(argv, cwd=output, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=180,
                           env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))
        return json.loads((folder / f'{name}.json').read_text())

    def one(index):
        game = games[index]
        folder = output / f'case-{index:04d}'
        folder.mkdir()
        ci.write_json(folder / 'teams.json', game['teams'])
        common = [output / 'engine/generate', output / 'inputs', 150, output / 'inputs',
                  '--belief-champion', '--teams', folder / 'teams.json', '--seat', 0]
        coach = execute([output / 'reference-engine/generate', *common[1:], '--battle-agent',
            '--agent-policy', output / 'reference-hint.json', '--agent-hints', '--agent-coach',
            '--agent-seed', game['seed'], '--agent-actor', game['actor'], '--agent-opponent', game['style'],
            '--out', folder / 'coach.json'], folder, 'coach')
        ci.require_rules(coach)
        packets = dict(game=game, coach=dict(score=coach['score']))
        for name, depth, search, prior in variants:
            schedule = 'spaced' if name in ['spaced', 'confirmed', 'opening-confirmed', 'both-confirmed'] else 'early'
            override_limit = 2 if name in ['early-two', 'spaced', 'confirmed', 'opening-confirmed', 'both-confirmed'] else 1
            command = [*common, '--belief-lab', '--belief-actor', game['actor'], '--belief-opponent', game['style'],
                '--worlds', args.worlds, '--belief-seed', args.seed, '--belief-search-depth', depth,
                '--belief-followup-worlds', args.followup_worlds, '--belief-max-queries', args.queries,
                '--belief-max-changes', override_limit, '--out', folder / f'{name}.json']
            if args.backline_ablation or args.phase_ablation or args.confidence_ablation:
                command += ['--belief-backline-prior', prior, '--belief-independent-prior-streams']
            if args.phase_ablation or args.confidence_ablation:
                command += ['--belief-query-schedule', schedule]
            if name in ['confirmed', 'both-confirmed']:
                command.append('--belief-confirm-later')
            if name in ['opening-confirmed', 'both-confirmed']:
                command.append('--belief-confirm-opening')
            if search:
                command.append('--belief-search-player')
            if (index == 0 and name == 'root') or (args.confidence_ablation and name in ['spaced', 'confirmed', 'opening-confirmed', 'both-confirmed']):
                command.append('--collect')
            packet = execute(command, folder, name)
            validate_episode(packet, depth=depth, queries=args.queries, worlds=args.worlds,
                             followup_worlds=args.followup_worlds, search=search,
                             backline_prior=prior if args.backline_ablation or args.phase_ablation or args.confidence_ablation else None,
                             independent_streams=True if args.backline_ablation or args.phase_ablation or args.confidence_ablation else None,
                             schedule=schedule if args.phase_ablation or args.confidence_ablation else None, max_overrides=override_limit)
            if args.confidence_ablation:
                validate_confirmation(packet, name in ['confirmed', 'both-confirmed'], args.seed,
                                      opening=name in ['opening-confirmed', 'both-confirmed'])
                if search and name != 'root':
                    check_scoped_confirmation(packet)
            packets[name] = packet
            if index == 0 and name == 'root':
                if not packet['labels']:
                    raise ValueError('no public root available for frozen-planner control')
                label = packet['labels'][0]
                ci.write_json(folder / 'public-query.json', label['observation'])
                reference = execute([output / 'reference-engine/generate', *common[1:],
                    '--belief-lab', '--belief-query', folder / 'public-query.json',
                    '--worlds', args.worlds, '--belief-seed', args.seed,
                    '--out', folder / 'frozen-query.json'], folder, 'frozen-query')
                control = label
                if args.backline_ablation or args.phase_ablation or args.confidence_ablation:
                    control = execute([*common, '--belief-lab', '--belief-query', folder / 'public-query.json',
                        '--worlds', args.worlds, '--belief-seed', args.seed,
                        '--out', folder / 'legacy-uniform-query.json'], folder, 'legacy-uniform-query')
                if reference['v'] != control['v'] or reference['c'] != control['c']:
                    raise ValueError('depth-zero search changed from frozen planner on identical public input')
                packets['frozenPublicRootParity'] = True
                if args.phase_ablation or args.confidence_ablation:
                    check = execute([*common, '--belief-lab', '--belief-schedule-self-check',
                                     '--out', folder / 'schedule-check.json'], folder, 'schedule-check')
                    if check['checksPassed'] != 7:
                        raise ValueError('native query schedule control failed')
                    packets['scheduleChecksPassed'] = check['checksPassed']
                if args.confidence_ablation:
                    check = execute([*common, '--belief-lab', '--belief-confirmation-self-check',
                                     '--out', folder / 'confirmation-check.json'], folder, 'confirmation-check')
                    if check['checksPassed'] != 4:
                        raise ValueError('native confirmation statistics check failed')
                    packets['confirmationChecksPassed'] = check['checksPassed']
                if args.backline_ablation:
                    draws = {}
                    for prior_name in ['uniform', 'rank', 'rank-coverage']:
                        audit_name = f'audit-{prior_name}'
                        draws[prior_name] = execute([*common, '--belief-lab', '--belief-query', folder / 'public-query.json',
                            '--worlds', 64, '--belief-seed', args.seed, '--belief-backline-prior', prior_name,
                            '--belief-independent-prior-streams', '--out', folder / f'{audit_name}.json'], folder, audit_name)
                    ranks = json.loads((output / 'inputs/rankings-1500.json').read_text())
                    packets['priorAudit'] = audit_prior_queries(draws, label['observation'], {r['speciesId'] for r in ranks[:10]})
        if args.confidence_ablation:
            check_confirmation_actions(packets['spaced'], packets['confirmed'])
            if scope_ablation:
                check_opening_inputs(packets['spaced'], packets['opening-confirmed'])
                check_opening_inputs(packets['spaced'], packets['both-confirmed'])
                check_confirmation_actions(packets['opening-confirmed'], packets['both-confirmed'])
        return packets

    rows = []
    try:
        started = time.monotonic()
        with ThreadPoolExecutor(args.workers) as pool:
            for row in pool.map(one, range(len(games))):
                rows.append(row)
                manifest.update(completed=len(rows), elapsedSeconds=time.monotonic() - started)
                ci.write_json(output / 'evaluation.json', manifest)
                print(f'Completed {len(rows)}/{len(games)} paired games', flush=True)
        for name, expected in frozen.items():
            if digest(output / name) != expected:
                raise ValueError(f'frozen pilot input changed: {name}')
        if not args.backline_ablation and not args.phase_ablation and not args.confidence_ablation and not any(r['nested']['followupSearches'] for r in rows):
            raise ValueError('pilot did not exercise deeper search')
        if (args.phase_ablation or args.confidence_ablation) and not any(len(r['spaced']['searchQueryTrace']) == 2 for r in rows):
            raise ValueError('phase experiment did not exercise later queries')
        ci.write_json(output / 'outcomes.json', rows)
        manifest.update(status='complete', summary=summarize(rows, args.seed, search_names))
        ci.write_json(output / 'evaluation.json', manifest)
        print(json.dumps(manifest['summary'], indent=2))
    except BaseException as error:
        manifest.update(status='failed', error=f'{type(error).__name__}: {error}')
        ci.write_json(output / 'evaluation.json', manifest)
        raise


if __name__ == '__main__':
    main()
