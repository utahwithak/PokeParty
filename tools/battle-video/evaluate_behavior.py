#!/usr/bin/env python3
"""Small, whole-battle shield-behavior diagnostic; never an optimal-action policy."""

import argparse
from collections import Counter
import json
import math
from pathlib import Path

from video_pipeline import digest, json_lines, write_json

# Explicit whitelist: no timestamps, IDs, announced incoming moves or outcomes.
FEATURES = ('ownActive', 'opponentActive', 'ownHealthBand',
            'opponentHealthBand', 'availableOwnShields')


def features(row):
    facts = row['input']['visibleFactsReviewed']
    if not (facts.get('shieldPromptVisible') or facts.get('incomingAttackVisible')) or facts.get('incomingMoveKnown') is not False:
        raise ValueError('requires an earlier incoming attack or shield prompt with unknown incoming move')
    result = tuple(str(facts[key]) for key in FEATURES)
    if facts['availableOwnShields'] not in (1, 2):
        raise ValueError('a zero-shield attack is not a player shield choice')
    return result


def dataset(inputs, labels, held_out):
    if len({r['id'] for r in inputs}) != len(inputs) or len({r['id'] for r in labels}) != len(labels):
        raise ValueError('duplicate example IDs')
    label_map = {r['id']: r for r in labels}
    if set(label_map) != {r['id'] for r in inputs}:
        raise ValueError('input/label IDs differ')
    if not held_out <= {r['battleId'] for r in inputs}:
        raise ValueError('unknown held-out battle')
    train, test = [], []
    for row in inputs:
        label = label_map[row['id']]
        action = label['action']
        if action['type'] != 'shield' or type(action['use']) is not bool:
            raise ValueError('shield-only dataset required')
        if row['input']['timestamp'] >= label['actionEvidenceAt']:
            raise ValueError('action evidence must follow the input')
        record = dict(id=row['id'], battleId=row['battleId'], x=features(row), y=action['use'])
        (test if row['battleId'] in held_out else train).append(record)
    if not train or not test:
        raise ValueError('need both training and held-out battles')
    return train, test


def fit(train):
    """Fixed Laplace-smoothed categorical naive Bayes; no test-set tuning."""
    classes = Counter(r['y'] for r in train)
    vocabulary = [set(r['x'][i] for r in train) for i in range(len(FEATURES))]
    counts = [Counter((r['y'], r['x'][i]) for r in train) for i in range(len(FEATURES))]
    majority = classes[True] > classes[False]  # ties decline
    by_species = {}
    for name in vocabulary[0]:
        group = Counter(r['y'] for r in train if r['x'][0] == name)
        by_species[name] = group[True] > group[False] if group[True] != group[False] else majority

    def predict(x):
        scores = {}
        for y in (False, True):
            score = math.log((classes[y]+1)/(len(train)+2))
            for i, value in enumerate(x):
                # One extra category reserves probability mass for unseen values.
                score += math.log((counts[i][y, value]+1)/(classes[y]+len(vocabulary[i])+1))
            scores[y] = score
        return scores[True] > scores[False]

    return dict(majority=lambda x: majority,
                own_species=lambda x: by_species.get(x[0], majority),
                categorical_naive_bayes=predict)


def score_predictions(predictions):
    metrics = {}
    for name in predictions[0]['predictions']:
        correct = sum(p['predictions'][name] == p['observedShield'] for p in predictions)
        per_battle = {}
        for battle in sorted({r['battleId'] for r in predictions}):
            subset = [p for p in predictions if p['battleId'] == battle]
            per_battle[battle] = dict(correct=sum(p['predictions'][name] == p['observedShield'] for p in subset),
                                      decisions=len(subset))
        recall = {}
        for y in (False, True):
            subset = [p for p in predictions if p['observedShield'] == y]
            recall[str(y)] = sum(p['predictions'][name] == y for p in subset)/len(subset) if subset else None
        metrics[name] = dict(correct=correct, decisions=len(predictions), accuracy=correct/len(predictions),
            perBattle=per_battle, meanBattleAccuracy=sum(b['correct']/b['decisions'] for b in per_battle.values())/len(per_battle),
            recall=recall, balancedAccuracy=sum(recall.values())/2 if None not in recall.values() else None)
    return metrics


def evaluate(train, test):
    predictors = fit(train)
    predictions = [dict(id=r['id'], battleId=r['battleId'], observedShield=r['y'],
                        predictions={name: fn(r['x']) for name, fn in predictors.items()}) for r in test]
    return dict(trainingBattles=sorted({r['battleId'] for r in train}),
                evaluationBattles=sorted({r['battleId'] for r in test}),
                trainingDecisions=len(train), evaluationDecisions=len(test),
                trainingShieldChoices=sum(r['y'] for r in train),
                evaluationShieldChoices=sum(r['y'] for r in test),
                features=list(FEATURES), metrics=score_predictions(predictions), predictions=predictions,
                interpretation='Development diagnostic of observed behavior, not optimal actions or battle performance. '
                'Manually reviewed visible features; automatic state extraction is not evaluated. '
                'Same creator, team and recording; too few independent battles to establish generalization.',
                policyTrainingStarted=False, hyperparameterSearch=False)


def leave_one_battle_out(inputs, labels):
    battles = sorted({r['battleId'] for r in inputs})
    folds, predictions = [], []
    for battle in battles:
        train, test = dataset(inputs, labels, {battle})
        report = evaluate(train, test)
        predictions.extend(report['predictions'])
        folds.append({k: report[k] for k in ('trainingBattles', 'evaluationBattles', 'trainingDecisions', 'evaluationDecisions', 'metrics')})
    return dict(method='leave-one-battle-out', battles=len(battles), decisions=len(predictions),
                features=list(FEATURES), metrics=score_predictions(predictions), predictions=predictions, folds=folds,
                interpretation='Exploratory same-recording behavior diagnostic. Each choice predicted using other battles only. '
                'Reviewed inputs, same team/player/video; no independent recording test, optimality or battle-strength evidence.',
                policyTrainingStarted=False, hyperparameterSearch=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('examples', type=Path)
    split = parser.add_mutually_exclusive_group(required=True)
    split.add_argument('--hold-out', action='append')
    split.add_argument('--leave-one-battle-out', action='store_true')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    inputs = list(json_lines(args.examples/'inputs.jsonl'))
    labels = list(json_lines(args.examples/'labels.jsonl'))
    if args.leave_one_battle_out:
        report = leave_one_battle_out(inputs, labels)
    else:
        train, test = dataset(inputs, labels, set(args.hold_out))
        report = evaluate(train, test)
    report['sourceSummary'] = json.loads((args.examples/'summary.json').read_text())
    report['inputSHA256'] = digest(args.examples/'inputs.jsonl')
    report['labelSHA256'] = digest(args.examples/'labels.jsonl')
    args.output.mkdir(parents=True, exist_ok=False)
    write_json(args.output/'evaluation.json', report)
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
