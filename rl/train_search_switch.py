#!/usr/bin/env python3
"""Fit expected action advantages on learner-reached public observations."""

import argparse
import json
from pathlib import Path

import numpy as np

from train_observable_switch import load_dataset
from throw_training_metrics import base_advantage_loss


def select(q, legal, base, margin=.05):
    best = np.where(legal, q, -np.inf).argmax(1)
    return np.where(q[np.arange(len(q)), best] - q[np.arange(len(q)), base] > margin, best, base)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dataset', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--epochs', type=int, default=120)
    args = parser.parse_args()
    if args.epochs < 1:
        parser.error('epochs must be positive')
    names = json.loads((args.dataset.parent / 'switch_meta.json').read_text())['featureNames']
    rows, x, _, legal, val = load_dataset(args.dataset, names)
    targets = np.asarray([r['v'] for r in rows], dtype=np.float32)
    base = np.asarray([r['c'] for r in rows], dtype=int)
    if targets.shape != legal.shape or not np.isfinite(targets).all() or np.any((targets < 0) | (targets > 1)):
        raise ValueError('expected win-score targets must be finite probabilities')
    if not legal[np.arange(len(rows)), base].all():
        raise ValueError('baseline must be legal')
    rng = np.random.default_rng(7)
    params = []
    for a, b in [(len(names), 64), (64, 64), (64, 3)]:
        params.extend([rng.normal(0, np.sqrt(2 / a), (a, b)).astype(np.float32), np.zeros(b, dtype=np.float32)])
    moments, variances = [[np.zeros_like(p) for p in params] for _ in range(2)]

    def forward(values):
        h1 = np.maximum(values @ params[0] + params[1], 0)
        h2 = np.maximum(h1 @ params[2] + params[3], 0)
        return h1, h2, h2 @ params[4] + params[5]

    expected_best = np.where(legal[val], targets[val], -np.inf).max(1)
    def regret(q):
        actions = select(q, legal[val], base[val])
        return float((expected_best - targets[val][np.arange(val.sum()), actions]).mean())

    best = regret(np.zeros((val.sum(), 3)))
    baseline_regret = best
    checkpoint = [p.copy() for p in params]
    checkpoint[-2].fill(0)
    checkpoint[-1].fill(0)
    step = 0
    for epoch in range(args.epochs):
        order = rng.permutation(np.where(~val)[0])
        for start in range(0, len(order), 256):
            ids = order[start:start + 256]
            h1, h2, q = forward(x[ids])
            _, dq = base_advantage_loss(q, targets[ids], legal[ids], base[ids])
            dh2 = (dq @ params[4].T) * (h2 > 0)
            dh1 = (dh2 @ params[2].T) * (h1 > 0)
            gradients = [x[ids].T @ dh1, dh1.sum(0), h1.T @ dh2, dh2.sum(0), h2.T @ dq, dq.sum(0)]
            step += 1
            for i, (p, g) in enumerate(zip(params, gradients)):
                moments[i] = .9 * moments[i] + .1 * g
                variances[i] = .999 * variances[i] + .001 * g ** 2
                p -= .001 * (moments[i] / (1 - .9 ** step)) / (np.sqrt(variances[i] / (1 - .999 ** step)) + 1e-8)
        score = regret(forward(x[val])[2])
        if score < best:
            best, checkpoint = score, [p.copy() for p in params]
    params = checkpoint
    pick = select(forward(x[val])[2], legal[val], base[val])
    model = dict(featureNames=names, hidden=64, modelKind='belief-action-advantages-v1', overrideMargin=.05,
                 validationRegret=best, baselineRegret=baseline_regret, validationOverrides=int((pick != base[val]).sum()),
                 trainingPositions=int((~val).sum()), validationPositions=int(val.sum()),
                 interpretation='Local belief-model estimates; independent game outcomes still required.')
    model.update({k: p.tolist() for k, p in zip(['W1', 'b1', 'W2', 'b2', 'W3', 'b3'], params)})
    args.output.write_text(json.dumps(model) + '\n')
    print(json.dumps({k: model[k] for k in ['validationRegret', 'baselineRegret', 'validationOverrides']}), flush=True)


if __name__ == '__main__':
    main()
