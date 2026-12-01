#!/usr/bin/env python3
"""Coach-initialized policy iteration for the joint throw/shield/switch battle net.

Replaces outcome-only PPO (rl/autonomous_battle_training.py), which collapsed into
always throw / shield / switch. Here:

1. `clone`: play games with the coach (`PublicChampionPilot`: the shipped throw chain,
   shield and switch nets on public information) and fit the net to its choices.
2. `iterate`: each round plays the current net, replays sampled decisions with every
   legal action forced (`--agent-branch`, deterministic, so outcomes differ only by that
   choice), and moves the net toward an action only where it changed the result.
   Labels accumulate across rounds; every decision the net saw is also distilled
   back toward its current choice so states without a signal don't drift.
3. Each candidate is screened and confirmed on disjoint held-out rosters against
   the coach and three scripted styles, with per-style regression limits.
   Rejected rounds keep their labels and training goes on. These are selection
   banks, not an untouched final test. Roster banks are frozen within each run.

Run state lives in the run directory (`state.json`); `iterate --rounds N` resumes.
"""

import argparse
import concurrent.futures as cf
import hashlib
import json
import os
import random
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

from coach_validation import assess_gate, evaluation_banks, grouped_holdout, replay_throw_labels, roster_key, value_diagnostics

ROOT = Path(__file__).resolve().parent
GENERATOR = ROOT / 'generate'
STYLES = ['balanced', 'pressure', 'patient', 'champion']
KINDS = ['throw', 'shield', 'switch']
RULES_VERSION = 'gbl-2026-turns-v2'


def require_rules(metadata):
    if metadata.get('rulesVersion') != RULES_VERSION:
        raise ValueError('incompatible simulator rules; start a fresh run with the corrected generator')


def generator_for(run):
    frozen = Path(run) / 'engine/generate'
    return frozen if frozen.is_file() else GENERATOR


# MARK: - Net

class Net:
    """features → ReLU → ReLU → 3 action logits + value, saved in the loader's public-battle-ppo-v1 format."""

    def __init__(self, names, hidden=64, seed=1, rules_version=RULES_VERSION):
        self.names, self.hidden = list(names), hidden
        self.rules_version = rules_version
        rng = np.random.default_rng(seed)
        self.p = []
        for a, b in [(len(names), hidden), (hidden, hidden), (hidden, 4)]:
            self.p += [rng.normal(0, np.sqrt(2 / a), (a, b)), np.zeros(b)]
        self.p[4] *= .1
        self.m = [np.zeros_like(q) for q in self.p]
        self.v = [np.zeros_like(q) for q in self.p]
        self.step = 0

    @classmethod
    def load(cls, path):
        model = json.loads(Path(path).read_text())
        net = cls(model['featureNames'], model['hidden'], rules_version=model.get('rulesVersion'))
        for i, key in enumerate(['W1', 'b1', 'W2', 'b2', 'W3', 'b3']):
            net.p[i] = np.asarray(model[key], dtype=float)
        return net

    def save(self, path, note):
        model = dict(modelKind='public-battle-ppo-v1', featureNames=self.names, hidden=self.hidden,
                     reward='coach-initialized policy iteration (rl/coach_iteration.py)', teacherActions=True, note=note,
                     rulesVersion=self.rules_version,
                     switchCooldownMilliseconds=45000 if self.rules_version == RULES_VERSION else None)
        model.update({k: q.tolist() for k, q in zip(['W1', 'b1', 'W2', 'b2', 'W3', 'b3'], self.p)})
        tmp = Path(str(path) + '.tmp')
        tmp.write_text(json.dumps(model, allow_nan=False) + '\n')
        os.replace(tmp, path)

    def forward(self, x):
        w1, b1, w2, b2, w3, b3 = self.p
        h1 = np.maximum(x @ w1 + b1, 0)
        h2 = np.maximum(h1 @ w2 + b2, 0)
        return h1, h2, h2 @ w3 + b3

    def probabilities(self, x, legal):
        z = np.where(legal, self.forward(x)[2][:, :3], -np.inf)
        z -= z.max(1, keepdims=True)
        e = np.exp(z)
        return e / e.sum(1, keepdims=True)

    def fit(self, x, legal, target, weight, value=None, epochs=8, batch=512, lr=1e-3, seed=0, log=None):
        """Weighted masked cross-entropy toward `target` (one action per row), plus value MSE where given."""
        rng = np.random.default_rng(seed)
        n = len(x)
        for epoch in range(epochs):
            order = rng.permutation(n)
            total = 0.0
            for start in range(0, n, batch):
                ids = order[start:start + batch]
                h1, h2, out = self.forward(x[ids])
                z = np.where(legal[ids], out[:, :3], -np.inf)
                z -= z.max(1, keepdims=True)
                p = np.exp(z)
                p /= p.sum(1, keepdims=True)
                w = weight[ids] / max(weight[ids].sum(), 1e-9)
                onehot = np.eye(3)[target[ids]]
                total += float(-(w * np.log(np.maximum(p[np.arange(len(ids)), target[ids]], 1e-12))).sum())
                dz = np.zeros_like(out)
                dz[:, :3] = w[:, None] * (p - onehot)
                if value is not None:
                    known = ~np.isnan(value[ids])
                    err = np.where(known, out[:, 3] - np.nan_to_num(value[ids]), 0)
                    dz[:, 3] = .25 * err / len(ids)
                g3 = h2.T @ dz; gb3 = dz.sum(0)
                d2 = (dz @ self.p[4].T) * (h2 > 0)
                g2 = h1.T @ d2; gb2 = d2.sum(0)
                d1 = (d2 @ self.p[2].T) * (h1 > 0)
                g1 = x[ids].T @ d1; gb1 = d1.sum(0)
                self.step += 1
                for i, g in enumerate([g1, gb1, g2, gb2, g3, gb3]):
                    self.m[i] = .9 * self.m[i] + .1 * g
                    self.v[i] = .999 * self.v[i] + .001 * g * g
                    mh = self.m[i] / (1 - .9 ** self.step)
                    vh = self.v[i] / (1 - .999 ** self.step)
                    self.p[i] -= lr * mh / (np.sqrt(vh) + 1e-8)
            if log:
                log(f'    epoch {epoch + 1}/{epochs} loss {total / max(1, (n + batch - 1) // batch):.4f}')

    def fit_values(self, x, legal, q, weight, epochs=20, batch=512, lr=1e-3, seed=0):
        """Each output a regresses the result (0 / 0.5 / 1) of action a, where it was played (`q` not NaN)."""
        rng = np.random.default_rng(seed)
        known = legal & ~np.isnan(q)
        y = np.nan_to_num(q)
        for _ in range(epochs):
            order = rng.permutation(len(x))
            for start in range(0, len(x), batch):
                ids = order[start:start + batch]
                h1, h2, out = self.forward(x[ids])
                w = weight[ids, None] * known[ids]
                dz = np.zeros_like(out)
                dz[:, :3] = w * (out[:, :3] - y[ids]) / max(w.sum(), 1e-9)
                g3 = h2.T @ dz; gb3 = dz.sum(0)
                d2 = (dz @ self.p[4].T) * (h2 > 0)
                g2 = h1.T @ d2; gb2 = d2.sum(0)
                d1 = (d2 @ self.p[2].T) * (h1 > 0)
                g1 = x[ids].T @ d1; gb1 = d1.sum(0)
                self.step += 1
                for i, g in enumerate([g1, gb1, g2, gb2, g3, gb3]):
                    self.m[i] = .9 * self.m[i] + .1 * g
                    self.v[i] = .999 * self.v[i] + .001 * g * g
                    mh = self.m[i] / (1 - .9 ** self.step)
                    vh = self.v[i] / (1 - .999 ** self.step)
                    self.p[i] -= lr * mh / (np.sqrt(vh) + 1e-8)


