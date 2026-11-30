#!/usr/bin/env python3
"""Audit public-memory sampling on consumed probes before measuring policy quality."""

import argparse
import copy
import json
import math
import os
from pathlib import Path
import shutil
import subprocess

from train_battler import ROOT, digest


def key(name):
    return ''.join(c for c in name.lower() if c.isascii() and c.isalpha())


def trajectory(episode):
    """Compare executed behavior, excluding counterfactual targets and memory."""
    rows = []
    for label in episode['labels']:
        row = {k: copy.deepcopy(label[k]) for k in ['index', 'observation', 'x', 'legal', 'c', 'chosen']}
        row['observation'].pop('trackerMemory', None)
        row['observation'].pop('styleMemory', None)
        rows.append(row)
    return episode['score'], rows


def check_draws(observation, draws, game_master):
    """Independently reconstruct selected candidate bounds from public memory."""
    state = observation['trackerMemory']['state']
    species = {p['speciesId']: p for p in game_master['pokemon']}
    moves = {m['moveId']: m for m in game_master['moves']}
    bench_draws = 0
    for draw in draws:
        member = species[draw['species']]
        screen_name = member['speciesName'].split('(')[0].strip()
        index, opponent = next((i, p) for i, p in enumerate(state['pokemon']) if key(p['name']) == key(screen_name))
        candidate = next(c for c in opponent['candidates'] if key(c['move']['name']) == key(moves[draw['fast']]['name']))
        if draw['fast'] not in member['fastMoves']:
            raise ValueError('sampled fast move is not legal for public species')
        low, high = candidate['lowBase'], candidate['highBase']
        if index == state.get('active') and state.get('runningSince') is not None:
            end = state.get('hiddenAt', observation['clock'] / 1000)
            count = math.floor(max(0, end - state['runningSince']) / candidate['move']['duration'])
            gain = candidate['move']['energyGain']
            low, high = min(100, low + count * gain), min(100, high + (count + 1) * gain)
        if draw['lowEnergy'] != low or draw['highEnergy'] != high or not low <= draw['energy'] <= high:
            raise ValueError('sampled energy lost its public fast-move coupling')
        if not 0 < draw['probability'] <= 1:
            raise ValueError('invalid conditioned fast-move probability')
        bench_draws += index != state.get('active')
    if not draws:
        raise ValueError('query did not exercise tracked hypotheses')
    return dict(draws=len(draws), benchDraws=bench_draws)


def check_alignment(observation, game_master):
    state = observation['trackerMemory']['state']
    species = next(p for p in game_master['pokemon'] if p['speciesId'] == observation['opponent']['species'])
    active = state.get('active')
    name = species['speciesName'].split('(')[0].strip()
    if active is None or key(state['pokemon'][active]['name']) != key(name):
        raise ValueError('public observer active identity lags the switch observation')


