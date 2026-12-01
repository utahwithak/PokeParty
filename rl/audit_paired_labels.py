#!/usr/bin/env python3
"""Audit a paired-credit run: greedy drift per generation and held-out label stability.

    audit_paired_labels.py drift RUN [--learner hint-paired]
    audit_paired_labels.py holdout RUN --pairings 64 --scratch /tmp/dir [--continuations 6]

`holdout` recollects generation-1 labels from the initial policy with extra
continuations, selects the best action on the first half and scores it on the
second. Continuations only reseed the learner's own actions after the fork, so
held-out stability measures within-world determinism, not public-state value.
"""

import argparse
import json
from pathlib import Path
import random

import numpy as np

import coach_iteration as ci
from credit_assignment_training import CreditRunner
from public_battle_ppo import PPO, masked_probabilities


def load(run, learner, generation):
    path = run / ('initial' if generation == 0 else f'generation-{generation:04d}') / f'{learner}.json'
    return PPO.load(path, path.with_name(f'{learner}-optimizer.json'))


def probabilities(agent, x, legal):
    return masked_probabilities(agent.forward(x)[2][:, :3], legal)


def drift(run, learner):
    labels = np.load(run / 'generation-0001' / f'{learner.split("-")[0]}-paired-labels.npz')
    x, legal, kinds = labels['x'], labels['legal'], labels['kinds']
    multi = legal.sum(1) > 1
    hinted = learner.startswith('hint')
    initial = probabilities(load(run, learner, 0), x, legal).argmax(1)
    generations = sorted(int(p.name.split('-')[1]) for p in run.glob('generation-*'))
    report = []
    for g in [0] + generations:
        p = probabilities(load(run, learner, g), x, legal)
        top = np.sort(p, 1)
        row = dict(generation=g, agreeInitial=float((p.argmax(1) == initial)[multi].mean()),
                   medianTopMargin=float(np.median((top[:, -1] - top[:, -2])[multi])))
        if hinted:
            coach = x[:, -3:].argmax(1)
            row['agreeCoach'] = {k: float((p.argmax(1) == coach)[multi & (kinds == k)].mean())
                                 for k in ['throw', 'shield', 'switch']}
        report.append(row)
    return report


def holdout(run, learner, pairings, scratch, continuations):
    config = dict(json.loads((run / 'training.json').read_text())['configuration'], continuations=continuations)
    runner = CreditRunner(run, config['workers'], config)
    runner.scratch = Path(scratch)
    runner.scratch.mkdir(parents=True, exist_ok=True)
    banks = json.loads((run / 'team_banks.json').read_text())
    games = ci.field(banks['training'], pairings, random.Random(config['seed'] + 1))
    rows = [r for p in runner.many(games, run / 'initial' / f'{learner}.json', 'paired') for r in p['labels']]
    x = np.array([r['x'] for r in rows])
    legal = np.zeros((len(rows), 3), bool)
    for i, r in enumerate(rows):
        legal[i, r['legal']] = True
    scores = np.array([[[np.nan if s[a] is None else s[a] for a in range(3)] for s in r['rolloutScores']]
                       for r in rows], float)
    kinds = np.array([r['kind'] for r in rows])
    old = probabilities(load(run, learner, 0), x, legal)
    greedy, n, half = old.argmax(1), np.arange(len(rows)), continuations // 2
    report = []
    for select, test in [(slice(0, half), slice(half, None)), (slice(half, None), slice(0, half))]:
        with np.errstate(invalid='ignore'):
            qa, qb = np.nanmean(scores[:, select], 1), np.nanmean(scores[:, test], 1)
        # Same rule as paired_objective: best measured action, advantage over the collector > 0.05.
        baseline = (old * np.where(legal, qa, 0)).sum(1)
        target = np.where(legal, qa, -np.inf).argmax(1)
        labelled = (qa[n, target] - baseline > .05) & (target != greedy)
        selected, held = qa[n, target] - qa[n, greedy], qb[n, target] - qb[n, greedy]
        entry = dict(select=[select.start, select.stop], labels=int(labelled.sum()), rows=len(rows),
                     selectedGain=float(selected[labelled].mean()), heldOutGain=float(held[labelled].mean()))
        entry['byKind'] = {k: dict(n=int((labelled & (kinds == k)).sum()),
                                   heldOutGain=float(held[labelled & (kinds == k)].mean())) for k in ['throw', 'shield', 'switch']}
        entry['winLossMargin'] = dict(n=int((labelled & (selected >= 1)).sum()),
                                      heldOutGain=float(held[labelled & (selected >= 1)].mean()))
        report.append(entry)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=['drift', 'holdout'])
    parser.add_argument('run', type=Path)
    parser.add_argument('--learner', default='hint-paired')
    parser.add_argument('--pairings', type=int, default=64)
    parser.add_argument('--continuations', type=int, default=6)
    parser.add_argument('--scratch', type=Path)
    parser.add_argument('--output', type=Path, help='write the JSON report here (the runner prints progress to stdout)')
    args = parser.parse_args()
    run = args.run.resolve()
    if args.command == 'drift':
        result = drift(run, args.learner)
    else:
        if args.scratch is None:
            parser.error('holdout needs --scratch outside the frozen run')
        result = holdout(run, args.learner, args.pairings, args.scratch, args.continuations)
    text = json.dumps(result, indent=1)
    if args.output:
        args.output.write_text(text + '\n')
    else:
        print(text)


if __name__ == '__main__':
    main()
