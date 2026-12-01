#!/usr/bin/env python3
"""Preserve a stopped research run and fork its exact state with an audited gate fix."""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import shutil

import coach_iteration as ci
from start_verified_training import digest, verify_frozen


def fork(source, audit, output):
    source,audit,output=source.resolve(),audit.resolve(),output.resolve()
    job=json.loads((source/'training.json').read_text())
    state=json.loads((source/'state.json').read_text())
    correction=json.loads((audit/'audit.json').read_text())
    if job['status']!='stopped' or (source/'worker.lock').exists():
        raise ValueError('parent must stop and release its worker lock before forking')
    if correction['status']!='complete' or Path(correction['sourceRun'])!=source:
        raise ValueError('completed reassessment for this exact parent required')
    verify_frozen(source,job)
    for name,lineage in state['learners'].items():
        for key in ['policy','optimizer']:
            if digest(source/lineage[key])!=lineage[key+'SHA256']:
                raise ValueError(f'{name} committed {key} changed')
    validation=Path(__file__).parent/'coach_validation.py'
    if digest(validation)!=correction['correctedValidationSHA256']:
        raise ValueError('validation differs from the reassessed version')
    if correction['accepted'] and state['champion']!='coach':
        raise ValueError('an existing incumbent requires a separate paired comparison')
    shutil.copytree(source,output,ignore=shutil.ignore_patterns(
        'scratch','STOP','worker.lock','worker.pid','training.log','log.txt','__pycache__'))
    shutil.copytree(audit,output/'validation-amendment',ignore=shutil.ignore_patterns('scratch'))
    shutil.copy2(source/'source/coach_validation.py',output/'validation-amendment/validation-before.py')
    shutil.copy2(validation,output/'source/coach_validation.py')
    amendment=dict(kind='floating-point gate-boundary correction',tolerance=1e-12,
        thresholdsUnchanged=True,committedGeneration=state['generation'],
        parentRun=str(source),parentManifestSHA256=digest(source/'training.json'),
        parentStateSHA256=digest(source/'state.json'),
        beforeSHA256=job['sourceSHA256']['coach_validation.py'],afterSHA256=digest(validation),
        reassessment='validation-amendment/audit.json',reassessmentAccepted=correction['accepted'])
    state.setdefault('validationAmendments',[]).append(amendment)
    if correction['accepted']:
        state['champion']=correction['policy']
    job.update(status='prepared',phase='validation_amendment_ready',
        createdAt=datetime.now(timezone.utc).isoformat(),parentRun=str(source),
        validationAmendment=amendment,retainedPolicy=state['champion'])
    job.pop('pid',None);job.pop('error',None)
    job['sourceSHA256']['coach_validation.py']=digest(output/'source/coach_validation.py')
    verify_frozen(output,job)
    for name,expected in job['artifactSHA256'].items():
        if digest(output/name)!=expected:
            raise ValueError('frozen initialization changed while forking')
    ci.write_json(output/'training.json',job)
    ci.write_json(output/'state.json',state)
    ci.write_json(output/'validation-amendment/amendment.json',amendment)
    print(json.dumps(dict(run=str(output),generation=state['generation'],champion=state['champion'],amendment=amendment),indent=2))


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source',type=Path)
    parser.add_argument('--audit',type=Path,required=True)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args();fork(args.source,args.audit,args.output)


if __name__=='__main__':main()