# MARK: - Games

def team_key(team):
    return json.dumps(team, sort_keys=True)


def load_banks(source):
    league = json.loads((source / 'league.json').read_text())
    train = league['trainingTeams']
    train_keys = {roster_key(t) for t in train}
    held = [t for t in league['seenTeams'] if roster_key(t) not in train_keys]
    # Deterministic, de-duplicated order.
    held = list({roster_key(t): t for t in held}.values())
    if len(train_keys) < 2 or len(held) < 4:
        raise ValueError('need two training and four roster-disjoint held-out teams')
    return train, held


def run_banks(run, state):
    """Freeze roster membership; the source autonomous league may still be growing."""
    path = run / 'team_banks.json'
    if not path.exists():
        if state.get('teamBanksSHA256'):
            raise ValueError('frozen team_banks.json is missing')
        train, held = load_banks(Path(state['source']))
        write_json(path, dict(training=train, heldOut=held))
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if state.get('teamBanksSHA256', digest) != digest:
        raise ValueError('frozen team banks changed')
    data = json.loads(path.read_text())
    state['teamBanksSHA256'] = digest
    return data['training'], data['heldOut']


def matchups(teams, count, rng):
    """`count` games: two distinct teams, the learner's side, an opponent style each."""
    games = []
    for _ in range(count):
        a, b = rng.sample(range(len(teams)), 2)
        games.append(dict(teams=[teams[a], teams[b]], actor=rng.randrange(2), style=rng.choice(STYLES),
                          seed=rng.randrange(1, 2 ** 31)))
    return games


def field(teams, size, rng):
    """An evaluation field: `size` pairings, each played from both sides against every style."""
    games = []
    for _ in range(size):
        a, b = rng.sample(range(len(teams)), 2)
        seed = rng.randrange(1, 2 ** 31)
        for actor in (0, 1):
            for style in STYLES:
                games.append(dict(teams=[teams[a], teams[b]], actor=actor, style=style, seed=seed))
    return games


