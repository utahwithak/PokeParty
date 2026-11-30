#!/usr/bin/env python3
"""Fit a small public-behavior classifier with roster-disjoint validation."""

import argparse
import json
import math
from pathlib import Path

import numpy as np


CLASSES = ['balanced', 'pressure', 'patient', 'champion']
FEATURES = [
    'opponent_charges', 'own_charges', 'mean_revealed_charge_cost', 'mean_revealed_charge_power',
    'expensive_charge_fraction', 'mean_running_time_between_opponent_charges', 'opponent_shields_spent',
    'shield_fraction_of_own_charges', 'mean_visible_hp_before_shield', 'early_shields', 'late_shields',
    'visible_field_changes', 'running_time', 'resolved_opponent_charges',
    'mean_charge_power_rank_in_public_prior', 'mean_charge_cost_rank_in_public_prior', 'comparable_charge_fraction']


def state_features(s):
    """Independent counterpart to the native public-state feature projection."""
    n, own, resolved = s['opponentCharges'], s['ownCharges'], s['resolvedOpponentCharges']
    compared = s['comparedCharges']
    return [n / 20, own / 20, s['opponentCost'] / max(1, resolved) / 100,
            s['opponentPower'] / max(1, resolved) / 200, s['expensiveCharges'] / max(1, resolved),
            s['chargeRunningMilliseconds'] / max(1, n) / 20000, s['shieldsSpent'] / 2,
            s['shieldsSpent'] / max(1, own), s['shieldHP'] / max(1, s['shieldHPReadings']),
            s['earlyShields'] / 2, s['lateShields'] / 2, s['fieldChanges'] / 5,
            s['runningMilliseconds'] / 120000, resolved / 20,
            s['relativePower'] / max(1, compared), s['relativeCost'] / max(1, compared), compared / max(1, resolved)]


def probabilities(x, weights, bias, temperature=1):
    logits = (x @ weights + bias) / temperature
    logits -= logits.max(axis=1, keepdims=True)
    p = np.exp(logits)
    return p / p.sum(axis=1, keepdims=True)


def episode_weights(rows):
    counts = {}
    for row in rows:
        counts[row['episode']] = counts.get(row['episode'], 0) + 1
    weights = np.array([1 / counts[r['episode']] for r in rows])
    return weights / weights.sum()


def metrics(rows, p):
    target = np.array([CLASSES.index(r['style']) for r in rows])
    weights = episode_weights(rows)
    loss = float(-(weights * np.log(np.maximum(p[np.arange(len(rows)), target], 1e-12))).sum())
    final = {}
    for i, row in enumerate(rows):
        final[row['episode']] = i
    indices = np.array(list(final.values()))
    truth = target[indices]
    predicted = p[indices].argmax(axis=1)
    confusion = np.zeros((4, 4), dtype=int)
    for a, b in zip(truth, predicted):
        confusion[a, b] += 1
    recall = [float(confusion[i, i] / max(1, confusion[i].sum())) for i in range(4)]
    return dict(episodeWeightedLogLoss=loss, uniformLogLoss=math.log(4),
                finalEpisodeAccuracy=float(np.mean(truth == predicted)), finalEpisodes=len(indices),
                perClassRecall=dict(zip(CLASSES, recall)), confusion=confusion.tolist(),
                brier=float((weights * ((p - np.eye(4)[target]) ** 2).sum(axis=1)).sum()))


def validated_rows(rows):
    partitions = {}
    for partition in ['train', 'validation']:
        selected = [r for r in rows if r['partition'] == partition and r['evidence'] > 0]
        if not selected or {r['style'] for r in selected} != set(CLASSES):
            raise ValueError('both partitions require behavior evidence for all four classes')
        if any(len(r['x']) != len(FEATURES) or not np.isfinite(r['x']).all() for r in selected):
            raise ValueError('invalid public feature vector')
        partitions[partition] = selected
    rosters = [{roster for r in partitions[p] for roster in r['rosters']} for p in ['train', 'validation']]
    if rosters[0] & rosters[1]:
        raise ValueError('training and validation rosters overlap')
    episodes = [{r['episode'] for r in partitions[p]} for p in ['train', 'validation']]
    if episodes[0] & episodes[1]:
        raise ValueError('training and validation episodes overlap')
    return partitions


