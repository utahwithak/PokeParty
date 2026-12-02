#!/usr/bin/env python3
"""Evaluate reviewed choices from a new recording using the frozen pilot protocol."""

import argparse
from collections import Counter
import json
from pathlib import Path

import evaluate_behavior
from video_pipeline import digest, json_lines, write_json


def records(directory, video_id):
    inputs = list(json_lines(directory/'inputs.jsonl'))
    labels = list(json_lines(directory/'labels.jsonl'))
    by_id = {r['id']: r for r in labels}
    if (len(by_id) != len(labels) or len({r['id'] for r in inputs}) != len(inputs)
            or set(by_id) != {r['id'] for r in inputs}):
        raise ValueError('duplicate or misaligned input/label IDs')
    result = []
    for row in inputs:
        label = by_id[row['id']]
        if label['action']['type'] != 'shield' or type(label['action']['use']) is not bool:
            raise ValueError('requires reviewed shield choices')
        if row['input']['timestamp'] >= label['actionEvidenceAt']:
            raise ValueError('evidence must follow the input')
        result.append(dict(id=f'{video_id}/{row["id"]}', battleId=f'{video_id}/{row["battleId"]}',
                           x=evaluate_behavior.features(row), y=label['action']['use']))
    if not result:
        raise ValueError('empty recording dataset')
    return result


def run_evaluation(protocol_path, test_directory):
    protocol = json.loads(protocol_path.read_text())
    training = Path(protocol['trainingExamples'])
    for name, key in [('inputs', 'trainingInputSHA256'), ('labels', 'trainingLabelSHA256')]:
        if digest(training/f'{name}.jsonl') != protocol[key]:
            raise ValueError('training data differs from frozen protocol')
    if digest(Path(evaluate_behavior.__file__)) != protocol['evaluatorSHA256']:
        raise ValueError('classifier code differs from frozen protocol')
    if list(evaluate_behavior.FEATURES) != protocol['features']:
        raise ValueError('features differ from frozen protocol')
    train_summary = json.loads((training/'summary.json').read_text())
    test_summary = json.loads((test_directory/'summary.json').read_text())
    train_id, test_id = train_summary['sourceVideoId'], test_summary['sourceVideoId']
    if train_id != protocol['trainingVideoId']:
        raise ValueError('unexpected training recording')
    if train_id == test_id or train_summary['sourceSHA256'] == test_summary['sourceSHA256']:
        raise ValueError('evaluation must use a different source recording')
    train = records(training, train_id)
    test = records(test_directory, test_id)
    # Fitting happens inside evaluate(), on train alone; test labels only score predictions.
    report = evaluate_behavior.evaluate(train, test)
    own_vocabulary = {r['x'][0] for r in train}
    opponent_vocabulary = {r['x'][1] for r in train}
    report.update(method='frozen-independent-recording', trainingVideoId=train_id, evaluationVideoId=test_id,
        protocolSHA256=digest(protocol_path), evaluatorSHA256=protocol['evaluatorSHA256'],
        trainingInputSHA256=protocol['trainingInputSHA256'], trainingLabelSHA256=protocol['trainingLabelSHA256'],
        evaluationInputSHA256=digest(test_directory/'inputs.jsonl'), evaluationLabelSHA256=digest(test_directory/'labels.jsonl'),
        evaluationSource=test_summary,
        unseenOwnSpecies=sorted({r['x'][0] for r in test} - {r['x'][0] for r in train}),
        unseenOpponentSpecies=sorted({r['x'][1] for r in test} - {r['x'][1] for r in train}),
        choicesWithUnseenOwnSpecies=sum(r['x'][0] not in own_vocabulary for r in test),
        choicesWithUnseenOpponentSpecies=sum(r['x'][1] not in opponent_vocabulary for r in test),
        predictionCounts={name: dict(Counter('shield' if p['predictions'][name] else 'decline'
                                           for p in report['predictions'])) for name in report['metrics']},
        interpretation='Observed shield behavior using manually reviewed visible features. '
        'New recording labels excluded from fitting and parameter selection. '
        'Different player/team; report unseen species and small sample size. '
        'No evidence of optimal play, automatic extraction accuracy or coach improvement.')
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('examples', type=Path)
    parser.add_argument('--protocol', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    report = run_evaluation(args.protocol, args.examples)
    args.output.mkdir(parents=True, exist_ok=False)
    write_json(args.output/'evaluation.json', report)
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