class Runner:
    def __init__(self, run, workers, scratch=None):
        run = Path(run).resolve()
        self.run, self.workers = run, workers
        self.generator = generator_for(run)
        self.inputs = run / 'inputs'
        self.scratch = Path(scratch) if scratch is not None else run / 'scratch'
        self.scratch.mkdir(exist_ok=True)

    def one(self, game, policy, mode, branches=0):
        policy = Path(policy).resolve()
        digest = hashlib.sha1(json.dumps([game, str(policy), mode, branches], sort_keys=True).encode()).hexdigest()[:16]
        folder = self.scratch / digest
        folder.mkdir(exist_ok=True)
        out = folder / 'out.json'
        if not out.exists():
            (folder / 'teams.json').write_text(json.dumps(game['teams']))
            cmd = [str(self.generator), str(self.inputs), '150', str(self.inputs), '--battle-agent', '--belief-champion',
                   '--teams', str(folder / 'teams.json'), '--seat', '0', '--agent-actor', str(game['actor']),
                   '--agent-policy', str(policy), '--agent-seed', str(game['seed']), '--out', str(out),
                   '--agent-opponent', game['style'], '--agent-hints']
            if game.get('opponentPolicy'):
                cmd += ['--agent-opponent-policy', str(game['opponentPolicy'])]
            cmd += {'evaluate': ['--agent-evaluate'], 'coach': ['--agent-coach'],
                    'sample': [],
                    'coach-evaluate': ['--agent-coach', '--agent-evaluate'],
                    'branch': ['--agent-branch', str(branches)],
                    'worlds': ['--agent-branch', str(branches), '--agent-worlds', str(game.get('worlds', 16)),
                               '--belief-prior', 'both']}[mode]
            subprocess.run(cmd, cwd=self.run, capture_output=True, check=True)
        result = json.loads(out.read_text())
        require_rules(result)
        # Scratch is a cache for this call only: games are reproducible from their inputs.
        out.unlink()
        (folder / 'teams.json').unlink(missing_ok=True)
        folder.rmdir()
        return result

    def many(self, games, policy, mode, branches=0):
        progress = self.scratch.parent / 'progress.json'
        write_json(progress, dict(mode=mode, completed=0, total=len(games), rulesVersion=RULES_VERSION))
        with cf.ThreadPoolExecutor(self.workers) as pool:
            results = []
            for count, result in enumerate(pool.map(lambda g: self.one(g, policy, mode, branches), games), 1):
                results.append(result)
                if count % 100 == 0 or count == len(games):
                    write_json(progress, dict(mode=mode, completed=count, total=len(games), rulesVersion=RULES_VERSION))
                    print(f'  {mode}: {count}/{len(games)} games', flush=True)
            return results

    def evaluate(self, games, policy, mode='evaluate', scores_path=None):
        results = self.many(games, policy, mode)
        if scores_path is not None:
            write_json(scores_path, dict(policySHA256=hashlib.sha256(Path(policy).read_bytes()).hexdigest(),
                                        games=[dict(**game, score=result['score'])
                                               for game, result in zip(games, results)]))
        scores = {s: [] for s in STYLES}
        for game, result in zip(games, results):
            scores[game['style']].append(result['score'])
        summary = {s: float(np.mean(v)) for s, v in scores.items()}
        summary['scripted'] = float(np.mean([summary[s] for s in STYLES if s != 'champion']))
        summary['all'] = float(np.mean([r['score'] for r in results]))
        return summary


def rows(transitions):
    x = np.asarray([t['x'] for t in transitions], dtype=float)
    legal = np.zeros((len(transitions), 3), bool)
    for i, t in enumerate(transitions):
        legal[i, t['input']['legal']] = True
    return x, legal


def agreement(net, x, legal, actions, kinds):
    chosen = net.probabilities(x, legal).argmax(1)
    out = {'all': float((chosen == actions).mean())}
    for k in KINDS:
        m = kinds == k
        if m.any():
            out[k] = float((chosen[m] == actions[m]).mean())
    return out


# MARK: - Commands

def log_to(run):
    path = run / 'log.txt'

    def log(message):
        line = f'{time.strftime("%Y-%m-%d %H:%M:%S")} {message}'
        print(line, flush=True)
        with path.open('a') as f:
            f.write(line + '\n')
    return log


