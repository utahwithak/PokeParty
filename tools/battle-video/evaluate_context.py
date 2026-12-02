#!/usr/bin/env python3
"""Development ablation of earlier resource observations on already inspected recordings."""

import argparse
from collections import Counter
import json
import math
from pathlib import Path

from evaluate_behavior import score_predictions
from evaluate_recording import records, run_evaluation
from video_pipeline import digest, json_lines, write_json

BASE = ('ownHealthBand', 'opponentHealthBand', 'availableOwnShields')
TEAM = ('lastObservedOwnLivingCount', 'lastObservedOpponentLivingCount')
ENERGY = ('lastObservedReadyMoveCount',)
FEATURE_SETS = {'health_and_shields': BASE, 'plus_team_counts': BASE+TEAM,
                'plus_charge_readiness': BASE+TEAM+ENERGY}


def joined_records(examples, context_directory):
    summary=json.loads((examples/'summary.json').read_text())
    context_summary=json.loads((context_directory/'summary.json').read_text())
    if (context_summary['inputSHA256'] != digest(examples/'inputs.jsonl')
            or context_summary['sourceSHA256'] != summary['sourceSHA256']):
        raise ValueError('context belongs to a different source/input export')
    inputs=list(json_lines(examples/'inputs.jsonl'))
    contexts=list(json_lines(context_directory/'context.jsonl'))
    by_id={r['id']:r for r in contexts}
    if len(by_id)!=len(contexts) or set(by_id)!={r['id'] for r in inputs}:
        raise ValueError('context IDs must match input IDs exactly once')
    validated=records(examples,summary['sourceVideoId'])
    for source,record in zip(inputs,validated,strict=True):
        row=by_id[source['id']];context=row['context']
        if row['battleId']!=source['battleId'] or row['inputAt']!=source['input']['timestamp']:
            raise ValueError('context battle/cutoff mismatch')
        observed=context['observedAt']
        if observed is not None:
            allowed={(f['timestamp'],f['path']) for f in source['input']['frameHistory']}
            if observed>=row['inputAt'] or (observed,context['frame']) not in allowed:
                raise ValueError('context is not earlier evidence from this battle')
        elif any(context.get(k) is not None for k in TEAM+ENERGY):
            raise ValueError('resource values without evidence')
        values=dict(zip(BASE,record['x'][2:],strict=True))
        for name in TEAM+ENERGY:
            value=context[name]
            if value is not None:
                low,high=(0,2) if name in ENERGY else (1,3)
                if type(value) is not int or not low<=value<=high:
                    raise ValueError('invalid resource observation')
            values[name]='unknown' if value is None else str(value)
        record['values']=values
    return validated


def fit_categorical(train, names):
    """Same fixed alpha=1 and training-only vocabularies for every ablation."""
    classes=Counter(r['y'] for r in train)
    vocabulary={name:{r['values'][name] for r in train} for name in names}
    counts={name:Counter((r['y'],r['values'][name]) for r in train) for name in names}
    def predict(values):
        scores={}
        for y in (False,True):
            score=math.log((classes[y]+1)/(len(train)+2))
            for name in names:
                score+=math.log((counts[name][y,values[name]]+1)/(classes[y]+len(vocabulary[name])+1))
            scores[y]=score
        return scores[True]>scores[False]
    return predict


def ablation(train, test):
    predictors={name:fit_categorical(train,names) for name,names in FEATURE_SETS.items()}
    predictions=[dict(id=r['id'],battleId=r['battleId'],observedShield=r['y'],
        predictions={name:fn(r['values']) for name,fn in predictors.items()}) for r in test]
    return dict(featureSets={name:list(names) for name,names in FEATURE_SETS.items()},
        metrics=score_predictions(predictions),predictions=predictions)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--train-examples',type=Path,required=True)
    parser.add_argument('--train-context',type=Path,required=True)
    parser.add_argument('--test-examples',type=Path,required=True)
    parser.add_argument('--test-context',type=Path,required=True)
    parser.add_argument('--protocol',type=Path,required=True)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    protocol=json.loads(args.protocol.read_text())
    if args.train_examples.resolve()!=Path(protocol['trainingExamples']).resolve():
        parser.error('training export differs from frozen source')
    reference=run_evaluation(args.protocol,args.test_examples)
    train=joined_records(args.train_examples,args.train_context)
    test=joined_records(args.test_examples,args.test_context)
    report=ablation(train,test)
    report.update(status='development-after-inspection',trainingDecisions=len(train),evaluationDecisions=len(test),
        originalFrozenMetrics=reference['metrics'],
        sourceContextSummaries=[json.loads((p/'summary.json').read_text()) for p in [args.train_context,args.test_context]],
        contextSHA256=[digest(p/'context.jsonl') for p in [args.train_context,args.test_context]],
        evaluatorSHA256=digest(Path(__file__)),hyperparameterSearch=False,policyTrainingStarted=False,
        interpretation='Fixed resource feature ablation on two already inspected recordings. New context design/calibration used these videos, so this is development evidence, not a clean independent test. '
        'Team counts are pixel proposals. Readiness is a reviewed earlier observation, not exact/current energy. Unknowns retained. No identities, media clocks, outcomes, incoming move names or commentary are model features.')
    args.output.mkdir(parents=True,exist_ok=False)
    write_json(args.output/'evaluation.json',report)
    print(json.dumps({k:v for k,v in report.items() if k not in ('predictions','originalFrozenMetrics')},indent=2))


if __name__ == '__main__':
    main()
