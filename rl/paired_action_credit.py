"""Direct action credit from matched own-policy continuations, without teacher targets."""

import numpy as np

from public_battle_ppo import PPO, masked_probabilities
from coach_iteration import RULES_VERSION


class ResearchAgent(PPO):
    def model(self):
        hinted = self.names[-3:] == ['coach_action_0', 'coach_action_1', 'coach_action_2']
        return dict(super().model(), rulesVersion=RULES_VERSION, switchCooldownMilliseconds=45000,
                    teacherActions=hinted, note='Persistent own-policy learner; paired action-credit or PPO research.')


def paired_objective(output, legal, values, old_probabilities, anchor=.5, entropy=.01):
    """Advantage-weighted corrective targets, anchored to the collecting policy.

    Each legal action has an outcome estimate from the same public state, random
    prefix and matched continuation seeds. No coach action is a target.
    """
    p = masked_probabilities(output[:, :3], legal)
    safe = np.maximum(p, 1e-300)
    old = np.maximum(old_probabilities, 1e-300)
    rewards = np.where(legal, 2 * values - 1, 0)
    baseline_score = (old_probabilities * np.where(legal, values, 0)).sum(axis=1)
    best_score = np.max(np.where(legal, values, -np.inf), axis=1)
    advantage = best_score - baseline_score
    strength = np.where(advantage > .05, 2 * advantage, 0)
    best = legal & np.isclose(values, best_score[:, None], rtol=0, atol=1e-12)
    target = best / best.sum(axis=1, keepdims=True)
    logp = np.log(safe)
    h = -(p * logp).sum(axis=1)
    kl = (old_probabilities * (np.log(old) - logp)).sum(axis=1)
    critic_target = (old_probabilities * rewards).sum(axis=1)
    error = output[:, 3] - critic_target
    n = len(p)
    gradient = np.zeros_like(output)
    gradient[:, :3] = strength[:, None] * (p - target)
    gradient[:, :3] += anchor * (p - old_probabilities)
    gradient[:, :3] += entropy * p * (logp + h[:, None])
    gradient[:, :3] /= n
    gradient[:, 3] = error / n
    loss = float((-strength * (target * logp).sum(axis=1) + anchor * kl - entropy * h + .5 * error**2).mean())
    return loss, gradient, dict(kl=float(kl.mean()), entropy=float(h.mean()),
                                expectedScore=float(((p * np.where(legal, values, 0)).sum(axis=1)).mean()))


def paired_update(agent, packets, epochs=3, lr=.0001, entropy=.01, batch_size=256):
    if not packets or any(p.get('rulesVersion') != RULES_VERSION or not p.get('stochastic') or
                          p['prefixMismatches'] or p['featureNames'] != agent.names for p in packets):
        raise ValueError('incompatible or inconsistent own-policy replay labels')
    if any(p.get('continuations', 0) < 2 for p in packets):
        raise ValueError('multiple matched continuations are required')
    if any(len(row.get('rolloutScores', [])) != p['continuations'] for p in packets for row in p['labels']):
        raise ValueError('raw rollout count differs from packet metadata')
    rows = [row for packet in packets for row in packet['labels']]
    if not rows:
        raise ValueError('no paired decision labels')
    x = np.asarray([r['x'] for r in rows])
    legal = np.zeros((len(rows), 3), bool)
    q = np.zeros((len(rows), 3))
    for index, row in enumerate(rows):
        choices = row['legal']
        if not choices or len(set(choices)) != len(choices) or any(a not in [0, 1, 2] for a in choices):
            raise ValueError('invalid paired legal mask')
        legal[index, choices] = True
        scores = row.get('rolloutScores')
        if scores is None or len(scores) < 2 or any(len(s) != 3 for s in scores):
            raise ValueError('missing paired rollout scores')
        for action in choices:
            value = row['q'][action]
            if value is None or not np.isfinite(value) or not 0 <= value <= 1:
                raise ValueError('missing legal action outcome')
            q[index, action] = value
            outcomes = [s[action] for s in scores]
            if any(s not in [0, .5, 1] for s in outcomes) or not np.isclose(np.mean(outcomes), value, rtol=1e-12, atol=1e-12):
                raise ValueError('paired outcome mean does not match raw rollouts')
    if x.shape != (len(rows), len(agent.names)) or not np.isfinite(x).all():
        raise ValueError('invalid paired features')
    original = agent.forward(x)[2]
    old = masked_probabilities(original[:, :3], legal)
    decisive = np.nanmax(np.where(legal, q, np.nan), axis=1) > np.nanmin(np.where(legal, q, np.nan), axis=1)
    losses, stopped = [], False
    for _ in range(epochs):
        order = agent.rng.permutation(len(rows))
        for start in range(0, len(rows), batch_size):
            ids = order[start:start+batch_size]
            h1, h2, out = agent.forward(x[ids])
            loss, gradient, stats = paired_objective(out, legal[ids], q[ids], old[ids], entropy=entropy)
            if stats['kl'] > .02:
                stopped = True
                break
            d2 = (gradient @ agent.params[4].T) * (h2 > 0)
            d1 = (d2 @ agent.params[2].T) * (h1 > 0)
            grads = [x[ids].T @ d1, d1.sum(0), h1.T @ d2, d2.sum(0), h2.T @ gradient, gradient.sum(0)]
            norm = np.sqrt(sum(float((g*g).sum()) for g in grads))
            if not np.isfinite(norm) or not np.isfinite(loss):
                raise ValueError('nonfinite paired update')
            agent.step += 1
            for index, (parameter, grad) in enumerate(zip(agent.params, grads)):
                grad *= min(1, .5 / max(norm, 1e-12))
                agent.m[index] = .9 * agent.m[index] + .1 * grad
                agent.v[index] = .999 * agent.v[index] + .001 * grad**2
                parameter -= lr * (agent.m[index]/(1-.9**agent.step)) / (np.sqrt(agent.v[index]/(1-.999**agent.step))+1e-8)
            losses.append(loss)
        if stopped:
            break
    updated = agent.forward(x)[2]
    _, _, after = paired_objective(updated, legal, q, old, entropy=entropy)
    before_score = float((old * q).sum(axis=1).mean())
    return dict(games=len(packets), decisions=len(rows), updates=len(losses),
        decisionsByKind={kind: sum(r['kind'] == kind for r in rows) for kind in ['throw', 'shield', 'switch']},
        decisiveDecisions=int(decisive.sum()), replayMismatches=sum(p['prefixMismatches'] for p in packets),
        continuations=packets[0]['continuations'], baselineScore=float(np.mean([p['score'] for p in packets])),
        klStopped=stopped, loss=float(np.mean(losses)) if losses else None,
        estimatedScoreBefore=before_score, estimatedScoreAfter=after['expectedScore'],
        interpretation='Training-label expected scores, not measured complete-game improvement.')
