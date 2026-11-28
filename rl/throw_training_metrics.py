"""Validation action selection matching the deployed conservative throw chain."""

import zlib

import numpy as np


def validation_split(keys, mode='pair'):
    """Hold out pairs, or entire canonical rosters on both sides of a battle.

    Roster mode drops cross-partition battles so no held-out roster contributes
    training gradients. Keys without simulator roster provenance fail closed.
    """
    held_out = lambda key: zlib.crc32(key.encode()) % 10 == 0
    if mode == 'pair':
        validation = np.asarray([held_out(k) for k in keys], dtype=bool)
        return ~validation, validation
    if mode != 'roster':
        raise ValueError('unknown validation split')
    pairs = []
    for key in keys:
        sides = key.split(' vs ')
        if len(sides) != 2:
            raise ValueError('roster split requires simulator team-pair keys')
        canonical = []
        for side in sides:
            members = side.split('+')
            if len(members) != 3 or any(not m.strip() for m in members) or len(set(members)) != 3:
                raise ValueError('roster split requires three distinct members per side')
            canonical.append('+'.join(sorted(members)))
        pairs.append([held_out(roster) for roster in canonical])
    partitions = np.asarray(pairs, dtype=bool).reshape(-1, 2)
    return ~partitions.any(axis=1), partitions.all(axis=1)


def conservative_actions(values, legal_mask, base_actions, margin):
    """Values use 100-rating units; margin is in rating points, as in throwNetPlayer."""
    rows = np.arange(len(values))
    if margin < 0 or not np.isfinite(margin):
        raise ValueError("override margin must be finite and nonnegative")
    if not np.isfinite(values).all():
        raise ValueError("predicted action values must be finite")
    if np.any(legal_mask[rows, base_actions] <= 0):
        raise ValueError("base action must be legal")
    best = np.where(legal_mask > 0, values, -np.inf).argmax(1)
    improvement = (values[rows, best] - values[rows, base_actions]) * 100
    return np.where(improvement > margin, best, base_actions)


def base_advantage_loss(values, targets, legal_mask, base_actions):
    """Fit legal action advantages over the base; return MSE and its exact value gradient."""
    rows = np.arange(len(values))
    mask = np.array(legal_mask, dtype=float, copy=True)
    if np.any(mask[rows, base_actions] <= 0):
        raise ValueError('base action must be legal')
    mask[rows, base_actions] = 0
    count = mask.sum()
    if count <= 0:
        raise ValueError('advantage loss needs an alternative legal action')
    predicted = values - values[rows, base_actions, None]
    actual = targets - targets[rows, base_actions, None]
    error = (predicted - actual) * mask
    gradient = 2 * error / count
    gradient[rows, base_actions] -= gradient.sum(axis=1)
    return float((error ** 2).sum() / count), gradient


def override_metrics(values, legal_mask, base_actions, ratings, margin):
    """Report whether conservative overrides helped on held-out rollout labels, in rating points."""
    pick = conservative_actions(values, legal_mask, base_actions, margin)
    rows = np.arange(len(values))
    delta = ratings[rows, pick] - ratings[rows, base_actions]
    changed = pick != base_actions
    best = np.where(legal_mask > 0, ratings, -np.inf).max(axis=1)
    return {'decisions': len(values), 'overrides': int(changed.sum()),
            'helpfulOverrides': int(((delta > 0) & changed).sum()),
            'harmfulOverrides': int(((delta < 0) & changed).sum()),
            'neutralOverrides': int(((delta == 0) & changed).sum()),
            'meanGainRating': float(delta.mean()),
            'meanOverrideGainRating': float(delta[changed].mean()) if changed.any() else 0.0,
            'baseRegret': float((best - ratings[rows, base_actions]).mean()),
            'policyRegret': float((best - ratings[rows, pick]).mean())}
