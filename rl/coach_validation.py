"""Validation helpers for coach iteration; no policy or run mutations."""

import hashlib
import json

import numpy as np


def roster_key(team):
    # Reordering, alternate moves and shadow variants must not cross the split.
    return tuple(sorted(member['speciesId'].removesuffix('_shadow') for member in team))


def grouped_holdout(groups, seed, fraction=.1):
    """Stable membership: appending groups never changes an existing assignment."""
    if not 0 < fraction < 1:
        raise ValueError('holdout fraction must be between zero and one')
    groups = np.asarray(groups)
    if groups.ndim != 1:
        raise ValueError('one game group per decision required')
    unique, inverse = np.unique(groups, return_inverse=True)
    assignments = []
    for group in unique:
        digest = hashlib.sha256(f'{seed}:{group}'.encode()).digest()
        assignments.append(int.from_bytes(digest[:8], 'big') / 2 ** 64 < fraction)
    held = np.asarray(assignments, dtype=bool)[inverse]
    if not held.any() or held.all():
        raise ValueError('need more independent games for nonempty training and validation splits')
    return held


def evaluation_banks(teams, seed):
    """Disjoint screening/confirmation rosters, fixed across rounds."""
    unique = {roster_key(t): t for t in teams}
    if len(unique) < 4:
        raise ValueError('need at least four held-out rosters for screening and confirmation')
    ordered = sorted(unique, key=lambda key: hashlib.sha256(
        json.dumps([seed, key], separators=(',', ':')).encode()).digest())
    middle = len(ordered) // 2
    return ([unique[k] for k in ordered[:middle]], [unique[k] for k in ordered[middle:]])


def assess_gate(candidate, champion, min_gain, style_slack, coach_slack):
    styles = ['balanced', 'pressure', 'patient', 'champion']
    if not all(np.isfinite(report[key]) and 0 <= report[key] <= 1
               for report in (candidate, champion) for key in styles + ['all']):
        raise ValueError('gate requires finite scores between zero and one')
    deltas = {style: candidate[style] - champion[style] for style in styles}
    gain = candidate['all'] - champion['all']
    # Scores are averages of discrete outcomes; subtraction can put an exact
    # threshold a few floating-point ulps below its mathematical value.
    tolerance = 1e-12
    checks = dict(meanGain=gain >= min_gain - tolerance,
                  noStyleRegression=all(delta >= -style_slack - tolerance for delta in deltas.values()),
                  coachRegression=deltas['champion'] >= -coach_slack - tolerance)
    return dict(gain=gain, byStyle=deltas, checks=checks, passed=all(checks.values()))


def replay_throw_labels(worlds, exact):
    """Replace throw targets only after proving both runs sampled the same states.

    Simulator truth is used for outcome labels, never appended to public features.
    """
    if worlds['prefixMismatches'] or exact['prefixMismatches']:
        raise ValueError('replay prefix mismatch; refusing mixed-source labels')
    if (worlds['score'] != exact['score'] or worlds['featureNames'] != exact['featureNames']
            or len(worlds['labels']) != len(exact['labels'])):
        raise ValueError('world and exact runs have different baselines or samples')
    labels = []
    for sampled, actual in zip(worlds['labels'], exact['labels']):
        if any(sampled[k] != actual[k] for k in ['x', 'kind', 'legal', 'base', 'clock']):
            raise ValueError('world and exact labels describe different decisions')
        source = actual if sampled['kind'] == 'throw' else sampled
        if not all(source['q'][a] is not None and np.isfinite(source['q'][a])
                   and 0 <= source['q'][a] <= 1 for a in source['legal']):
            raise ValueError('missing legal action outcomes')
        labels.append(dict(source, source='exact-replay' if sampled['kind'] == 'throw' else 'public-worlds'))
    return dict(worlds, labels=labels)


def value_diagnostics(predicted, legal, q, coach, kinds, held, margin):
    """Report policy changes against labels by kind, strictly on held-out games.

    These are gains in the label generator's worlds, not measured battle gains.
    Count games separately elsewhere; decisions within one game are correlated.
    """
    predicted, q = np.asarray(predicted), np.asarray(q)
    legal, held = np.asarray(legal, bool), np.asarray(held, bool)
    coach, kinds = np.asarray(coach), np.asarray(kinds)
    if (predicted.shape != q.shape or q.ndim != 2 or q.shape[1] != 3
            or legal.shape != q.shape or any(len(v) != len(q) for v in (coach, kinds, held))
            or not legal.any(1).all() or not np.isin(coach, [0, 1, 2]).all()
            or not legal[np.arange(len(q)), coach].all()
            or not np.isfinite(predicted[legal]).all()):
        raise ValueError('invalid value diagnostic inputs')
    best = np.where(legal, predicted, -np.inf).argmax(1)
    ids = np.arange(len(q))
    gain = predicted[ids, best] - predicted[ids, coach]
    realised = q[ids, best] - q[ids, coach]
    overrides = (best != coach) & (gain > margin)
    report = {}
    for kind in ['all', 'throw', 'shield', 'switch']:
        selected = held & ((kinds == kind) if kind != 'all' else True)
        changed = selected & overrides
        known = changed & np.isfinite(realised)
        report[kind] = dict(decisions=int(selected.sum()), overrides=int(changed.sum()),
                            labelledOverrides=int(known.sum()),
                            predictedGain=float(gain[known].mean()) if known.any() else None,
                            labelGain=float(realised[known].mean()) if known.any() else None)
    return report