def clone(args):
    run = Path(args.run).resolve()
    if (run / 'state.json').exists():
        raise ValueError('clone requires a new run; refusing to overwrite existing training')
    log = log_to(run)
    runner = Runner(run, args.workers)
    args.source = str(Path(args.source).resolve())
    bank_state = dict(source=args.source)
    train, held = run_banks(run, bank_state)
    screen_teams, _ = evaluation_banks(held, args.seed)
    rng = random.Random(args.seed)
    log(f'clone: {len(train)} training teams, {len(held)} held-out')
    # The net's inputs, with the coach's choice among them (`--agent-hints`). A random seed net carries the schema;
    # the coach decides every action in these games.
    schema = run / 'schema.json'
    if not schema.exists():
        subprocess.run([str(runner.generator), str(runner.inputs), '150', str(runner.inputs), '--battle-agent', '--agent-schema',
                        '--agent-hints', '--out', str(schema)], cwd=runner.run, capture_output=True, check=True)
    any_policy = run / 'seed.json'
    schema_data = json.loads(schema.read_text())
    require_rules(schema_data)
    Net(schema_data['featureNames'], hidden=args.hidden, seed=args.seed).save(any_policy, 'schema seed')
    games = matchups(train, args.games, rng)
    t0 = time.time()
    episodes = runner.many(games, any_policy, 'coach')
    transitions = [t for e in episodes for t in e['transitions']]
    names = episodes[0]['featureNames']
    log(f'  {len(games)} coach games, {len(transitions)} decisions, {time.time() - t0:.0f}s; '
        f'coach scores {np.mean([e["score"] for e in episodes]):.3f}')
    x, legal = rows(transitions)
    actions = np.asarray([t['a'] for t in transitions])
    kinds = np.asarray([t['input']['kind'] for t in transitions])
    value = np.repeat([2 * e['score'] - 1 for e in episodes], [len(e['transitions']) for e in episodes])
    game = np.repeat(np.arange(len(episodes)), [len(e['transitions']) for e in episodes])
    held_out = grouped_holdout(game, args.seed)
    np.savez_compressed(run / 'coach_decisions.npz', x=x, legal=legal, actions=actions, kinds=kinds, value=value,
                        game=game)
    split = ~held_out
    net = Net(names, hidden=args.hidden, seed=args.seed)
    # Every kind weighs the same overall (throws far outnumber shield prompts).
    weight = np.ones(len(x))
    for k in KINDS:
        m = kinds == k
        weight[m] = len(x) / (3 * max(m.sum(), 1))
    net.fit(x[split], legal[split], actions[split], weight[split], value[split], epochs=args.epochs, log=log)
    validation = agreement(net, x[~split], legal[~split], actions[~split], kinds[~split])
    log(f'  held-out game agreement with the coach: {validation}')
    write_json(run / 'clone_diagnostics.json', dict(rulesVersion=RULES_VERSION, validation=validation,
        teacherActions={kind: {str(action): int(((kinds == kind) & (actions == action)).sum())
                               for action in range(3)} for kind in KINDS}))
    path = run / 'round-000.json'
    net.save(path, 'behavior clone of the coach')
    dev = field(screen_teams, args.field, random.Random(args.seed + 1))
    student = runner.evaluate(dev, path)
    coach = runner.evaluate(dev, path, 'coach-evaluate')
    log(f'  dev field ({len(dev)} games): clone {fmt(student)}')
    log(f'                          coach {fmt(coach)}')
    state = dict(source=str(Path(args.source)), seed=args.seed, champion='round-000.json', round=0,
                 rulesVersion=RULES_VERSION,
                 validationProtocol='stable-game-split-roster-confirmation-v1',
                 teamBanksSHA256=bank_state['teamBanksSHA256'],
                 history=[dict(round=0, policy='round-000.json', dev=student, coachDev=coach, accepted=True)])
    write_state(run, state)


def fmt(s):
    return ' '.join(f'{k} {100 * s[k]:.1f}' for k in STYLES + ['scripted', 'all'])


def write_state(run, state):
    write_json(run / 'state.json', state)


def write_json(path, value):
    tmp = Path(str(path) + '.tmp')
    tmp.write_text(json.dumps(value, indent=1, allow_nan=False) + '\n')
    os.replace(tmp, path)


def gate_candidate(runner, held, candidate, champion, state, args, r, log):
    """Screen and confirm on disjoint rosters, preserving paired per-game outcomes.

    Both banks are selection data. Repeated use does not make either a final test.
    Existing runs may already have used both banks in their older selection gates.
    """
    screen, confirm = evaluation_banks(held, state['seed'])
    report = dict(protocol='stable-game-split-roster-confirmation-v1', stages={},
                  historicalExposure=state.get('validationProtocol') != 'stable-game-split-roster-confirmation-v1',
                  interpretation='Descriptive simulator selection; correlated games, no statistical confidence claim. '
                                 'An untouched external test is still required before deployment.')
    for index, (stage, bank) in enumerate([('screen', screen), ('confirm', confirm)]):
        games = field(bank, args.field, random.Random(state['seed'] * 7919 + r * 2 + index))
        stem = f'round-{r:03d}-{stage}'
        cand = runner.evaluate(games, candidate, scores_path=runner.run / f'{stem}-candidate.json')
        champ = runner.evaluate(games, champion, scores_path=runner.run / f'{stem}-champion.json')
        assessment = assess_gate(cand, champ, args.min_gain, args.style_slack, args.coach_slack)
        report['stages'][stage] = dict(candidate=cand, champion=champ, assessment=assessment,
                                     games=len(games), rosters=len(bank))
        log(f'  {stage} ({len(games)} games) candidate {fmt(cand)}')
        log(f'                      champion  {fmt(champ)} → gain {100 * assessment["gain"]:+.1f}, '
            f'{"passed" if assessment["passed"] else "rejected"}')
        if not assessment['passed']:
            break
    report['accepted'] = len(report['stages']) == 2 and all(
        stage['assessment']['passed'] for stage in report['stages'].values())
    write_json(runner.run / f'round-{r:03d}-gate.json', report)
    first = report['stages']['screen']
    return first['candidate'], first['champion'], first['assessment']['gain'], report['accepted']


