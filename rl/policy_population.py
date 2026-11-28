#!/usr/bin/env python3
"""Freeze archived throw-policy chains as reproducible training opponents."""

import argparse
import json
import re
import shutil
from pathlib import Path

from train_battler import digest, roster_key

CONTEXT_FILES = ('gamemaster.json', 'rankings-1500.json', 'shield_policy.json', 'switch_policy.json')


def load_population(path):
    path = path.resolve()
    root = path.parent
    population = json.loads(path.read_text())
    if population['schemaVersion'] != 1 or population['status'] != 'complete':
        raise ValueError('population must be complete and schema version 1')
    if set(population['contextSHA256']) != set(CONTEXT_FILES) or population['margin'] < 0:
        raise ValueError('population needs complete simulator context and a nonnegative margin')
    members = population['members']
    if not 2 <= len(members) <= 16 or len({m['name'] for m in members}) != len(members):
        raise ValueError('population needs 2...16 uniquely named members')
    signatures = set()
    for member in members:
        if not member['chain']:
            raise ValueError('empty population chain')
        signature = tuple(entry['sha256'] for entry in member['chain'])
        if signature in signatures:
            raise ValueError('duplicate policy chains overweight an opponent')
        signatures.add(signature)
        for entry in member['chain']:
            target = (root / entry['path']).resolve()
            if not target.is_relative_to(root) or digest(target) != entry['sha256']:
                raise ValueError('population weight missing, changed, or outside archive')
            if json.loads(target.read_text())['featureNames'] != population['featureNames']:
                raise ValueError('population feature schemas differ')
    exclusions = (root / population['exclusions']['path']).resolve()
    if not exclusions.is_relative_to(root) or digest(exclusions) != population['exclusions']['sha256']:
        raise ValueError('population exclusions changed or are outside archive')
    return population


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-run', type=Path, required=True, help='completed run defining simulator context')
    parser.add_argument('--member', action='append', required=True, metavar='NAME=WEIGHT,WEIGHT',
                        help='ordered policy chain; repeat for each distinct opponent (not a deployment approval)')
    parser.add_argument('--exclude-teams', type=Path, nargs='+', required=True,
                        help='all previously trained/evaluated rosters; carried forward to future evaluation')
    parser.add_argument('--output', type=Path, required=True, help='new archive directory')
    args = parser.parse_args()
    source = args.source_run.resolve()
    run = json.loads((source / 'manifest.json').read_text())
    if run['status'] != 'complete' or digest(source / 'throw_candidate.json') != run['candidateSHA256']:
        parser.error('source run must be complete')
    context = {}
    for name in CONTEXT_FILES:
        actual = digest(source / 'inputs' / name)
        if actual != run['inputs'][name]['sha256']:
            parser.error('source context changed: ' + name)
        context[name] = actual
    members, names = [], set()
    for spec in args.member:
        name, separator, paths = spec.partition('=')
        if not separator or not re.fullmatch(r'[A-Za-z0-9_-]{1,64}', name) or name in names:
            parser.error('members need unique names and NAME=comma-separated-weight-paths')
        chain = [Path(p).resolve() for p in paths.split(',')]
        if any(not p.is_file() for p in chain):
            parser.error('missing policy weight')
        names.add(name)
        members.append((name, chain))
    if not 2 <= len(members) <= 16:
        parser.error('specify 2...16 opponents')
    teams = []
    for path in args.exclude_teams:
        teams.extend(json.loads(path.read_text()))
    # Shadow variants, ordering, and moves do not create a new held-out roster.
    teams = list({roster_key(t): t for t in teams}.values())
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    (output / 'weights').mkdir()
    manifest = {'schemaVersion': 1, 'status': 'building', 'sourceRun': str(source),
                'sourceManifestSHA256': digest(source / 'manifest.json'), 'contextSHA256': context,
                'margin': run['configuration']['margin'], 'members': [],
                'featureNames': json.loads((source / 'throw_candidate.json').read_text())['featureNames'],
                'deployment': 'unchanged',
                'limitations': ['Members are training opponents, not approved deployment candidates.',
                                'Distinct checkpoints do not establish distinct behavioral styles.',
                                'Throw/hold policies vary; shield and switch policies remain fixed.']}
    try:
        for index, (name, chain) in enumerate(members):
            entries = []
            for stage, path in enumerate(chain):
                target = output / 'weights' / f'{index:02d}-{stage:02d}.json'
                shutil.copy2(path, target)
                entries.append({'path': str(target.relative_to(output)), 'sha256': digest(target), 'source': str(path)})
            manifest['members'].append({'name': name, 'chain': entries})
        exclusion_path = output / 'exclude-teams.json'
        exclusion_path.write_text(json.dumps(teams) + '\n')
        manifest['exclusions'] = {'path': exclusion_path.name, 'sha256': digest(exclusion_path), 'rosters': len(teams)}
        manifest['status'] = 'complete'
        path = output / 'population.json'
        path.write_text(json.dumps(manifest, indent=2) + '\n')
        load_population(path)
    except BaseException as error:
        manifest.update(status='failed', error=str(error))
        raise
    finally:
        (output / 'population.json').write_text(json.dumps(manifest, indent=2) + '\n')
    print(f'Frozen {len(members)} opponents and {len(teams)} roster exclusions: {output / "population.json"}')


if __name__ == '__main__':
    main()
