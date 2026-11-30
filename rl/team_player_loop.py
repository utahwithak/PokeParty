#!/usr/bin/env python3
"""Alternate persistent roster search and broad player training, without deploying weights."""

import argparse
import copy
import json
import os
import random
import shutil
import subprocess
import sys
from pathlib import Path

from battle_training_loop import assess, confirm, timestamp
from policy_population import CONTEXT_FILES, load_population
from search_population_teams import team_key
from train_battler import ROOT, digest, integers, roster_key


def mixed_training_teams(selected, catalog_teams, broad_count, excluded, seed):
    """Preserve searched teams exactly and add fresh diverse rosters from known-valid members."""
    catalog = list({team_key([m]): m for t in catalog_teams for m in t}.values())
    if len({m['speciesId'].removesuffix('_shadow') for m in catalog}) < 3:
        raise ValueError('broad catalog needs at least three distinct species')
    seen = set(excluded) | {roster_key(t) for t in selected}
    broad = []
    rng = random.Random(seed)
    for _ in range(max(1, broad_count * 200)):
        if len(broad) == broad_count:
            break
        team = rng.sample(catalog, 3)
        key = roster_key(team)
        if len(set(key)) == 3 and key not in seen:
            seen.add(key)
            broad.append(copy.deepcopy(team))
    if len(broad) != broad_count:
        raise ValueError('could not create enough fresh broad rosters; increase catalog size')
    return copy.deepcopy(selected) + broad


def retain_training_rosters(bank, teams):
    """A failed player never erases a roster or its earlier player-conditioned evaluations."""
    result = copy.deepcopy(bank)
    keys = {team_key(e['team']) for e in result['teams']}
    for team in teams:
        key = team_key(team)
        if key not in keys:
            result['teams'].append({'team': copy.deepcopy(team), 'evaluations': {}, 'origin': 'broad-training'})
            keys.add(key)
    return result


def copy_population(source, target):
    population = load_population(source)
    target.mkdir(parents=True, exist_ok=False)
    root = source.resolve().parent
    entries = [e for m in population['members'] for e in m['chain']]
    for entry in [*entries, population['exclusions']]:
        destination = target / entry['path']
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / entry['path'], destination)
    manifest = target / 'population.json'
    shutil.copy2(source, manifest)
    load_population(manifest)
    return manifest


def archive_player(population_path, name, chain):
    """Append an accepted player, preserving all previous players and fixed opponents."""
    population = load_population(population_path)
    if len(population['members']) >= 16 or name in {m['name'] for m in population['members']}:
        raise ValueError('population full or player name already exists')
    signature = tuple(digest(p) for p in chain)
    if signature in {tuple(e['sha256'] for e in m['chain']) for m in population['members']}:
        raise ValueError('accepted player duplicates an existing policy')
    for path in chain:
        if json.loads(path.read_text())['featureNames'] != population['featureNames']:
            raise ValueError('accepted player feature schema differs')
    entries = []
    for index, source in enumerate(chain):
        target = population_path.parent / 'weights' / f'{name}-{index:02d}.json'
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, target)
        entries.append({'path': str(target.relative_to(population_path.parent)), 'sha256': digest(target), 'source': str(source)})
    population['members'].append({'name': name, 'chain': entries})
    population_path.write_text(json.dumps(population, indent=2) + '\n')
    load_population(population_path)


def verify_training_artifacts(run):
    manifest = json.loads((run / 'manifest.json').read_text())
    if manifest['status'] != 'complete':
        raise ValueError('training incomplete')
    checks = {run / 'engine/generate': manifest['generatorSHA256'],
              run / 'throw_candidate.json': manifest['candidateSHA256']}
    checks.update({run / 'inputs' / name: value['sha256'] for name, value in manifest['inputs'].items()})
    if any(digest(path) != expected for path, expected in checks.items()):
        raise ValueError('captured training artifact changed')
    return manifest