def iterate(args):
    run = Path(args.run).resolve()
    log = log_to(run)
    runner = Runner(run, args.workers)
    state = json.loads((run / 'state.json').read_text())
    require_rules(state)
    coach = np.load(run / 'coach_decisions.npz')
    labels_path = run / 'labels.npz'
    if labels_path.exists():
        with np.load(labels_path) as old:
            if 'game' not in old.files:
                raise ValueError('legacy labels.npz has no game IDs; use a new run rather than a decision-level split')
    train, held = run_banks(run, state)
    stop = run / 'STOP'
    for _ in range(args.rounds):
        if stop.exists():
            log('STOP file found; stopping before the next round')
            break
        r = state['round'] + 1
        rng = random.Random(state['seed'] * 1000 + r)
        champion = run / state['champion']
        t0 = time.time()
        previous = np.load(labels_path) if labels_path.exists() else None
        if previous is not None and (previous['round'] == r).any():
            # A rerun after a failure: this round's labels are already in (the generation is the slow part).
            x_all, legal_all, q_all = previous['x'], previous['legal'], previous['q']
            kinds_all, round_all = previous['kinds'], previous['round']
            game_all = previous['game']
            mine = round_all == r
            q_new, mismatches = q_all[mine], 0
            games = [None] * args.games
            new = [None] * int(mine.sum())
        else:
            games = matchups(train, args.games, rng)
            branched = runner.many(games, champion, 'branch', args.branches)
            mismatches = sum(b['prefixMismatches'] for b in branched)
            if mismatches:
                raise ValueError(f'{mismatches} replay prefix mismatches; refusing to train on inconsistent labels')
            new = [l for b in branched for l in b['labels']]
            game_new = np.asarray([r * 10_000_000 + gi for gi, b in enumerate(branched) for _ in b['labels']])
            x_new = np.asarray([l['x'] for l in new], dtype=float)
            legal_new = np.zeros((len(new), 3), bool)
            q_new = np.full((len(new), 3), np.nan)
            for i, l in enumerate(new):
                legal_new[i, l['legal']] = True
                for a, v in enumerate(l['q']):
                    if v is not None:
                        q_new[i, a] = v
            base_new = np.asarray([l['base'] for l in new])
            kinds_new = np.asarray([l['kind'] for l in new])
            round_new = np.full(len(new), r)
            if previous is not None:
                old = previous
                x_all = np.concatenate([old['x'], x_new]); legal_all = np.concatenate([old['legal'], legal_new])
                q_all = np.concatenate([old['q'], q_new]); kinds_all = np.concatenate([old['kinds'], kinds_new])
                round_all = np.concatenate([old['round'], round_new])
                game_all = np.concatenate([old['game'], game_new])
            else:
                x_all, legal_all, q_all, kinds_all, round_all = x_new, legal_new, q_new, kinds_new, round_new
                game_all = game_new
            np.savez_compressed(labels_path, x=x_all, legal=legal_all, q=q_all, kinds=kinds_all, round=round_all,
                                game=game_all)
        decisive = (np.nanmax(q_new, 1) > np.nanmin(q_new, 1))
        log(f'round {r}: {len(games)} games, {len(new)} branched decisions ({decisive.sum()} where the choice changed '
            f'the result; {mismatches} replay mismatches), {time.time() - t0:.0f}s')

        # Values. Every branched decision has a result for every legal action (one world each, so noisy but
        # unbiased); a value net averages them over similar public states. Old rounds count for less: their
        # continuations were played by older policies.
        net = Net.load(champion)
        age_weight = args.decay ** (r - round_all)
        held_out = grouped_holdout(game_all, state['seed'])
        q_net = Net(net.names, hidden=args.q_hidden, seed=r)
        q_net.fit_values(x_all[~held_out], legal_all[~held_out], q_all[~held_out], age_weight[~held_out],
                         epochs=args.q_epochs, lr=args.lr, seed=r)

        def improved(x, legal):
            """The current choice, unless another action's estimated result beats it by the margin."""
            current = net.probabilities(x, legal).argmax(1)
            q_hat = np.where(legal, q_net.forward(x)[2][:, :3], -np.inf)
            best = q_hat.argmax(1)
            gain = q_hat[np.arange(len(x)), best] - q_hat[np.arange(len(x)), current]
            return np.where(gain > args.margin, best, current), current, gain

        # Do the value net's overrides pay on decisions it didn't see? (Actual result of its pick minus the current one.)
        t_out, c_out, g_out = improved(x_all[held_out], legal_all[held_out])
        q_out = q_all[held_out]
        over = t_out != c_out
        realised = q_out[np.arange(len(q_out)), t_out] - q_out[np.arange(len(q_out)), c_out]
        realised_text = (f'{over.sum()} overrides, mean realised gain {np.nanmean(realised[over]):+.3f}'
                         if over.any() else 'no overrides')

        # Distil the improved policy into the shipped net, over the coach's states and the branched ones.
        x_coach, legal_coach = coach['x'], coach['legal']
        target_coach, current_coach, _ = improved(x_coach, legal_coach)
        target_all, current_all, _ = improved(x_all, legal_all)
        improve = target_all != current_all
        x_fit = np.concatenate([x_all, x_coach]); legal_fit = np.concatenate([legal_all, legal_coach])
        target_fit = np.concatenate([target_all, target_coach])
        net = Net(net.names, hidden=net.hidden, seed=r)
        net.fit(x_fit, legal_fit, target_fit, np.ones(len(x_fit)), epochs=args.epochs, lr=args.lr, seed=r)
        follows = float((net.probabilities(x_fit, legal_fit).argmax(1) == target_fit).mean())
        by_kind = {k: int((improve & (kinds_all == k)).sum()) for k in KINDS}
        log(f'  values: held-out {realised_text} (margin {args.margin}); improved policy overrides '
            f'{int(improve.sum())} of {len(x_all)} branched {by_kind} and '
            f'{int((target_coach != current_coach).sum())} of {len(x_coach)} coach decisions; distilled net follows {follows:.3f}')
        candidate = run / f'round-{r:03d}.json'
        net.save(candidate, f'policy iteration round {r} from {state["champion"]}')
        # Gate on a fresh held-out field: at least as good against the coach and the scripted styles overall.
        cand, champ, gain, accepted = gate_candidate(runner, held, candidate, champion, state, args, r, log)
        state['history'].append(dict(round=r, policy=candidate.name, gate=cand, championGate=champ, gain=gain,
                                     accepted=accepted, labels=len(new), decisive=int(decisive.sum()),
                                     overrides=int(improve.sum()), heldOut=realised_text, seconds=time.time() - t0))
        if accepted:
            state['champion'] = candidate.name
        state['round'] = r
        write_state(run, state)


