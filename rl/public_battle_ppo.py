#!/usr/bin/env python3
"""Outcome-only PPO for joint public throw/shield/switch decisions. Import-safe."""

import json
from pathlib import Path

import numpy as np

KEYS = ['W1', 'b1', 'W2', 'b2', 'W3', 'b3']


def masked_probabilities(logits, legal):
    legal = np.asarray(legal, dtype=bool)
    if logits.shape != legal.shape or not legal.any(1).all() or not np.isfinite(logits).all():
        raise ValueError('invalid masked action logits')
    z = np.where(legal, logits, -np.inf)
    z -= z.max(1, keepdims=True)
    p = np.exp(z)
    return p / p.sum(1, keepdims=True)


def objective(output, legal, actions, old_logp, advantages, returns, clip=.2, entropy=.01):
    """Clipped policy loss, terminal-return value loss and exact output gradient."""
    n = len(output)
    p = masked_probabilities(output[:, :3], legal)
    logp = np.log(np.maximum(p, 1e-300))
    delta = logp[np.arange(n), actions] - old_logp
    ratio = np.exp(np.clip(delta, -20, 20))
    clipped = ((advantages > 0) & (ratio > 1 + clip)) | ((advantages < 0) & (ratio < 1 - clip))
    surrogate = np.minimum(ratio * advantages, np.clip(ratio, 1 - clip, 1 + clip) * advantages)
    h = -(p * logp).sum(1)
    error = output[:, 3] - returns
    loss = float((-surrogate + .5 * error ** 2 - entropy * h).mean())
    coef = np.where(clipped | (np.abs(delta) > 20), 0, ratio * advantages)
    dz = -coef[:, None] * (np.eye(3)[actions] - p) / n
    dz += entropy * p * (logp + h[:, None]) / n
    gradient = np.column_stack([dz, error / n])
    kl = float(((ratio - 1) - delta).mean())
    return loss, gradient, dict(entropy=float(h.mean()), approximateKL=kl, clipFraction=float(clipped.mean()))