def update_population_exclusions(path, teams):
    population = load_population(path)
    unique = {roster_key(t): t for t in teams}
    exclusions = path.parent / population['exclusions']['path']
    exclusions.write_text(json.dumps(list(unique.values())) + '\n')
    population['exclusions'].update(sha256=digest(exclusions), rosters=len(unique))
    path.write_text(json.dumps(population, indent=2) + '\n')
    load_population(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True, help='new directory for the bounded cycle')
    parser.add_argument('--population', type=Path, required=True)
    parser.add_argument('--pilot', required=True)
    parser.add_argument('--seed-bank', type=Path, required=True, help='persistent roster bank; never restarted between iterations')
    parser.add_argument('--exclude-teams', type=Path, nargs='+', required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--iterations', type=int, default=2)
    parser.add_argument('--broad-teams', type=int, default=200)
    parser.add_argument('--eval-teams', type=int, default=40)
    parser.add_argument('--confirm-teams', type=int, default=60)
    parser.add_argument('--seed', type=int, default=810001)
    parser.add_argument('--keep', type=int, default=8)
    parser.add_argument('--children', type=int, default=12)
    parser.add_argument('--search-generations', type=int, default=2)
    parser.add_argument('--catalog-teams', type=int, default=64)
    parser.add_argument('--biases', type=integers, default=[0, 10, 20])
    parser.add_argument('--workers', type=int, default=4)
    parser.add_argument('--feedback-cases', type=int, default=0,
                        help='verified regression cases per iteration; zero disables automatic repair feedback')
    args = parser.parse_args()
    population = load_population(args.population)
    bank = json.loads(args.seed_bank.read_text())
    if (not 1 <= args.iterations <= 6 or min(args.broad_teams, args.eval_teams, args.confirm_teams) < 4
            or args.workers < 1 or args.seed < 0 or not 4 <= args.keep <= 32
            or not 1 <= args.search_generations <= 20 or args.children < 1
            or args.catalog_teams < len(bank['anchors']) + args.keep or not 0 <= args.feedback_cases <= 100):
        parser.error('invalid bounded cycle parameters')
    if args.pilot not in {m['name'] for m in population['members']}:
        parser.error('pilot must be an archived population member')
    if bank['status'] != 'complete' or bank['contextSHA256'] != population['contextSHA256']:
        parser.error('seed bank must be complete with matching simulator context')
    if len(population['members']) + args.iterations > 16:
        parser.error('population has insufficient room for the requested iterations')
    source_context = Path(population['sourceRun']) / 'inputs'
    frozen = [args.generator.resolve(), args.population.resolve(), args.seed_bank.resolve(), *args.exclude_teams]
    frozen.extend(source_context / name for name in CONTEXT_FILES)
    frozen.extend(args.population.resolve().parent / e['path'] for m in population['members'] for e in m['chain'])
    frozen.append(args.population.resolve().parent / population['exclusions']['path'])
    scripts = ['team_player_loop.py', 'search_population_teams.py', 'policy_population.py', 'train_battler.py',
               'train_throw.py', 'throw_training_metrics.py', 'battle_training_loop.py']
    if args.feedback_cases:
        scripts.extend(['review_battler.py', 'label_battler.py', 'training_artifacts.py'])
    frozen.extend(ROOT / 'rl' / name for name in scripts)
    frozen.extend(ROOT / 'Core/Sources/BattleCore/Resources' / name for name in ('shield_policy.json', 'switch_policy.json'))
    hashes = {str(p.resolve()): digest(p) for p in frozen}
    for name in CONTEXT_FILES:
        if digest(source_context / name) != population['contextSHA256'][name]:
            parser.error('population source context changed: ' + name)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    population_path = copy_population(args.population, output / 'initial-population')
    bank_path = output / 'initial-bank.json'
    shutil.copy2(args.seed_bank, bank_path)
    context = output / 'context'
    context.mkdir()
    for name in CONTEXT_FILES:
        shutil.copy2(source_context / name, context / name)
    engine = output / 'engine'
    engine.mkdir()
    generator = engine / 'generate'
    shutil.copy2(args.generator, generator)
    bundle = args.generator.parent / 'PokePartyCore_BattleCore.bundle'
    if bundle.is_dir():
        shutil.copytree(bundle, engine / bundle.name)
    source_dir = output / 'source'
    source_dir.mkdir()
    for name in scripts:
        shutil.copy2(ROOT / 'rl' / name, source_dir / name)
    seen = json.loads((population_path.parent / population['exclusions']['path']).read_text())
    for path in args.exclude_teams:
        seen.extend(json.loads(path.read_text()))
    seen.extend(e['team'] for e in bank['teams'])
    exclusions = output / 'all_seen_teams.json'
    pilot = args.pilot
    curriculum = None
    reviews = []
    fixed_opponents = [m['name'] for m in population['members']]
    environment = dict(os.environ, RL_WORKERS=str(args.workers), OPENBLAS_NUM_THREADS=str(args.workers),
                       VECLIB_MAXIMUM_THREADS=str(args.workers), OMP_NUM_THREADS=str(args.workers))
    status = {'schemaVersion': 1, 'status': 'running', 'started': timestamp(), 'deployment': 'unchanged',
              'frozenInputs': hashes, 'fixedSearchOpponents': fixed_opponents, 'pilot': pilot, 'iterations': [],
              'configuration': {k: [str(x) if isinstance(x, Path) else x for x in v] if isinstance(v, list)
                                else str(v) if isinstance(v, Path) else v for k, v in vars(args).items()},
              'limitations': ['Search scores remain training diagnostics; only separate screening and confirmation can select a player.',
                              'The player learns throw/hold decisions; shield/switch policies remain fixed.',
                              'Broad teams sample known-valid members from the search bootstrap catalog.',
                              'The gates are descriptive experiment rules, not a confidence claim or live deployment decision.']}

    def save():
        unique = {roster_key(t): t for t in seen}
        exclusions.write_text(json.dumps(list(unique.values())) + '\n')
        pending = output / 'cycle.json.tmp'
        pending.write_text(json.dumps(status, indent=2) + '\n')
        pending.replace(output / 'cycle.json')

    def check_frozen():
        for path, expected in hashes.items():
            if digest(Path(path)) != expected:
                raise ValueError('cycle input changed: ' + path)
        if digest(generator) != hashes[str(args.generator.resolve())]:
            raise ValueError('captured generator changed')

    def execute(command, log):
        check_frozen()
        command = list(map(str, command))
        with (output / 'commands.jsonl').open('a') as history:
            history.write(json.dumps({'argv': command, 'cwd': str(ROOT)}) + '\n')
        with log.open('w') as stream:
            subprocess.run(command, cwd=ROOT, env=environment, stdout=stream, stderr=subprocess.STDOUT, check=True)

    try:
        save()
        for index in range(args.iterations):
            check_frozen()
            folder = output / f'iteration-{index + 1:03d}'
            folder.mkdir()
            population_path = copy_population(population_path, folder / 'population')
            current_population = load_population(population_path)
            chain = [population_path.parent / e['path'] for m in current_population['members'] if m['name'] == pilot for e in m['chain']]
            entry = {'iteration': index + 1, 'status': 'searching', 'pilotBefore': pilot, 'accepted': False,
                     'bankBeforeSHA256': digest(bank_path), 'populationBeforeSHA256': digest(population_path)}
            status['iterations'].append(entry)
            save()
            seed = args.seed + index * 100
            search = folder / 'search'
            print(f'Iteration {index + 1}: search with {pilot}, carrying the roster bank forward', flush=True)
            execute([sys.executable, ROOT / 'rl/search_population_teams.py', '--population', population_path,
                     '--pilot', pilot, '--opponents', *fixed_opponents, '--output', search, '--generator', generator,
                     '--context', context, '--seed-bank', bank_path, '--exclude-teams', exclusions,
                     '--seed', seed, '--keep', args.keep, '--anchors', len(bank['anchors']), '--children', args.children,
                     '--generations', args.search_generations, '--catalog-teams', args.catalog_teams,
                     '--biases', ','.join(map(str, args.biases)), '--workers', args.workers], folder / 'search.log')
            search_meta = json.loads((search / 'search.json').read_text())
            if search_meta['status'] != 'complete' or digest(search / 'roster_bank.json') != search_meta['rosterBankSHA256']:
                raise ValueError('team search incomplete or roster bank changed')
            if digest(search / 'training_teams.json') != search_meta['trainingTeamsSHA256']:
                raise ValueError('searched training teams changed')
            searched = json.loads((search / 'training_teams.json').read_text())
            catalog = json.loads((search / 'bootstrap.json').read_text())['teams']
            seen.extend(json.loads((search / 'exclude-teams.json').read_text()))
            combined = mixed_training_teams(searched, catalog, args.broad_teams, {roster_key(t) for t in seen}, seed + 1)
            teams_path = folder / 'training_teams.json'
            teams_path.write_text(json.dumps(combined) + '\n')
            bank = retain_training_rosters(json.loads((search / 'roster_bank.json').read_text()), combined)
            bank_path = folder / 'roster_bank.json'
            bank_path.write_text(json.dumps(bank, indent=2) + '\n')
            seen.extend(combined)
            save()
            entry.update(status='training', searchedTeams=len(searched), broadTeams=args.broad_teams,
                         bankAfterSHA256=digest(bank_path), archivedVariants=len(bank['teams']))
            save()
            training = folder / 'training'
            eval_seeds = [args.seed + 10000 + index * 10, args.seed + 10001 + index * 10]
            train_command = [sys.executable, ROOT / 'rl/train_battler.py', '--run-dir', training, '--generator', generator,
                     '--data-dir', context, '--teams', teams_path, '--train-teams', len(combined),
                     '--sample', 25, '--eval-teams', args.eval_teams, '--train-seed', seed + 1,
                     '--eval-seeds', ','.join(map(str, eval_seeds)), '--biases', ','.join(map(str, args.biases)),
                     '--opponent-population', population_path, '--exclude-teams', exclusions,
                     '--margin', current_population['margin']]
            if curriculum:
                train_command.extend(['--curriculum', curriculum])
                entry['curriculumUsed'] = str(curriculum)
            train_command.extend(['--base-chain', *chain])
            execute(train_command, folder / 'training.log')
            training_meta = verify_training_artifacts(training)
            candidate = training / 'throw_candidate.json'
            if training_meta['status'] != 'complete' or digest(candidate) != training_meta['candidateSHA256']:
                raise ValueError('training incomplete or candidate changed')
            for report in training.glob('eval-*.json'):
                seen.extend(json.loads(report.read_text())['teams'])
            save()
            screening = json.loads((training / 'summary.json').read_text())
            entry['screenMeanFieldDelta'] = screening['meanFieldDelta']
            reasons = assess(screening)
            if not reasons:
                entry['status'] = 'confirming'
                save()
                check_frozen()
                verify_training_artifacts(training)
                captured_chain = [training / 'inputs' / f'throw_base_{i}.json' for i in range(len(chain))]
                confirmation = confirm(training / 'engine/generate', training / 'inputs', captured_chain, candidate,
                                       exclusions, folder / 'confirmation',
                                       [args.seed + 20000 + index * 10, args.seed + 20001 + index * 10], args.biases,
                                       args.confirm_teams, 150,
                                       current_population['margin'], environment)
                for report in (folder / 'confirmation').glob('eval-*.json'):
                    seen.extend(json.loads(report.read_text())['teams'])
                entry['confirmMeanFieldDelta'] = confirmation['meanFieldDelta']
                reasons = assess(confirmation)
                check_frozen()
                verify_training_artifacts(training)
                if not reasons:
                    existing = {m['name'] for m in load_population(population_path)['members']}
                    number = 1
                    while f'cycle-player-{number:03d}' in existing:
                        number += 1
                    pilot = f'cycle-player-{number:03d}'
                    archive_player(population_path, pilot, [*captured_chain, candidate])
                    entry['accepted'] = True
            if args.feedback_cases:
                entry['status'] = 'reviewing'
                save()
                review = folder / 'review'
                execute([sys.executable, ROOT / 'rl/review_battler.py', training, '--output', review,
                         '--cases', args.feedback_cases, '--replay'], folder / 'review.log')
                review_meta = json.loads((review / 'review.json').read_text())
                if review_meta['status'] != 'complete' or any(not c['replayVerified'] for c in review_meta['cases']):
                    raise ValueError('feedback review incomplete or replay unverified')
                if review_meta['cases']:
                    reviews.append(review)
                    entry['status'] = 'labelling'
                    save()
                    curriculum = folder / 'curriculum'
                    execute([sys.executable, ROOT / 'rl/label_battler.py', *reviews, '--generator', generator,
                             '--output', curriculum], folder / 'labels.log')
                    labels = json.loads((curriculum / 'labels.json').read_text())
                    if labels['status'] != 'complete' or digest(curriculum / 'throw_dataset.jsonl') != labels['datasetSHA256']:
                        raise ValueError('feedback labels incomplete or changed')
                    seen.extend(json.loads((curriculum / 'exclude-teams.json').read_text()))
                    entry.update(feedbackPositions=labels['positions'], curriculumProduced=str(curriculum))
                    status['curriculum'] = str(curriculum)
                entry['feedbackCases'] = len(review_meta['cases'])
            entry.update(status='accepted' if entry['accepted'] else 'rejected', reasons=reasons,
                         pilotAfter=pilot, finished=timestamp())
            update_population_exclusions(population_path, seen)
            status.update(pilot=pilot, bank=str(bank_path), population=str(population_path))
            save()
            print(f'Iteration {index + 1}: {entry["status"]}; bank retained; pilot: {pilot}', flush=True)
        status.update(status='complete', finished=timestamp())
    except BaseException as error:
        status.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error), finished=timestamp())
        if status['iterations'] and status['iterations'][-1]['status'] not in ('accepted', 'rejected'):
            status['iterations'][-1]['status'] = status['status']
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