def iterate_worlds(args):
    """Multi-world rounds: each sampled decision is valued over `--worlds` public-belief worlds (every legal action,
    the coach continuing), so labels are win-rate estimates, not one game's luck. They always assume the coach's
    continuation, so they pool across rounds. The candidate is a value net used with a margin over the coach's choice
    (`decision: q-margin`); no distillation. With `--throw-labels replay`, throw targets instead come from exact
    full-game replays under that round's champion, are age weighted, and live in a separate dataset."""
    run = Path(args.run).resolve()
    log = log_to(run)
    runner = Runner(run, args.workers)
    state = json.loads((run / 'state.json').read_text())
    require_rules(state)
    train, held = run_banks(run, state)
    exact_throws = args.throw_labels == 'replay'
    labels_path = run / ('labels_replay_throws.npz' if exact_throws else 'labels_worlds.npz')
    names = json.loads((run / 'schema.json').read_text())['featureNames']
    stop = run / 'STOP'
    for _ in range(args.rounds):
        if stop.exists():
            log('STOP file found; stopping before the next round')
            break
        r = state['round'] + 1
        rng = random.Random(state['seed'] * 1000 + r)
        champion = run / state['champion']
        t0 = time.time()
        previous = np.load(labels_path) if labels_path.exists() else None
        if previous is not None and (previous['round'] == r).any():
            data = {k: previous[k] for k in previous.files}
        else:
            games = matchups(train, args.games, rng)
            for g in games:
                g['worlds'] = args.worlds
            branched = runner.many(games, champion, 'worlds', args.branches)
            if exact_throws:
                exact = runner.many(games, champion, 'branch', args.branches)
                branched = [replay_throw_labels(world, replay) for world, replay in zip(branched, exact)]
            rows = [(gi, l) for gi, b in enumerate(branched) for l in b['labels']]
            q = np.full((len(rows), 3), np.nan)
            legal = np.zeros((len(rows), 3), bool)
            for i, (_, l) in enumerate(rows):
                legal[i, l['legal']] = True
                for a, v in enumerate(l['q']):
                    if v is not None:
                        q[i, a] = v
            game_id = np.asarray([r * 10_000_000 + gi for gi, _ in rows])
            new = dict(x=np.asarray([l['x'] for _, l in rows], dtype=float), legal=legal, q=q,
                       kinds=np.asarray([l['kind'] for _, l in rows]), round=np.full(len(rows), r), game=game_id)
            if exact_throws:
                new['source'] = np.asarray([l['source'] for _, l in rows])
            data = new if previous is None else {k: np.concatenate([previous[k], new[k]]) for k in new}
            np.savez_compressed(labels_path, **data)
            log(f'round {r}: {len(games)} games, {len(rows)} decisions; {args.worlds} worlds '
                f'(throw labels: {args.throw_labels}), '
                f'{time.time() - t0:.0f}s')
        x, legal, q, kinds, game = data['x'], data['legal'], data['q'], data['kinds'], data['game']
        coach_choice = x[:, -3:].argmax(1)
        # Whole games are held out: decisions of one game share its teams.
        held_out = grouped_holdout(game, state['seed'])
        q_net = Net(names, hidden=args.q_hidden, seed=r)
        # Exact replays continue with that round's champion; older throw targets
        # become stale as the champion changes. World labels continue with the coach.
        weights = np.where(kinds == 'throw', args.decay ** (r - data['round']), 1.) if exact_throws else np.ones(len(x))
        q_net.fit_values(x[~held_out], legal[~held_out], q[~held_out], weights[~held_out],
                         epochs=args.q_epochs, lr=args.lr, seed=r)
        diagnostics = value_diagnostics(q_net.forward(x)[2][:, :3], legal, q, coach_choice, kinds, held_out, args.margin)
        write_json(run / f'round-{r:03d}-values.json', dict(
            split='stable whole games', trainingGames=int(len(np.unique(game[~held_out]))),
            validationGames=int(len(np.unique(game[held_out]))), margin=args.margin, byKind=diagnostics,
            throwLabels=args.throw_labels,
            interpretation='Label gains only; confirm in complete battles. Shield roots sample an incoming move.'))
        q_hat = np.where(legal, q_net.forward(x)[2][:, :3], -np.inf)
        best = q_hat.argmax(1)
        gain = q_hat[np.arange(len(x)), best] - q_hat[np.arange(len(x)), coach_choice]
        realised = q[np.arange(len(x)), best] - q[np.arange(len(x)), coach_choice]
        oracle = np.nanmax(np.where(legal, q, np.nan), 1) - q[np.arange(len(x)), coach_choice]
        report = []
        for m in (0, .02, .04, .08):
            o = held_out & (gain > m) & (best != coach_choice)
            report.append(f'm{m}: {o.sum()} ({o.sum() / max(held_out.sum(), 1):.1%}) {np.nanmean(realised[o]) if o.any() else 0:+.3f}')
        log(f'  {len(x)} labels; mean best-action headroom over the coach {np.nanmean(oracle):+.3f}; '
            f'held-out games overrides/realised: ' + ' · '.join(report))
        candidate = run / f'round-{r:03d}.json'
        q_net.save(candidate, f'value net round {r}, {len(x)} labels; throw targets: {args.throw_labels}')
        model = json.loads(candidate.read_text())
        model.update(decision='q-margin', margin=args.margin)
        model['throwLabels'] = args.throw_labels
        candidate.write_text(json.dumps(model, allow_nan=False) + '\n')
        cand, champ, gain_all, accepted = gate_candidate(runner, held, candidate, champion, state, args, r, log)
        state['history'].append(dict(round=r, policy=candidate.name, kind='worlds', gate=cand, championGate=champ,
                                     gain=gain_all, accepted=accepted, labels=int(len(x)), throwLabels=args.throw_labels,
                                     seconds=time.time() - t0))
        if accepted:
            state['champion'] = candidate.name
        state['round'] = r
        write_state(run, state)


