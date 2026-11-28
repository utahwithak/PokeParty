#!/usr/bin/env python3
"""Train a broad-only control and measure the repair curriculum on identical screening matchups."""

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

from review_battler import policy_games
from train_battler import ROOT, digest, summarize


def broad_dataset(combined, repairs):
    """Remove only the verified appended repair suffix, preserving broad sample order."""
    if not repairs or not combined.endswith(repairs):
        raise ValueError('combined dataset does not end with its captured repair examples')
    broad = combined[:-len(repairs)]
    if not broad or not broad.endswith(b'\n'):
        raise ValueError('invalid broad dataset boundary')
    return broad


def compare_reports(mixed, broad):
    if any(mixed[key] != broad[key] for key in ('seed', 'energyBias', 'teams', 'players')):
        raise ValueError('ablation scenarios differ')
    opponents = sorted(set(mixed['players']) - {'chain', 'chain2'})
    if not opponents:
        raise ValueError('missing field opponents')
    expected = len(mixed['teams']) * (len(mixed['teams']) - 1) // 2
    expected *= len(mixed['players']) * (len(mixed['players']) - 1) // 2 * 4
    if len(mixed['games']) != expected or len(broad['games']) != expected:
        raise ValueError('incomplete league report')
    baseline_mixed = policy_games(mixed, 'chain', opponents)
    baseline_broad = policy_games(broad, 'chain', opponents)
    if not baseline_mixed or baseline_mixed != baseline_broad:
        raise ValueError('unchanged baseline did not reproduce on the same matchups')
    full = policy_games(mixed, 'chain2', opponents)
    control = policy_games(broad, 'chain2', opponents)
    if full.keys() != control.keys() or full.keys() != baseline_mixed.keys():
        raise ValueError('candidate matchups are not paired')
    field = {}
    for opponent in opponents:
        keys = [key for key in full if key[0] == opponent]
        if not keys:
            raise ValueError('missing opponent matchups')
        deltas = [full[key]['score'] - control[key]['score'] for key in keys]
        field[opponent] = {'pairedGames': len(keys), 'mixedMinusBroad': sum(deltas) / len(deltas),
                           'improvedGames': sum(d > 0 for d in deltas),
                           'regressedGames': sum(d < 0 for d in deltas)}
    return {'seed': mixed['seed'], 'energyBias': mixed['energyBias'], 'field': field,
            'meanMixedMinusBroad': sum(row['mixedMinusBroad'] for row in field.values()) / len(field)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run_dir', type=Path, help='completed train_battler run with curriculum')
    parser.add_argument('--output', type=Path, required=True, help='new comparison directory')
    parser.add_argument('--workers', type=int, default=4)
    args = parser.parse_args()
    if args.workers < 1:
        parser.error('workers must be positive')
    run = args.run_dir.resolve()
    source = json.loads((run / 'manifest.json').read_text())
    if source['status'] != 'complete' or 'curriculumMix' not in source:
        parser.error('source must be a completed curriculum training run')
    checks = {run / 'engine/generate': source['generatorSHA256'],
              run / 'throw_dataset.jsonl': source['datasetSHA256'],
              run / 'throw_candidate.json': source['candidateSHA256']}
    checks.update({run / 'inputs' / name: entry['sha256'] for name, entry in source['inputs'].items()})
    for name in ('rl/train_throw.py', 'rl/throw_training_metrics.py'):
        checks[run / 'source' / name] = source['sourceSHA256'][name]
    for path, expected in checks.items():
        if digest(path) != expected:
            parser.error(f'source artifact changed: {path}')
    broad = broad_dataset((run / 'throw_dataset.jsonl').read_bytes(), (run / 'inputs/curriculum.jsonl').read_bytes())
    if len(broad.splitlines()) != source['curriculumMix']['broadPositions']:
        parser.error('broad dataset size disagrees with source manifest')
    features = json.loads((run / 'throw_meta.json').read_text())['featureNames']
    if features != json.loads((run / 'throw_candidate.json').read_text())['featureNames']:
        parser.error('feature schema differs from verified source candidate')
    import numpy
    config = source['configuration']
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(run / 'inputs', output / 'inputs')
    shutil.copytree(run / 'engine', output / 'engine')
    trainer = output / 'trainer'
    trainer.mkdir()
    for name in ('train_throw.py', 'throw_training_metrics.py'):
        shutil.copy2(run / 'source/rl' / name, trainer / name)
    shutil.copy2(run / 'throw_meta.json', output / 'throw_meta.json')
    shutil.copy2(run / 'manifest.json', output / 'source-manifest.json')
    shutil.copy2(run / 'throw_candidate.json', output / 'mixed-candidate.json')
    dataset = output / 'throw_dataset.jsonl'
    dataset.write_bytes(broad)
    manifest = {'schemaVersion': 1, 'status': 'running', 'sourceRun': str(run),
                'sourceManifestSHA256': digest(run / 'manifest.json'),
                'pythonVersion': sys.version, 'numpyVersion': numpy.__version__, 'sourceChecks': {str(p): h for p, h in checks.items()},
                'broadDatasetSHA256': digest(dataset), 'conditions': [], 'deployment': 'unchanged',
                'interpretation': 'Paired screening diagnostic of one training seed; not independent confirmation or a confidence claim.',
                'limitations': ['Both policies were selected using broad-play validation; evaluation reuses the source screening teams.',
                                'Training policies have different sample counts and optimization paths; this is an experimental control.',
                                'These simulator throw/hold results do not establish live battle improvement.']}
    environment = dict(os.environ, RL_WORKERS=str(args.workers), OPENBLAS_NUM_THREADS=str(args.workers),
                       VECLIB_MAXIMUM_THREADS=str(args.workers), OMP_NUM_THREADS=str(args.workers))

    def execute(command, log):
        command = list(map(str, command))
        with (output / 'commands.jsonl').open('a') as history:
            history.write(json.dumps({'argv': command, 'cwd': str(ROOT)}) + '\n')
        print(f'Running {log}', flush=True)
        with (output / log).open('w') as stream:
            subprocess.run(command, cwd=ROOT, env=environment, stdout=stream, stderr=subprocess.STDOUT, check=True)

    def save():
        pending = output / 'comparison.json.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(output / 'comparison.json')

    try:
        save()
        candidate = output / 'broad-candidate.json'
        execute([sys.executable, trainer / 'train_throw.py', dataset, candidate,
                 '--selection-margin', config['margin']], 'train.log')
        manifest['broadCandidateSHA256'] = digest(candidate)
        base = [output / 'inputs' / f'throw_base_{i}.json' for i in range(len(config['base_chain']))]
        reports = []
        for seed in config['eval_seeds']:
            for bias in config['biases']:
                name = f'eval-{seed}-bias-{bias}'
                original = json.loads((run / f'{name}.json').read_text())
                if original['seed'] != seed or original['energyBias'] != bias:
                    raise ValueError('source evaluation condition differs from manifest')
                shutil.copy2(run / f'{name}.json', output / f'{name}-mixed.json')
                teams = output / f'{name}-teams.json'
                teams.write_text(json.dumps(original['teams']) + '\n')
                report = output / f'{name}-broad.json'
                execute([output / 'engine/generate', output / 'inputs', config['pool_size'], output / 'inputs',
                         '--blind-league', len(original['teams']), '--teams', teams, '--seed', seed,
                         '--bias', bias, '--offmeta', 0, '--margin', config['margin'],
                         '--throw-chain', ','.join(map(str, base)), '--throw-chain2',
                         ','.join(map(str, [*base, candidate])), '--players', ','.join(original['players']),
                         '--league-report', report], f'{name}.log')
                control = json.loads(report.read_text())
                row = compare_reports(original, control)
                row.update(mixedReportSHA256=digest(output / f'{name}-mixed.json'), broadReportSHA256=digest(report))
                manifest['conditions'].append(row)
                reports.append(control)
                save()
        manifest.update(status='complete', meanMixedMinusBroad=sum(
            row['meanMixedMinusBroad'] for row in manifest['conditions']) / len(manifest['conditions']),
            broadSummary=summarize(reports))
        print(f'Complete. Mixed minus broad field score: {manifest["meanMixedMinusBroad"]:+.2%}', flush=True)
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
