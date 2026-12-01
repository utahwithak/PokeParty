#!/usr/bin/env python3
"""Correct a numerical gate boundary and run its previously missed confirmation."""

import argparse
import json
from pathlib import Path
import random
import shutil

import coach_iteration as ci
from coach_validation import assess_gate, evaluation_banks
from credit_assignment_training import CreditRunner
from selective_coach_training import paired_interval
from start_verified_training import digest, verify_frozen


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run',type=Path)
    parser.add_argument('--generation',type=int,default=5)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    run,output=args.run.resolve(),args.output.resolve()
    job=json.loads((run/'training.json').read_text());verify_frozen(run,job)
    original=run/f'check-{args.generation:04d}-gate.json'
    gate=json.loads(original.read_text());config=job['configuration']
    output.mkdir(parents=True,exist_ok=False)
    shutil.copy2(original,output/'original-gate.json')
    shutil.copy2(Path(__file__).parent/'coach_validation.py',output/'corrected-coach-validation.py')
    shutil.copy2(__file__,output/'reassess_gate_boundary.py')
    report=dict(status='running',generation=args.generation,sourceRun=str(run),
        originalGateSHA256=digest(original),sourceGeneratorSHA256=job['generatorSHA256'],
        correctedValidationSHA256=digest(output/'corrected-coach-validation.py'),
        correction='Absolute tolerance 1e-12 in score comparisons; mathematical thresholds unchanged.',
        candidates={},selected=None,accepted=False)
    passing=[]
    for name,row in gate['learners'].items():
        assessment=assess_gate(row['candidate'],row['coach'],.005,.01,.01)
        report['candidates'][name]=dict(original=row['assessment'],corrected=assessment)
        if assessment['passed']:passing.append((assessment['gain'],name))
    if not passing:
        report.update(status='complete',interpretation='No missed nomination after correction.')
        ci.write_json(output/'audit.json',report);return
    _,name=max(passing)
    report['selected']=name
    policy=run/gate['learners'][name]['policy']
    saved_scores=json.loads((run/f'check-{args.generation:04d}-{name}.json').read_text())
    if digest(policy)!=saved_scores['policySHA256']:
        raise ValueError('screened policy changed')
    report['policySHA256']=digest(policy)
    report['policy']=gate['learners'][name]['policy']
    ci.write_json(output/'audit.json',report)
    _,bank=evaluation_banks(json.loads((run/'team_banks.json').read_text())['heldOut'],config['seed'])
    games=ci.field(bank,config['confirmField'],random.Random(config['seed']+args.generation*2+1))
    ci.write_json(output/'games.json',games)
    runner=CreditRunner(run,2,config)
    runner.scratch=output/'scratch';runner.scratch.mkdir()
    paths=[output/f'{label}.json' for label in ['candidate','coach']]
    candidate=runner.evaluate(games,policy,mode='sample',scores_path=paths[0])
    coach=runner.evaluate(games,run/'reference-hint.json',mode='coach',scores_path=paths[1])
    assessment=assess_gate(candidate,coach,.005,.01,.01)
    interval=paired_interval(*paths,config['seed'])
    head_to_head=candidate['champion']>=.51
    report.update(status='complete',confirmation=dict(candidate=candidate,coach=coach,
        assessment=assessment,paired=interval,headToHeadAtLeast51=head_to_head),
        accepted=assessment['passed'] and interval['lower95']>0 and head_to_head,
        interpretation='Corrected prespecified nomination and missed confirmation, not new hyperparameter tuning or app deployment.')
    ci.write_json(output/'audit.json',report)
    print(json.dumps(report,indent=2))


if __name__=='__main__':main()