def evaluate(args):
    run = Path(args.run).resolve()
    runner = Runner(run, args.workers)
    state = json.loads((run / 'state.json').read_text())
    _, held = run_banks(run, state) if (run / 'team_banks.json').exists() else load_banks(Path(state['source']))
    games = field(held, args.field, random.Random(args.seed))
    for policy in args.policies:
        mode = 'coach-evaluate' if policy == 'coach' else 'evaluate'
        path = run / state['champion'] if policy in ('coach', 'champion') else Path(policy)
        print(f'{policy:>30s} {fmt(runner.evaluate(games, path, mode))}', flush=True)


def audit(args):
    """Refit saved world labels with stable game groups in a separate output directory."""
    run = Path(args.run).resolve()
    state = json.loads((run / 'state.json').read_text())
    schema = json.loads((run / 'schema.json').read_text())
    names = schema['featureNames']
    if names[-3:] != ['coach_action_0', 'coach_action_1', 'coach_action_2']:
        raise ValueError('audit requires the coach-hint feature schema')
    labels_path = run / 'labels_worlds.npz'
    with np.load(labels_path) as labels:
        x, legal, q, kinds, game = [labels[k] for k in ['x', 'legal', 'q', 'kinds', 'game']]
    held = grouped_holdout(game, state['seed'])
    output = Path(args.output).resolve()
    output.mkdir(parents=True, exist_ok=False)
    net = Net(names, hidden=args.q_hidden, seed=state['round'], rules_version=schema.get('rulesVersion'))
    net.fit_values(x[~held], legal[~held], q[~held], np.ones((~held).sum()),
                   epochs=args.q_epochs, seed=state['round'])
    diagnostics = value_diagnostics(net.forward(x)[2][:, :3], legal, q, x[:, -3:].argmax(1), kinds, held, args.margin)
    policy = output / 'values.json'
    net.save(policy, 'isolated stable-game validation audit; no promotion')
    model = json.loads(policy.read_text())
    model.update(decision='q-margin', margin=args.margin)
    write_json(policy, model)
    report = dict(source=str(run), status='labels_complete',
                  labelsSHA256=hashlib.sha256(labels_path.read_bytes()).hexdigest(),
                  policySHA256=hashlib.sha256(policy.read_bytes()).hexdigest(),
                  sourceSHA256={p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                                for p in [Path(__file__), ROOT / 'coach_validation.py']},
                  configuration=dict(seed=state['round'], splitSeed=state['seed'], hidden=args.q_hidden,
                                     epochs=args.q_epochs, margin=args.margin, field=args.field,
                                     evaluationSeed=args.seed),
                  trainingGames=int(len(np.unique(game[~held]))),
                  validationGames=int(len(np.unique(game[held]))), byKind=diagnostics,
                  deployment='unchanged',
                  limitations=['Grouped label validation shares training rosters, not complete games.',
                               'Previously generated worlds retain their existing belief and timing assumptions.',
                               'Shield labels sample an incoming move rather than replaying the actual prompt.',
                               'Historical held-out rosters were already used for candidate selection.',
                               'Ablations are exploratory comparisons, not independent confirmation.'])
    for kind, values in diagnostics.items():
        print(f'{kind}: {values}', flush=True)
    write_json(output / 'audit.json', report)
    if args.evaluate:
        _, teams = run_banks(run, state) if (run / 'team_banks.json').exists() else load_banks(Path(state['source']))
        write_json(output / 'evaluation-teams.json', teams)
        games = field(teams, args.field, random.Random(args.seed))
        report.update(status='evaluating', gamesPerPolicy=len(games),
                      generatorSHA256=hashlib.sha256(GENERATOR.read_bytes()).hexdigest(),
                      inputSHA256={p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                                   for p in (run / 'inputs').iterdir() if p.is_file()})
        write_json(output / 'audit.json', report)
        runner = Runner(run, args.workers, scratch=output / 'scratch')
        baseline = runner.evaluate(games, run / state['champion'], scores_path=output / 'baseline-games.json')
        report['baseline'] = baseline
        report['ablations'] = {}
        for name, disabled in [('all-kinds', []), ('no-shield', ['shield']), ('switch-only', ['throw', 'shield'])]:
            variant = dict(model, kindMargins={kind: 1e9 for kind in disabled})
            path = output / f'{name}.json'
            write_json(path, variant)
            result = runner.evaluate(games, path, scores_path=output / f'{name}-games.json')
            report['ablations'][name] = dict(scores=result, delta=result['all'] - baseline['all'])
            write_json(output / 'audit.json', report)
            print(f'{name}: {fmt(result)}; delta {100 * (result["all"] - baseline["all"]):+.2f} points', flush=True)
        if hashlib.sha256(GENERATOR.read_bytes()).hexdigest() != report['generatorSHA256']:
            raise ValueError('generator changed during audit; do not compare these results')
    report['status'] = 'complete'
    write_json(output / 'audit.json', report)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    c = sub.add_parser('clone')
    c.add_argument('run'); c.add_argument('--source', required=True)
    c.add_argument('--games', type=int, default=8000); c.add_argument('--field', type=int, default=60)
    c.add_argument('--hidden', type=int, default=64); c.add_argument('--epochs', type=int, default=20)
    c.add_argument('--seed', type=int, default=3000001); c.add_argument('--workers', type=int, default=8)
    i = sub.add_parser('iterate')
    i.add_argument('run'); i.add_argument('--rounds', type=int, default=1)
    i.add_argument('--games', type=int, default=20000); i.add_argument('--branches', type=int, default=8)
    i.add_argument('--field', type=int, default=60); i.add_argument('--epochs', type=int, default=20)
    i.add_argument('--lr', type=float, default=1e-3); i.add_argument('--decay', type=float, default=.7)
    i.add_argument('--margin', type=float, default=.03); i.add_argument('--q-hidden', type=int, default=128)
    i.add_argument('--q-epochs', type=int, default=20)
    i.add_argument('--min-gain', type=float, default=.005); i.add_argument('--coach-slack', type=float, default=.01)
    i.add_argument('--style-slack', type=float, default=.01)
    i.add_argument('--workers', type=int, default=8)
    w = sub.add_parser('worlds')
    w.add_argument('run'); w.add_argument('--rounds', type=int, default=1)
    w.add_argument('--games', type=int, default=4000); w.add_argument('--branches', type=int, default=8)
    w.add_argument('--worlds', type=int, default=16); w.add_argument('--field', type=int, default=200)
    w.add_argument('--margin', type=float, default=.04); w.add_argument('--q-hidden', type=int, default=128)
    w.add_argument('--q-epochs', type=int, default=30); w.add_argument('--lr', type=float, default=1e-3)
    w.add_argument('--min-gain', type=float, default=.005); w.add_argument('--coach-slack', type=float, default=.01)
    w.add_argument('--style-slack', type=float, default=.01)
    w.add_argument('--workers', type=int, default=12)
    w.add_argument('--throw-labels', choices=['worlds', 'replay'], default='worlds',
                   help='use exact counterfactual replay outcomes for throws in a separate dataset')
    w.add_argument('--decay', type=float, default=.7, help='age weight for exact throw labels when replay mode is enabled')
    e = sub.add_parser('evaluate')
    e.add_argument('run'); e.add_argument('policies', nargs='+', help="policy paths, 'champion' or 'coach'")
    e.add_argument('--field', type=int, default=60); e.add_argument('--seed', type=int, default=99)
    e.add_argument('--workers', type=int, default=8)
    a = sub.add_parser('audit', help='isolated refit of saved world labels with stable grouped validation')
    a.add_argument('run'); a.add_argument('--output', required=True)
    a.add_argument('--q-hidden', type=int, default=128); a.add_argument('--q-epochs', type=int, default=30)
    a.add_argument('--margin', type=float, default=.04); a.add_argument('--evaluate', action='store_true')
    a.add_argument('--field', type=int, default=60); a.add_argument('--seed', type=int, default=4000037)
    a.add_argument('--workers', type=int, default=4)
    args = parser.parse_args()
    if args.workers < 1 or args.field < 1:
        parser.error('workers and field must be positive')
    if args.command in ('clone', 'iterate', 'worlds') and not 2 <= args.games < 10_000_000:
        parser.error('games must be between 2 and 9,999,999')
    if args.command in ('iterate', 'worlds') and (
            args.rounds < 1 or args.branches < 1 or args.q_epochs < 1 or args.q_hidden < 1
            or not np.isfinite([args.min_gain, args.coach_slack, args.style_slack, args.margin, args.lr]).all()
            or min(args.min_gain, args.coach_slack, args.style_slack, args.margin) < 0 or args.lr <= 0):
        parser.error('rounds, branches, network sizes and learning rate must be positive; gains/slacks/margins nonnegative')
    if args.command == 'audit' and (args.q_epochs < 1 or args.q_hidden < 1
                                     or not np.isfinite(args.margin) or args.margin < 0):
        parser.error('audit requires positive network sizes/epochs and a finite nonnegative margin')
    if args.command == 'worlds' and (args.worlds < 1 or not np.isfinite(args.decay) or not 0 < args.decay <= 1):
        parser.error('world count must be positive and decay must be in (0, 1]')
    {'clone': clone, 'iterate': iterate, 'worlds': iterate_worlds, 'evaluate': evaluate, 'audit': audit}[args.command](args)


if __name__ == '__main__':
    sys.exit(main())