def check_continuations(styles, worlds, mode):
    expected = {'balanced', 'pressure', 'patient', 'champion'}
    if len(styles) != worlds:
        raise ValueError('missing sampled continuation worlds')
    if mode == 'reference':
        if styles != ['champion'] * worlds:
            raise ValueError('default champion continuation changed')
    elif set(styles) - expected or max(styles.count(s) for s in expected) - min(styles.count(s) for s in expected) > 1:
        raise ValueError('mixture continuation is not balanced across public styles')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--prior', choices=['tracked', 'tracked-energy'], default='tracked')
    parser.add_argument('--continuation', choices=['reference', 'mixture'], default='reference')
    args = parser.parse_args()
    source = args.source.resolve()
    original = json.loads((source / 'probes.json').read_text())
    if original['status'] != 'complete' or any(digest(source / 'inputs' / n) != sha for n, sha in original['inputSHA256'].items()):
        raise ValueError('completed probes and intact frozen inputs required')
    commands = [json.loads(line)['argv'] for line in (source / 'commands.jsonl').read_text().splitlines()]
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    shutil.copy2(source / 'all_seen_teams.json', output / 'all_seen_teams.json')
    engine = output / 'engine'
    engine.mkdir()
    generator = engine / 'generate'
    shutil.copy2(args.generator, generator)
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', engine / 'PokePartyCore_BattleCore.bundle')
    sources = output / 'source'
    sources.mkdir()
    paths = ['rl/audit_tracked_search.py', 'rl/BeliefSwitchLab.swift', 'rl/PublicChampionPilot.swift',
             'rl/PublicTrackerAudit.swift', 'rl/main.swift', 'rl/build.sh',
             'PokeParty/Engine/OpponentTracker.swift', 'PokeParty/Engine/OpponentCatalog.swift',
             'PokeParty/Engine/FormPrintGallery.swift', 'PokeParty/Services/OpponentNameMatcher.swift',
             'PokeParty/Services/OpponentTypeReader.swift', 'Core/Sources/BattleCore/Battle.swift',
             'Core/Sources/BattleCore/ThreeVThreeBattle.swift', 'Core/Sources/BattleCore/PublicBattleObservation.swift']
    for path in paths:
        shutil.copy2(ROOT / path, sources / Path(path).name)
    game_master = json.loads((output / 'inputs/gamemaster.json').read_text())
    manifest = dict(status='running', prior=args.prior, continuation=args.continuation, generatorSHA256=digest(generator),
                    inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
                    sourceSHA256={p.name: digest(p) for p in sources.iterdir()},
                    sourceManifestSHA256=digest(source / 'probes.json'), cases=[],
                    interpretation='Consumed diagnostic cases; integration audit, not performance evidence.')

    def save():
        temporary = output / 'audit.json.tmp'
        temporary.write_text(json.dumps(manifest, indent=2) + '\n')
        temporary.replace(output / 'audit.json')

    def execute(argv, path):
        argv = list(map(str, argv))
        with (output / 'commands.jsonl').open('a') as stream:
            stream.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with path.with_suffix('.log').open('w') as stream:
            subprocess.run(argv, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True,
                env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))
        return json.loads(path.read_text())

    try:
        save()
        for index, probe in enumerate(original['probes'], 1):
            archived_dir = source / f'probe-{index:03d}'
            command = next(c for c in commands if str(archived_dir / 'baseline.json') in c)
            folder = output / f'case-{index:03d}'
            folder.mkdir()
            shutil.copy2(archived_dir / 'teams.json', folder / 'teams.json')
            argv = [generator, output / 'inputs', command[2], output / 'inputs', *command[4:]]
            argv[argv.index('--teams') + 1] = folder / 'teams.json'
            if '--collect' not in argv:
                argv += ['--collect']
            ranked_path = folder / 'ranked.json'
            argv[argv.index('--out') + 1] = ranked_path
            ranked = execute(argv, ranked_path)
            archived = json.loads((archived_dir / 'baseline.json').read_text())
            if ranked['score'] != archived['score'] or ranked['labels'] != archived['labels']:
                raise ValueError('default reference did not reproduce complete archived labels')
            tracked_path = folder / 'tracked-zero.json'
            argv[argv.index('--out') + 1] = tracked_path
            tracked = execute([*argv, '--belief-prior', args.prior, '--belief-search-player', '--belief-max-changes', 0,
                               '--belief-continuation', args.continuation], tracked_path)
            if trajectory(ranked) != trajectory(tracked) or tracked['searchOverrides'] != 0:
                raise ValueError('passive tracked memory changed executed reference behavior')
            if not tracked['trackedSamples'] or not tracked['restoredRollouts']:
                raise ValueError('tracked sampling or restored rollout observer not exercised')
            for row in tracked['labels']:
                check_alignment(row['observation'], game_master)
            # A late public checkpoint with seen benches exercises more memory
            # than the opening. Keep its original clock and all uncertainty.
            label = max(tracked['labels'], key=lambda r: (len(r['observation']['history']), r['observation']['clock']))
            observation = label['observation']
            query_path = folder / 'query.json'
            query_path.write_text(json.dumps(observation) + '\n')
            poisoned_path = folder / 'query-hidden-extras.json'
            poisoned_path.write_text(json.dumps(dict(observation, trueOpponentEnergy=99,
                actualOpponentTeam=['forbidden'], trueOpponentMoves=['forbidden'], incomingMove='forbidden',
                actualOpponentStyle='forbidden')) + '\n')
            common = [generator, output / 'inputs', command[2], output / 'inputs', '--belief-lab', '--belief-champion',
                      '--worlds', 8, '--belief-seed', 7001, '--belief-continuation', args.continuation]
            results = []
            for name, prior, query in [('tracked', args.prior, query_path), ('hidden', args.prior, poisoned_path),
                                       ('ranked', 'ranked', query_path)]:
                path = folder / f'query-{name}.json'
                results.append(execute([*common, '--belief-query', query, '--belief-prior', prior, '--out', path], path))
            if results[0] != results[1]:
                raise ValueError('contradictory hidden extras affected public search')
            for field in ['sampledRosters', 'sampledContinuations', 'x', 'c', 'legal', 'championThrow', 'championShieldLogit']:
                if results[0].get(field) != results[2].get(field):
                    raise ValueError(f'tracked beliefs changed fixed reference or common rosters: {field}')
            checks = check_draws(observation, results[0]['trackedDraws'], game_master)
            check_continuations(results[0]['sampledContinuations'], 8, args.continuation)
            # A positive sensitivity control complements hidden-extra rejection:
            # changing only the public energy belief must change sampled energy,
            # while leaving fixed reference projections and roster worlds alone.
            active_draws = [d for d in results[0]['trackedDraws'] if d['species'] == observation['opponent']['species']]
            if not active_draws:
                raise ValueError('missing tracked active-opponent draws')
            changed = copy.deepcopy(observation)
            state = changed['trackerMemory']['state']
            energy = 0 if all(d['energy'] == 100 for d in active_draws) else 100
            state.pop('runningSince', None)
            for candidate in state['pokemon'][state['active']]['candidates']:
                candidate.update(lowBase=energy, highBase=energy)
            changed_path = folder / 'query-changed-public-energy.json'
            changed_path.write_text(json.dumps(changed) + '\n')
            response_path = folder / 'query-changed-energy-result.json'
            response = execute([*common, '--belief-query', changed_path, '--belief-prior', args.prior,
                                '--out', response_path], response_path)
            new_draws = [d for d in response['trackedDraws'] if d['species'] == observation['opponent']['species']]
            if not new_draws or any(d['energy'] != energy for d in new_draws) or new_draws == active_draws:
                raise ValueError('changed public energy belief did not change active samples')
            for field in ['sampledRosters', 'sampledContinuations', 'x', 'c', 'legal', 'championThrow', 'championShieldLogit']:
                if response.get(field) != results[0].get(field):
                    raise ValueError('public energy sensitivity control changed fixed projection or worlds')
            manifest['cases'].append(dict(case=probe['case'], referenceReplayVerified=True, zeroBudgetVerified=True,
                hiddenExtrasVerified=True, commonRostersVerified=True, alignedDecisions=len(tracked['labels']),
                publicEnergySensitivityVerified=True, restoredRollouts=tracked['restoredRollouts'], **checks))
            save()
            print(f'Tracked search audit {index}/{len(original["probes"])} passed', flush=True)
        if digest(generator) != manifest['generatorSHA256'] or any(digest(output / 'inputs' / n) != sha for n, sha in manifest['inputSHA256'].items()):
            raise ValueError('frozen audit context changed')
        manifest['status'] = 'complete'
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
