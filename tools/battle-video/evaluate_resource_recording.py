#!/usr/bin/env python3
"""Score a frozen resource model on a new recording, without fitting any model."""

import argparse
from collections import Counter
import json
import math
from pathlib import Path

import build_context
import evaluate_behavior
import evaluate_context
from video_pipeline import digest, write_json


def frozen_predictor(model):
    names=model['featureNames']
    classes={False:model['classCounts']['decline'],True:model['classCounts']['shield']}
    if (model['alpha']!=1 or not names or len(names)!=len(set(names))
            or any(type(v) is not int or v<0 for v in classes.values())
            or sum(classes.values())!=model['trainingDecisions'] or sum(classes.values())==0):
        raise ValueError('invalid frozen model parameters')
    counts={}
    for name in names:
        values=model['features'][name]
        if not values or len({r['value'] for r in values})!=len(values):
            raise ValueError('invalid frozen vocabulary')
        for key,y in [('decline',False),('shield',True)]:
            if any(type(r[key]) is not int or r[key]<0 for r in values) or sum(r[key] for r in values)!=classes[y]:
                raise ValueError('invalid frozen feature counts')
        counts[name]={r['value']:{False:r['decline'],True:r['shield']} for r in values}
    def predict(values):
        scores={}
        for y in (False,True):
            score=math.log((classes[y]+1)/(model['trainingDecisions']+2))
            for name in names:
                observed=counts[name].get(values[name],{}).get(y,0)
                score+=math.log((observed+1)/(classes[y]+len(counts[name])+1))
            scores[y]=score
        return scores[True]>scores[False]
    return predict


def evaluate_frozen(protocol_path, examples, context):
    protocol=json.loads(protocol_path.read_text())
    model_path=protocol_path.with_name('model.json')
    if digest(model_path)!=protocol['modelSHA256']:
        raise ValueError('frozen model hash mismatch')
    for module,key in [(build_context,'contextBuilderSHA256'),(evaluate_context,'contextEvaluatorSHA256'),
                       (evaluate_behavior,'originalFrozenEvaluatorSHA256')]:
        if digest(Path(module.__file__))!=protocol[key]:
            raise ValueError('resource code differs from frozen protocol')
    if digest(Path(__file__))!=protocol['resourceEvaluatorSHA256']:
        raise ValueError('resource evaluator differs from frozen protocol')
    summary=json.loads((examples/'summary.json').read_text())
    if (summary['sourceVideoId'] in protocol['developmentRecordingIds']
            or summary['sourceSHA256'] in protocol['developmentSourceSHA256']):
        raise ValueError('new recording required; source already used for development')
    model=json.loads(model_path.read_text())
    if model['featureNames']!=protocol['featureNames']:
        raise ValueError('feature definition mismatch')
    predict=frozen_predictor(model)
    test=evaluate_context.joined_records(examples,context)
    majority=model['classCounts']['shield']>model['classCounts']['decline']
    predictions=[dict(id=r['id'],battleId=r['battleId'],observedShield=r['y'],
        predictions=dict(training_majority=majority,resource_context=predict(r['values']))) for r in test]
    return dict(method='frozen-resource-independent-recording',evaluationVideoId=summary['sourceVideoId'],
        trainingDecisions=model['trainingDecisions'],evaluationDecisions=len(test),
        featureNames=model['featureNames'],metrics=evaluate_behavior.score_predictions(predictions),predictions=predictions,
        predictionCounts={name:dict(Counter('shield' if p['predictions'][name] else 'decline' for p in predictions))
                          for name in ['training_majority','resource_context']},
        protocolSHA256=digest(protocol_path),modelSHA256=digest(model_path),
        evaluationInputSHA256=digest(examples/'inputs.jsonl'),evaluationLabelSHA256=digest(examples/'labels.jsonl'),
        evaluationContextSHA256=digest(context/'context.jsonl'),
        modelFittingPerformed=False,policyTrainingStarted=False,
        interpretation='New-recording behavior prediction with frozen parameter counts. Context counts are pixel proposals and readiness is reviewed earlier evidence; this is not automatic annotation accuracy, optimal-action validation or coach evaluation.')


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('examples',type=Path)
    parser.add_argument('--context',type=Path,required=True)
    parser.add_argument('--protocol',type=Path,required=True)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    report=evaluate_frozen(args.protocol,args.examples,args.context)
    args.output.mkdir(parents=True,exist_ok=False)
    write_json(args.output/'evaluation.json',report)
    print(json.dumps(report,indent=2))


if __name__ == '__main__':
    main()