def fit(rows, epochs=1200):
    partitions = validated_rows(rows)
    train, validation = partitions['train'], partitions['validation']
    raw = np.array([r['x'] for r in train], dtype=float)
    mean, scale = raw.mean(axis=0), np.maximum(raw.std(axis=0), .05)
    x = (raw - mean) / scale
    vx = (np.array([r['x'] for r in validation]) - mean) / scale
    y = np.eye(4)[[CLASSES.index(r['style']) for r in train]]
    sample_weights = episode_weights(train)
    w, b = np.zeros((len(FEATURES), 4)), np.zeros(4)
    mw, vw, mb, vb = np.zeros_like(w), np.zeros_like(w), np.zeros_like(b), np.zeros_like(b)
    best = (float('inf'), w.copy(), b.copy(), 0)
    for epoch in range(1, epochs + 1):
        error = (probabilities(x, w, b) - y) * sample_weights[:, None]
        dw, db = x.T @ error + .003 * w, error.sum(axis=0)
        mw, vw = .9 * mw + .1 * dw, .999 * vw + .001 * dw ** 2
        mb, vb = .9 * mb + .1 * db, .999 * vb + .001 * db ** 2
        w -= .03 * (mw / (1 - .9 ** epoch)) / (np.sqrt(vw / (1 - .999 ** epoch)) + 1e-8)
        b -= .03 * (mb / (1 - .9 ** epoch)) / (np.sqrt(vb / (1 - .999 ** epoch)) + 1e-8)
        if epoch % 10 == 0:
            loss = metrics(validation, probabilities(vx, w, b))['episodeWeightedLogLoss']
            if loss < best[0]:
                best = loss, w.copy(), b.copy(), epoch
    _, w, b, epoch = best
    # A bounded validation-only temperature fit reduces overconfident outputs.
    temperature = min([1., 1.5, 2., 3.], key=lambda t:
        metrics(validation, probabilities(vx, w, b, t))['episodeWeightedLogLoss'])
    report = metrics(validation, probabilities(vx, w, b, temperature))
    checks = dict(logLossAtLeastTenPercentBelowUniform=report['episodeWeightedLogLoss'] < .9 * math.log(4),
                  finalEpisodeAccuracyAtLeastSixtyPercent=report['finalEpisodeAccuracy'] >= .6,
                  eachClassRecallAtLeastFortyPercent=min(report['perClassRecall'].values()) >= .4)
    raw_w = w / scale[:, None]
    raw_b = b - mean @ raw_w
    return dict(modelKind='public-opponent-style-v1', featureNames=FEATURES, classes=CLASSES,
                weights=raw_w.T.tolist(), bias=raw_b.tolist(), temperature=temperature,
                selectedEpoch=epoch, trainingSamples=len(train), validationSamples=len(validation),
                trainingRosterKeys=sorted({k for r in train for k in r['rosters']}),
                validationRosterKeys=sorted({k for r in validation for k in r['rosters']}),
                validation=report, checks=checks, classificationGatePassed=all(checks.values()),
                limitations=['Synthetic four-style labels; human opponents can mix or change styles.',
                    'Validation prefixes are correlated; games receive equal total weight.',
                    'Classifying behavior does not establish improved battle outcomes.',
                    'Opening predictions are forced uniform until public behavior is observed.'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dataset', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    rows = [json.loads(line) for line in args.dataset.read_text().splitlines()]
    with args.output.open('x') as stream:
        stream.write(json.dumps(fit(rows), indent=2) + '\n')


if __name__ == '__main__':
    main()
