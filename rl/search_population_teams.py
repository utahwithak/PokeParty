#!/usr/bin/env python3
"""Bounded team hill climbing against frozen players, exporting a training curriculum."""

import argparse
import copy
import itertools
import hashlib
import json
import os
import random
import shutil
import subprocess
import sys
from pathlib import Path

from policy_population import CONTEXT_FILES, load_population
from train_battler import ROOT, digest, integers, roster_key


def team_key(team):
    return json.dumps(team, sort_keys=True, separators=(',', ':'))


def mutate_team(team, catalog, species, moves, rng):
    """One legal species, move or order change; always preserve distinct species."""
    result = copy.deepcopy(team)
    slot = rng.randrange(3)
    operation = rng.choice(('species', 'fast', 'charged', 'order'))
    if operation == 'species':
        occupied = {m['speciesId'].removesuffix('_shadow') for i, m in enumerate(result) if i != slot}
        options = [m for m in catalog if m['speciesId'].removesuffix('_shadow') not in occupied]
        if options:
            result[slot] = copy.deepcopy(rng.choice(options))
    elif operation == 'order':
        other = rng.choice([i for i in range(3) if i != slot])
        result[slot], result[other] = result[other], result[slot]
    else:
        member = result[slot]
        pokemon = species[member['speciesId']]
        if operation == 'fast':
            options = [m for m in pokemon['fastMoves'] if m in moves and m != member['fastMoveId']]
            if options:
                member['fastMoveId'] = rng.choice(options)
        else:
            # Keep ranked special moves already present, and explore ordinary legal alternatives.
            options = [m for m in pokemon['chargedMoves'] if m in moves and m not in member['chargedMoveIds']]
            if options:
                member['chargedMoveIds'][rng.randrange(len(member['chargedMoveIds']))] = rng.choice(options)
    return result, operation


def candidate_scores(report, anchor_count):
    """Only score the candidate under chain against anchor teams under chain2, in both seats."""
    teams = report['teams']
    if report['players'] != ['chain', 'chain2'] or not 1 <= anchor_count < len(teams):
        raise ValueError('expected anchors followed by candidates and exactly two players')
    expected = len(teams) * (len(teams) - 1) // 2 * 4
    if len(report['games']) != expected:
        raise ValueError('incomplete team-search league')
    all_seen, scores = set(), {i: [] for i in range(anchor_count, len(teams))}
    for game in report['games']:
        a, b = game['teamA'], game['teamB']
        players = game['playerA'], game['playerB']
        key = (*players, a, b)
        if key in all_seen or not 0 <= a < len(teams) or not 0 <= b < len(teams) or a == b:
            raise ValueError('duplicate or invalid team-search matchup')
        if set(players) != {'chain', 'chain2'} or game['scoreA'] not in (0, 0.5, 1):
            raise ValueError('invalid player or battle score')
        all_seen.add(key)
        candidate, anchor = (a, b) if players[0] == 'chain' else (b, a)
        if candidate in scores and anchor < anchor_count:
            score = game['scoreA'] if players[0] == 'chain' else 1 - game['scoreA']
            rating = game['ratingA'] if players[0] == 'chain' else 1000 - game['ratingA']
            scores[candidate].append((anchor, players[0] == 'chain', score, rating))
    result = []
    for index, rows in scores.items():
        if {(r[0], r[1]) for r in rows} != set(itertools.product(range(anchor_count), (False, True))):
            raise ValueError('candidate does not have both seats against every anchor')
        result.append({'team': teams[index], 'score': sum(r[2] for r in rows) / len(rows),
                       'rating': sum(r[3] for r in rows) / len(rows)})
    return result


def select_teams(rows, keep):
    """Retain per-opponent specialists and broad performers, at most one order/moveset per roster."""
    def rank(row):
        return (-row['meanScore'], -row['worstOpponentScore'], -row['meanRating'], team_key(row['team']))
    ordered = sorted(rows, key=rank)
    chosen, rosters = [], set()

    def add(row):
        key = roster_key(row['team'])
        if key not in rosters and len(chosen) < keep:
            rosters.add(key)
            chosen.append(row)
    # Reserve the broad champion before adding specialists.
    if ordered:
        add(ordered[0])
        for opponent in sorted(ordered[0]['opponents']):
            specialist = min(ordered, key=lambda r: (-r['opponents'][opponent]['score'], *rank(r)))
            add(specialist)
    for row in ordered:
        add(row)
    return chosen