class PPO:
    def __init__(self, names, hidden=32, seed=1):
        self.names, self.hidden = list(names), hidden
        self.rng = np.random.default_rng(seed)
        self.params = []
        for a, b in [(len(names), hidden), (hidden, hidden), (hidden, 4)]:
            self.params += [self.rng.normal(0, np.sqrt(2 / a), (a, b)), np.zeros(b)]
        self.params[-2] *= .01
        self.params[-2][:, 3] = 0
        self.m = [np.zeros_like(p) for p in self.params]
        self.v = [np.zeros_like(p) for p in self.params]
        self.step = 0

    def forward(self, x):
        w1, b1, w2, b2, w3, b3 = self.params
        h1 = np.maximum(x @ w1 + b1, 0)
        h2 = np.maximum(h1 @ w2 + b2, 0)
        return h1, h2, h2 @ w3 + b3

    def model(self):
        model = dict(modelKind='public-battle-ppo-v1', featureNames=self.names, hidden=self.hidden,
                     reward='terminal: win +1, draw 0, loss -1', teacherActions=False)
        model.update({k: p.tolist() for k, p in zip(KEYS, self.params)})
        return model

    def save(self, model_path, optimizer_path):
        Path(model_path).write_text(json.dumps(self.model(), allow_nan=False) + '\n')
        state = dict(step=self.step, rng=self.rng.bit_generator.state,
                     m=[p.tolist() for p in self.m], v=[p.tolist() for p in self.v])
        Path(optimizer_path).write_text(json.dumps(state, allow_nan=False) + '\n')

    @classmethod
    def load(cls, model_path, optimizer_path):
        model = json.loads(Path(model_path).read_text())
        if model['modelKind'] != 'public-battle-ppo-v1':
            raise ValueError('incorrect policy model kind')
        agent = cls(model['featureNames'], model['hidden'])
        for target, key in zip(agent.params, KEYS):
            value = np.asarray(model[key])
            if value.shape != target.shape or not np.isfinite(value).all():
                raise ValueError('invalid policy weights')
            target[:] = value
        state = json.loads(Path(optimizer_path).read_text())
        for key in ['m', 'v']:
            for target, value in zip(getattr(agent, key), state[key], strict=True):
                array = np.asarray(value)
                if array.shape != target.shape or not np.isfinite(array).all():
                    raise ValueError('invalid optimizer state')
                target[:] = array
        agent.step = int(state['step'])
        agent.rng.bit_generator.state = state['rng']
        return agent

    def update(self, episodes, epochs=3, batch_size=256, lr=.0003, entropy=.01):
        if not np.isfinite(entropy) or entropy < 0:
            raise ValueError('entropy coefficient must be finite and nonnegative')
        rows, returns = [], []
        counts = {kind: 0 for kind in ['throw', 'shield', 'switch']}
        for episode in episodes:
            if episode['featureNames'] != self.names or episode['score'] not in [0, .5, 1]:
                raise ValueError('invalid episode schema or terminal reward')
            for row in episode['transitions']:
                kind = row['input']['kind']
                if kind not in counts:
                    raise ValueError('invalid decision kind')
                counts[kind] += 1
                rows.append(row)
                returns.append(2 * episode['score'] - 1)
        if not rows:
            raise ValueError('no non-forced decisions in training batch')
        x = np.asarray([r['x'] for r in rows])
        actions = np.asarray([r['a'] for r in rows], dtype=int)
        old_logp = np.asarray([r['lp'] for r in rows])
        old_values = np.asarray([r['value'] for r in rows])
        legal = np.zeros((len(rows), 3), dtype=bool)
        for i, row in enumerate(rows):
            choices = row['input']['legal']
            if len(set(choices)) != len(choices) or not choices or any(a not in [0, 1, 2] for a in choices):
                raise ValueError('invalid legal action mask')
            legal[i, choices] = True
        if (x.shape != (len(rows), len(self.names)) or not np.isfinite(x).all()
                or np.any((actions < 0) | (actions > 2)) or not legal[np.arange(len(rows)), actions].all()
                or not np.isfinite(old_logp).all() or not np.isfinite(old_values).all()):
            raise ValueError('invalid public trajectory')
        original = self.forward(x)[2]
        p = masked_probabilities(original[:, :3], legal)
        if not np.allclose(np.log(p[np.arange(len(rows)), actions]), old_logp, rtol=1e-9, atol=1e-9):
            raise ValueError('trajectory was not generated by this frozen policy')
        if not np.allclose(original[:, 3], old_values, rtol=1e-9, atol=1e-9):
            raise ValueError('native and Python value predictions disagree')
        returns = np.asarray(returns)
        advantages = returns - old_values
        # Compute once from the behavior policy, never from changing PPO epochs.
        advantages = (advantages - advantages.mean()) / max(advantages.std(), 1e-8)
        losses, diagnostics = [], []
        stopped = False
        for _ in range(epochs):
            order = self.rng.permutation(len(rows))
            for start in range(0, len(order), batch_size):
                ids = order[start:start + batch_size]
                h1, h2, output = self.forward(x[ids])
                loss, gradient, stats = objective(output, legal[ids], actions[ids], old_logp[ids], advantages[ids], returns[ids], entropy=entropy)
                if stats['approximateKL'] > .03:
                    stopped = True
                    break
                dh2 = (gradient @ self.params[4].T) * (h2 > 0)
                dh1 = (dh2 @ self.params[2].T) * (h1 > 0)
                grads = [x[ids].T @ dh1, dh1.sum(0), h1.T @ dh2, dh2.sum(0), h2.T @ gradient, gradient.sum(0)]
                norm = np.sqrt(sum(float((g ** 2).sum()) for g in grads))
                if not np.isfinite(norm) or not np.isfinite(loss):
                    raise ValueError('non-finite PPO update')
                self.step += 1
                for i, (param, grad) in enumerate(zip(self.params, grads)):
                    grad *= min(1, .5 / max(norm, 1e-12))
                    self.m[i] = .9 * self.m[i] + .1 * grad
                    self.v[i] = .999 * self.v[i] + .001 * grad ** 2
                    param -= lr * (self.m[i] / (1 - .9 ** self.step)) / (np.sqrt(self.v[i] / (1 - .999 ** self.step)) + 1e-8)
                losses.append(loss)
                diagnostics.append(stats)
            if stopped:
                break
        updated = self.forward(x)[2]
        return dict(episodes=len(episodes), decisions=len(rows), decisionsByKind=counts, updates=len(losses),
                    meanReward=float(returns.mean()), meanGameReward=float(np.mean([2 * e['score'] - 1 for e in episodes])),
                    loss=float(np.mean(losses)) if losses else None, klStopped=stopped,
                    entropy=float(np.mean([d['entropy'] for d in diagnostics])) if diagnostics else None,
                    valueMSEBefore=float(np.mean((original[:, 3] - returns) ** 2)),
                    valueMSEAfter=float(np.mean((updated[:, 3] - returns) ** 2)))
