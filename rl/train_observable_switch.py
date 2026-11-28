#!/usr/bin/env python3
"""Distill privileged switch trajectories into an observable-input classifier.

Local validation measures imitation, not battle improvement. Partitions are
assigned by the experiment with both rosters held out, never by individual rows.
"""

import argparse
import json
from pathlib import Path

import numpy as np


def load_dataset(path, names):
    rows = [json.loads(s) for s in path.read_text().splitlines()]
    if not rows or any(r['partition'] not in ('train', 'validation') or len(r['x']) != len(names)
                       or r['y'] not in r['legal'] or any(a not in (0, 1, 2) for a in r['legal']) for r in rows):
        raise ValueError('invalid observable switch labels')
    rosters = {part: {tuple(roster) for r in rows if r['partition'] == part for roster in r['rosters']}
               for part in ('train', 'validation')}
    if not all(rosters.values()) or rosters['train'] & rosters['validation']:
        raise ValueError('switch partitions must contain disjoint rosters')
    x = np.asarray([r['x'] for r in rows], dtype=np.float32)
    if not np.isfinite(x).all():
        raise ValueError('nonfinite switch features')
    mask = np.zeros((len(rows), 3), dtype=bool)
    for i, row in enumerate(rows):
        mask[i, row['legal']] = True
    return rows, x, np.array([r['y'] for r in rows]), mask, np.array([r['partition'] == 'validation' for r in rows])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dataset', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--epochs', type=int, default=80)
    args = parser.parse_args()
    if args.epochs < 1:
        parser.error('epochs must be positive')
    names = json.loads((args.dataset.parent / 'switch_meta.json').read_text())['featureNames']
    rows, x, targets, legal, val = load_dataset(args.dataset, names)
    rng = np.random.default_rng(7)
    params = []
    for a, b in [(len(names), 64), (64, 64), (64, 3)]:
        params.extend([rng.normal(0, np.sqrt(2 / a), (a, b)).astype(np.float32), np.zeros(b, dtype=np.float32)])
    momentum, variance = [[np.zeros_like(p) for p in params] for _ in range(2)]

    def forward(values, mask):
        w1, b1, w2, b2, w3, b3 = params
        h1 = np.maximum(values @ w1 + b1, 0)
        h2 = np.maximum(h1 @ w2 + b2, 0)
        z = np.where(mask, h2 @ w3 + b3, -1e9)
        e = np.exp(z - z.max(axis=1, keepdims=True))
        return h1, h2, e / e.sum(axis=1, keepdims=True)

    best, checkpoint, step = np.inf, None, 0
    for epoch in range(args.epochs):
        order = rng.permutation(np.where(~val)[0])
        for offset in range(0, len(order), 256):
            ids = order[offset:offset + 256]
            h1, h2, probability = forward(x[ids], legal[ids])
            dq = probability.copy()
            dq[np.arange(len(ids)), targets[ids]] -= 1
            dq /= len(ids)
            dh2 = (dq @ params[4].T) * (h2 > 0)
            dh1 = (dh2 @ params[2].T) * (h1 > 0)
            gradients = [x[ids].T @ dh1, dh1.sum(0), h1.T @ dh2, dh2.sum(0), h2.T @ dq, dq.sum(0)]
            step += 1
            for i, (p, gradient) in enumerate(zip(params, gradients)):
                momentum[i] = .9 * momentum[i] + .1 * gradient
                variance[i] = .999 * variance[i] + .001 * gradient ** 2
                p -= .001 * (momentum[i] / (1 - .9 ** step)) / (np.sqrt(variance[i] / (1 - .999 ** step)) + 1e-8)
        probability = forward(x[val], legal[val])[2]
        loss = float(-np.log(probability[np.arange(val.sum()), targets[val]] + 1e-9).mean())
        if loss < best:
            best, checkpoint = loss, [p.copy() for p in params]
        if epoch % 10 == 0:
            print(f'epoch {epoch + 1}: held-out imitation loss {loss:.4f}', flush=True)
    params = checkpoint
    prediction = forward(x[val], legal[val])[2].argmax(1)
    output = dict(featureNames=names, hidden=64, information='observable switch inputs; privileged trajectory teacher',
                  validationLoss=best, validationAccuracy=float((prediction == targets[val]).mean()),
                  trainingPositions=int((~val).sum()), validationPositions=int(val.sum()))
    output.update({k: p.tolist() for k, p in zip(['W1', 'b1', 'W2', 'b2', 'W3', 'b3'], params)})
    args.output.write_text(json.dumps(output) + '\n')


if __name__ == '__main__':
    main()