def revisit_teams(entries, active, count, cursor):
    """Rotate through archived variants regardless of their previous scores."""
    active_keys = {team_key(t) for t in active}
    selected = []
    for _ in range(len(entries)):
        if len(selected) >= count:
            break
        entry = entries[cursor % len(entries)]
        cursor += 1
        key = team_key(entry['team'])
        if key not in active_keys:
            selected.append(copy.deepcopy(entry['team']))
            active_keys.add(key)
    return selected, cursor


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def compare_players(bank, eval_context, current_scores):
    """Attribute differences to the player only when the roster and all search conditions match."""
    bank_entries = {team_key(e['team']): e for e in bank['teams']}
    comparisons = []
    shared_context = {k: v for k, v in eval_context.items() if k not in ('pilot', 'pilotChainSHA256')}
    for old_id, old_context in bank['contexts'].items():
        if (old_context['pilotChainSHA256'] == eval_context['pilotChainSHA256'] or
                {k: v for k, v in old_context.items() if k not in ('pilot', 'pilotChainSHA256')} != shared_context):
            continue
        for key, current in current_scores.items():
            old = bank_entries[key]['evaluations'].get(old_id)
            if old:
                comparisons.append({'team': current['team'], 'oldPilot': old_context['pilot'],
                                    'newPilot': eval_context['pilot'], 'oldScore': old['meanScore'],
                                    'newScore': current['meanScore'], 'delta': current['meanScore'] - old['meanScore']})
    return comparisons


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--population', type=Path, required=True)
    parser.add_argument('--opponents', nargs='+', help='fixed population members used to score teams; default all members')
    parser.add_argument('--pilot', required=True, help='population member controlling the teams being searched')
    parser.add_argument('--output', type=Path, required=True, help='new search directory')
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--context', type=Path, help='captured simulator inputs; defaults to population source run inputs')
    parser.add_argument('--exclude-teams', type=Path, nargs='*', default=[])
    parser.add_argument('--seed', type=int, default=710001)
    parser.add_argument('--pool-size', type=int, default=150)
    parser.add_argument('--catalog-teams', type=int, default=64)
    parser.add_argument('--anchors', type=int, default=8)
    parser.add_argument('--keep', type=int, default=8)
    parser.add_argument('--children', type=int, default=16)
    parser.add_argument('--generations', type=int, default=3)
    parser.add_argument('--biases', type=integers, default=[0, 20])
    parser.add_argument('--workers', type=int, default=4)
    parser.add_argument('--seed-bank', type=Path, help='carry forward all archived rosters, scores and fixed anchors')
    parser.add_argument('--revisit', type=int, default=4, help='archived variants retested each generation, independent of prior score')
    parser.add_argument('--train', action='store_true', help='run a small training round on the exported teams')
    parser.add_argument('--train-eval-teams', type=int, default=20)
    args = parser.parse_args()
    if (args.seed < 0 or args.revisit < 1 or min(args.anchors, args.workers, args.children, args.pool_size) < 1
            or not 4 <= args.keep <= 32 or not 1 <= args.generations <= 20
            or args.catalog_teams < args.anchors + args.keep or args.train_eval_teams < 4):
        parser.error('invalid search bounds: keep 4...32, generations 1...20, catalog >= anchors + keep')
    population = load_population(args.population)
    if args.pilot not in {m['name'] for m in population['members']}:
        parser.error('pilot must name a frozen population member')
    opponents = args.opponents or [m['name'] for m in population['members']]
    if not opponents or len(set(opponents)) != len(opponents) or not set(opponents) <= {m['name'] for m in population['members']}:
        parser.error('opponents must name distinct population members')
    context = args.context.resolve() if args.context else Path(population['sourceRun']) / 'inputs'
    for name, expected in population['contextSHA256'].items():
        if digest(context / name) != expected:
            parser.error('simulator context differs from frozen population: ' + name)
    previous_bank = None
    seed_bank_data = None
    if args.seed_bank:
        seed_bank_data = args.seed_bank.read_bytes()
        previous_bank = json.loads(seed_bank_data)
        if previous_bank['status'] != 'complete' or previous_bank['schemaVersion'] != 1:
            parser.error('seed bank must be complete')
        if previous_bank['contextSHA256'] != population['contextSHA256']:
            parser.error('seed bank simulator context differs')
        if len(previous_bank['anchors']) != args.anchors:
            parser.error('preserve the archived anchor count for paired comparisons')
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    archive = output / 'population'
    archive.mkdir()
    source_root = args.population.resolve().parent
    entries = [entry for member in population['members'] for entry in member['chain']]
    for entry in [*entries, population['exclusions']]:
        target = archive / entry['path']
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source_root / entry['path'], target)
    shutil.copy2(args.population, archive / args.population.name)
    population_path = archive / args.population.name
    population = load_population(population_path)
    inputs = output / 'inputs'
    inputs.mkdir()
    for name in CONTEXT_FILES:
        shutil.copy2(context / name, inputs / name)
        if digest(inputs / name) != population['contextSHA256'][name]:
            raise ValueError('simulator context changed during capture')
    engine = output / 'engine'
    engine.mkdir()
    shutil.copy2(args.generator, engine / 'generate')
    bundle = args.generator.parent / 'PokePartyCore_BattleCore.bundle'
    if bundle.is_dir():
        shutil.copytree(bundle, engine / bundle.name)
    shutil.copy2(Path(__file__), output / 'search-source.py')
    generator = engine / 'generate'
    excluded_teams = json.loads((population_path.parent / population['exclusions']['path']).read_text())
    extra_sources = {}
    for path in args.exclude_teams:
        excluded_teams.extend(json.loads(path.read_text()))
        extra_sources[str(path.resolve())] = digest(path)
    excluded_rosters = {roster_key(team) for team in excluded_teams}
    prior_path = output / 'prior-teams.json'
    prior_path.write_text(json.dumps(excluded_teams) + '\n')
    policies = {m['name']: [population_path.parent / e['path'] for e in m['chain']] for m in population['members']}
    manifest = {'schemaVersion': 1, 'status': 'running', 'deployment': 'unchanged', 'generations': [],
                'configuration': {k: str(v) if isinstance(v, Path) else [str(x) if isinstance(x, Path) else x for x in v]
                                  if isinstance(v, list) else v for k, v in vars(args).items()},
                'populationSHA256': digest(population_path), 'generatorSHA256': digest(generator),
                'contextSHA256': population['contextSHA256'], 'extraExclusionsSHA256': extra_sources,
                'pythonVersion': sys.version, 'priorTeamsSHA256': digest(prior_path),
                'limitations': ['Search scores reuse fixed training anchors and are not independent evaluation.',
                                'The mutation catalog contains species observed in the seeded bootstrap teams.',
                                'Species, moves and lead order vary; player, shield and switch policies stay fixed.',
                                'Per-opponent specialists are specific to these policies and sampled anchor teams.']}
    environment = dict(os.environ, RL_WORKERS=str(args.workers))
    visited = list(excluded_teams)
    bank = copy.deepcopy(previous_bank) if previous_bank else {
        'schemaVersion': 1, 'status': 'building', 'contextSHA256': population['contextSHA256'],
        'teams': [], 'contexts': {}, 'selectedKeys': [], 'revisitCursor': 0}
    bank_entries = {team_key(e['team']): e for e in bank['teams']}
    visited.extend(e['team'] for e in bank['teams'])
    bank_source_hash = hashlib.sha256(seed_bank_data).hexdigest() if seed_bank_data else None
    if seed_bank_data:
        (output / 'seed-bank.json').write_bytes(seed_bank_data)
    manifest['seedBankSHA256'] = bank_source_hash

    def archive_team(team):
        key = team_key(team)
        if key not in bank_entries:
            entry = {'team': copy.deepcopy(team), 'evaluations': {}}
            bank_entries[key] = entry
            bank['teams'].append(entry)
        return bank_entries[key]

    def save():
        pending = output / 'search.json.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(output / 'search.json')

    def league(name, opponent, teams=None):
        report_path = output / f'{name}.json'
        command = [generator, inputs, args.pool_size, inputs, '--blind-league', args.catalog_teams,
                   '--seed', args.seed, '--bias', bias, '--margin', population['margin'],
                   '--throw-chain', ','.join(map(str, policies[args.pilot])), '--throw-chain2',
                   ','.join(map(str, policies[opponent])), '--players', 'chain,chain2',
                   '--offmeta', 0 if teams else 30, '--league-report', report_path]
        if teams:
            command.extend(['--teams', teams])
        else:
            command.extend(['--exclude-teams', prior_path])
        if digest(generator) != manifest['generatorSHA256']:
            raise ValueError('captured generator changed')
        argv = list(map(str, command))
        with (output / 'commands.jsonl').open('a') as history:
            history.write(json.dumps({'argv': argv, 'cwd': str(ROOT)}) + '\n')
        with (output / f'{name}.log').open('w') as log:
            subprocess.run(argv, cwd=ROOT, env=environment, stdout=log, stderr=subprocess.STDOUT, check=True)
        report = json.loads(report_path.read_text())
        if report['seed'] != args.seed or report['energyBias'] != bias:
            raise ValueError('engine returned a different search condition')
        visited.extend(report['teams'])
        return report

    try:
        save()
        bias = args.biases[0]
        bootstrap = league('bootstrap', args.pilot)
        anchors = bootstrap['teams'][:args.anchors]
        candidates = bootstrap['teams'][args.anchors:args.anchors + args.keep]
        if previous_bank:
            anchors = previous_bank['anchors']
            candidates = [bank_entries[key]['team'] for key in previous_bank['selectedKeys'][:args.keep]]
            if len(candidates) < 4:
                raise ValueError('seed bank needs at least four selected rosters')
        bank['anchors'] = anchors
        for team in bootstrap['teams']:
            archive_team(team)
        eval_context = {'pilot': args.pilot,
                        'pilotChainSHA256': [e['sha256'] for m in population['members'] if m['name'] == args.pilot for e in m['chain']],
                        'opponentChainsSHA256': {m['name']: [e['sha256'] for e in m['chain']] for m in population['members'] if m['name'] in opponents},
                        'anchorsSHA256': fingerprint(anchors), 'biases': args.biases,
                        'generatorSHA256': manifest['generatorSHA256'], 'contextSHA256': population['contextSHA256'],
                        'margin': population['margin']}
        evaluation_id = fingerprint(eval_context)
        bank['contexts'][evaluation_id] = eval_context
        current_scores = {}
        catalog = list({team_key([member]): member for team in bootstrap['teams'] for member in team}.values())
        gamemaster = json.loads((inputs / 'gamemaster.json').read_text())
        species = {p['speciesId']: p for p in gamemaster['pokemon']}
        moves = {m['moveId'] for m in gamemaster['moves']}
        rng = random.Random(args.seed)
        anchor_keys = {roster_key(t) for t in anchors}
        manifest['catalogSpecies'] = len({m['speciesId'] for m in catalog})
        manifest['bootstrapSHA256'] = digest(output / 'bootstrap.json')
        for generation in range(args.generations):
            revisits, bank['revisitCursor'] = revisit_teams(
                bank['teams'], [*candidates, *anchors], args.revisit, bank['revisitCursor'])
            candidates = [*candidates, *revisits]
            if generation:
                proposals = {team_key(t): t for t in candidates}
                mutations = []
                for _ in range(args.children * 50):
                    if len(proposals) >= len(candidates) + args.children:
                        break
                    parent = rng.choice(candidates)
                    child, operation = mutate_team(parent, catalog, species, moves, rng)
                    key = team_key(child)
                    if key not in proposals and roster_key(child) not in excluded_rosters | anchor_keys:
                        proposals[key] = child
                        mutations.append({'operation': operation, 'parent': team_key(parent), 'child': key})
                candidates = list(proposals.values())
                if not mutations:
                    raise ValueError('no novel legal mutations available')
            else:
                mutations = []
            for team in candidates:
                archive_team(team)
            batch = output / f'generation-{generation:03d}-teams.json'
            batch.write_text(json.dumps([*anchors, *candidates]) + '\n')
            rows = {team_key(t): {'team': t, 'opponents': {}} for t in candidates}
            hashes = {}
            for opponent in opponents:
                conditions = []
                for bias in args.biases:
                    name = f'generation-{generation:03d}-{opponent}-bias-{bias}'
                    report = league(name, opponent, batch)
                    if report['teams'] != [*anchors, *candidates]:
                        raise ValueError('engine changed supplied teams or their order')
                    conditions.append(candidate_scores(report, args.anchors))
                    hashes[name] = digest(output / f'{name}.json')
                for index, team in enumerate(candidates):
                    rows[team_key(team)]['opponents'][opponent] = {
                        'score': sum(c[index]['score'] for c in conditions) / len(conditions),
                        'rating': sum(c[index]['rating'] for c in conditions) / len(conditions)}
            for row in rows.values():
                values = list(row['opponents'].values())
                row.update(meanScore=sum(v['score'] for v in values) / len(values),
                           worstOpponentScore=min(v['score'] for v in values),
                           meanRating=sum(v['rating'] for v in values) / len(values))
            for key, row in rows.items():
                archive_team(row['team'])['evaluations'][evaluation_id] = row
                current_scores[key] = row
            selected = select_teams(list(rows.values()), args.keep)
            if len(selected) < 4:
                raise ValueError('fewer than four distinct surviving rosters')
            candidates = [row['team'] for row in selected]
            manifest['generations'].append({'generation': generation, 'evaluatedTeams': len(rows),
                                             'selected': selected, 'revisitedTeams': revisits, 'mutations': mutations, 'reportSHA256': hashes})
            save()
            print(f'Generation {generation}: {len(rows)} candidates, best search score {selected[0]["meanScore"]:.1%}', flush=True)
        curriculum = [*candidates, *anchors]
        training_path = output / 'training_teams.json'
        training_path.write_text(json.dumps(curriculum) + '\n')
        exclusions = output / 'exclude-teams.json'
        unique = {roster_key(t): t for t in visited}
        exclusions.write_text(json.dumps(list(unique.values())) + '\n')
        bank.update(status='complete', selectedKeys=[team_key(t) for t in candidates],
                    sourceSearch=str(output / 'search.json'))
        bank_path = output / 'roster_bank.json'
        bank_path.write_text(json.dumps(bank, indent=2) + '\n')
        # Compare only the same teams under the same anchors/opponents/settings, changing the pilot.
        comparisons = compare_players(bank, eval_context, current_scores)
        (output / 'player_comparison.json').write_text(json.dumps({
            'interpretation': 'Same roster and fixed search conditions, different player policies; training diagnostic only.',
            'teams': comparisons}, indent=2) + '\n')
        manifest.update(rosterBankSHA256=digest(bank_path), archivedVariants=len(bank['teams']),
                        pairedPlayerComparisons=len(comparisons))
        manifest.update(status='complete', trainingTeams=len(curriculum), trainingTeamsSHA256=digest(training_path),
                        exclusionsSHA256=digest(exclusions), excludedRosters=len(unique))
        save()
        if args.train:
            command = [sys.executable, ROOT / 'rl/train_battler.py', '--run-dir', output / 'training',
                       '--generator', generator, '--data-dir', inputs, '--teams', training_path,
                       '--train-teams', len(curriculum), '--eval-teams', args.train_eval_teams,
                       '--train-seed', args.seed + 1, '--eval-seeds', f'{args.seed + 10000},{args.seed + 10001}',
                       '--opponent-population', population_path, '--exclude-teams', exclusions,
                       '--margin', population['margin'], '--base-chain', *policies[args.pilot]]
            manifest['training'] = {'status': 'running', 'command': list(map(str, command))}
            save()
            with (output / 'training.log').open('w') as log:
                subprocess.run(list(map(str, command)), cwd=ROOT, env=environment, stdout=log, stderr=subprocess.STDOUT, check=True)
            manifest['training']['status'] = 'complete'
            print(f'Completed training round: {output / "training/summary.json"}', flush=True)
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        if manifest.get('training', {}).get('status') == 'running':
            manifest['training']['status'] = manifest['status']
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
