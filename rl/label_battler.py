#!/usr/bin/env python3
"""Localize verified simulator regressions and export counterfactual throw labels."""

import argparse
import json
import os
import shutil
import subprocess
import zlib
from pathlib import Path

from train_battler import ROOT, digest
from training_artifacts import review_inputs


def validate_schema(report, names):
    if report.get('featureNames', names) != names or any(
            len(row['sample']['x']) != len(names) for row in report['labels']):
        raise ValueError('decision-label feature schema differs from candidate')


def summarize(case, report):
    for policy in ('candidate', 'baseline'):
        if report[policy] != {'score': case[policy + 'Score'], 'rating': case[policy + 'Rating']}:
            raise ValueError(f'{policy} outcome changed before decision labelling')
    opportunities = []
    for label in report['labels']:
        sample, outcomes = label['sample'], label['outcomes']
        if not label['replayVerified'] or len(outcomes) != len(sample['legal']):
            raise ValueError('unverified or incomplete branches')
        if sample['v'] != [row['rating'] for row in outcomes]:
            raise ValueError('trainer labels disagree with rollout ratings')
        chosen = sample['legal'].index(sample['c'])
        baseline_index = sample['legal'].index(label['baselineAction'])
        if outcomes[chosen] != report['candidate']:
            raise ValueError('original choice did not reproduce the candidate result')
        best = max(range(len(outcomes)), key=lambda i: (outcomes[i]['score'], outcomes[i]['rating']))
        if (outcomes[best]['score'], outcomes[best]['rating']) > (
                outcomes[chosen]['score'], outcomes[chosen]['rating']):
            opportunities.append({'decision': sample['decision'], 'chosen': sample['c'],
                                  'betterAction': sample['legal'][best], 'outcome': outcomes[best],
                                  'baselineAction': label['baselineAction'],
                                  'policyDivergence': label['baselineAction'] != sample['c'],
                                  'baselineChoiceImproves': (outcomes[baseline_index]['score'], outcomes[baseline_index]['rating']) >
                                  (outcomes[chosen]['score'], outcomes[chosen]['rating'])})
    return {'positions': len(report['labels']), 'localOpportunities': len(opportunities),
            'firstLocalOpportunity': next(iter(opportunities), None),
            'firstCostlyPolicyDivergence': next((r for r in opportunities if r['policyDivergence'] and r['baselineChoiceImproves']), None),
            'outcomeRepairs': sum(r['outcome']['score'] > case['candidateScore'] for r in opportunities)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reviews', type=Path, nargs='+', help='completed review directories')
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--output', type=Path, required=True, help='new output directory')
    args = parser.parse_args()
    reviews = []
    for folder in args.reviews:
        review = json.loads((folder / 'review.json').read_text())
        if review['status'] != 'complete' or not review['cases'] or any(
                not case['replayVerified'] for case in review['cases']):
            parser.error('all source cases must have completed verified replays')
        reviews.append((folder.resolve(), review))
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    engine = output / 'engine'
    engine.mkdir()
    generator = args.generator.resolve()
    shutil.copy2(generator, engine / 'generate')
    bundle = generator.parent / 'PokePartyCore_BattleCore.bundle'
    if bundle.is_dir():
        shutil.copytree(bundle, engine / bundle.name)
    shutil.copy2(ROOT / 'rl/main.swift', engine / 'main.swift')
    manifest = {'schemaVersion': 1, 'status': 'running', 'cases': [], 'deployment': 'unchanged',
                'generatorSHA256': digest(engine / 'generate'), 'sources': [],
                'limitations': ['Single-action repairs under candidate continuation are local opportunities, not global causes.',
                                'Simulator labels cover Great League throw/hold only; live timing and hidden state differ.',
                                'Source evaluation rosters must be excluded from all future benchmarks after training.']}
    samples, excluded = [], []
    feature_names = None
    try:
        for review_folder, review in reviews:
            run = Path(review['sourceRun'])
            artifacts = review_inputs(run)
            source = artifacts['manifest']
            if digest(artifacts['manifestPath']) != review['sourceManifestSHA256']:
                raise ValueError('source training manifest changed')
            config = source['configuration']
            archive = output / f'inputs-{len(manifest["sources"]):03d}'
            archive.mkdir()
            for name, entry in source['inputs'].items():
                if digest(run / 'inputs' / name) != entry['sha256']:
                    raise ValueError(f'input changed: {name}')
                shutil.copy2(run / 'inputs' / name, archive / name)
            shutil.copy2(artifacts['candidate'], archive / 'candidate.json')
            names = json.loads((archive / 'candidate.json').read_text())['featureNames']
            if feature_names is not None and names != feature_names:
                raise ValueError('source feature schemas differ')
            feature_names = names
            manifest['sources'].append({'review': str(review_folder), 'sha256': digest(review_folder / 'review.json'),
                                        'inputs': {p.name: digest(p) for p in archive.iterdir()}})
            # Reserve every evaluated roster, not just the selected failing matchups.
            for name, expected in review['reportsSHA256'].items():
                if digest(run / name) != expected:
                    raise ValueError('source evaluation changed')
                excluded.extend(json.loads((run / name).read_text())['teams'])
            chain = [archive / f'throw_base_{i}.json' for i in range(len(config['base_chain']))]
            for case in review['cases']:
                directory = output / f'case-{len(manifest["cases"]) + 1:03d}'
                directory.mkdir()
                teams = directory / 'teams.json'
                teams.write_text(json.dumps(case['teams']) + '\n')
                # Group by both complete rosters so related cases stay together in the trainer split.
                group = 'curriculum:' + ' vs '.join(sorted(
                    '/'.join(sorted(m['speciesId'].removesuffix('_shadow') for m in team)) for team in case['teams']))
                # Remediation positions train only. Validation keeps fresh broad-play groups;
                # their original base choices match the conservative policy being trained.
                while zlib.crc32(group.encode()) % 10 == 0:
                    group += ':train'
                command = [str(engine / 'generate'), str(archive), str(config['pool_size']), str(archive),
                           '--label-decisions', '--teams', str(teams), '--out', str(directory / 'labels.json'),
                           '--throw-chain', ','.join(map(str, chain)), '--throw-chain2',
                           ','.join(map(str, [*chain, archive / 'candidate.json'])),
                           '--margin', str(config['margin']), '--seat', str(case['seat']),
                           '--bias', str(case['energyBias']), '--opponent', case['opponent'], '--group', group]
                if 'own_bench_known' in names:
                    command.append('--team-context')
                entry = {'sourceCase': case['directory'], 'command': command, 'status': 'running'}
                manifest['cases'].append(entry)
                with (directory / 'labels.log').open('w') as log:
                    subprocess.run(command, cwd=ROOT, env=dict(os.environ, RL_WORKERS='1'),
                                   stdout=log, stderr=subprocess.STDOUT, check=True)
                report = json.loads((directory / 'labels.json').read_text())
                validate_schema(report, names)
                entry.update(summarize(case, report), status='complete', labelsSHA256=digest(directory / 'labels.json'))
                samples.extend(row['sample'] for row in report['labels'])
                print(f'{directory.name}: {entry["positions"]} positions, {entry["outcomeRepairs"]} outcome repairs', flush=True)
        if not samples:
            raise ValueError('no training positions found')
        (output / 'throw_meta.json').write_text(json.dumps({'featureNames': feature_names}) + '\n')
        (output / 'throw_dataset.jsonl').write_text(''.join(json.dumps(s) + '\n' for s in samples))
        # train_battler.py --exclude-teams accepts the same member-array format as evaluation reports.
        unique = {json.dumps(team, sort_keys=True): team for team in excluded}
        (output / 'exclude-teams.json').write_text(json.dumps(list(unique.values())) + '\n')
        manifest.update(status='complete', positions=len(samples),
                        datasetSHA256=digest(output / 'throw_dataset.jsonl'),
                        featureSchemaSHA256=digest(output / 'throw_meta.json'),
                        excludedTeams=len(unique), exclusionsSHA256=digest(output / 'exclude-teams.json'))
    except Exception as error:
        manifest.update(status='failed', error=str(error))
        raise
    finally:
        (output / 'labels.json').write_text(json.dumps(manifest, indent=2) + '\n')


if __name__ == '__main__':
    main()
