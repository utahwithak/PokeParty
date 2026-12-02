#!/usr/bin/env python3
"""Require the preselected new source before invoking the frozen resource scorer."""

import argparse
import json
from pathlib import Path

from evaluate_resource_recording import evaluate_frozen
from video_pipeline import digest, write_json


def validate_candidate(protocol, summary):
    if summary['sourceVideoId'] != protocol['candidate']['id']:
        raise ValueError('recording differs from the preselected candidate')
    exclusions = protocol['recordingExclusions']
    if any(summary['sourceVideoId'] == row['id']
           or summary['sourceSHA256'] == row['sourceSHA256'] for row in exclusions):
        raise ValueError('recording already used for development or evaluation')


def evaluate_candidate(protocol_path, examples, context):
    protocol = json.loads(protocol_path.read_text())
    if digest(Path(__file__)) != protocol['candidateEvaluatorSHA256']:
        raise ValueError('candidate evaluator differs from frozen protocol')
    summary = json.loads((examples / 'summary.json').read_text())
    validate_candidate(protocol, summary)
    report = evaluate_frozen(protocol_path, examples, context)
    report['preselectedCandidateValidated'] = True
    report['previousRecordingExclusionsValidated'] = True
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('examples', type=Path)
    parser.add_argument('--context', type=Path, required=True)
    parser.add_argument('--protocol', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    report = evaluate_candidate(args.protocol, args.examples, args.context)
    args.output.mkdir(parents=True, exist_ok=False)
    write_json(args.output / 'evaluation.json', report)
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
