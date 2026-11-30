#!/usr/bin/env python3
"""Collect public behavior on separate roster fields and train an isolated style model."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import itertools
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import threading

from train_battler import ROOT, digest, roster_key
from train_opponent_style import CLASSES, FEATURES


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--exclude-teams', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--train-teams', type=int, default=16)
    parser.add_argument('--validation-teams', type=int, default=8)
    parser.add_argument('--train-pairs', type=int, default=24)
    parser.add_argument('--validation-pairs', type=int, default=12)
    parser.add_argument('--workers', type=int, default=2)
    parser.add_argument('--seed', type=int, default=1940001)
    parser.add_argument('--reuse-cases', type=Path, help='recollect a completed experiment with a richer public feature schema')
    args = parser.parse_args()
    if not 1 <= args.workers <= 4 or any(not 4 <= n <= 32 for n in [args.train_teams, args.validation_teams]):
        parser.error('bounded workers and four to 32 teams per partition required')
    for n, pairs in [(args.train_teams, args.train_pairs), (args.validation_teams, args.validation_pairs)]:
        if not 1 <= pairs <= n * (n - 1) // 2:
            parser.error('invalid pair count')
    source = args.source.resolve()
    prior = json.loads((source / 'learning.json').read_text())
    if prior['status'] != 'complete' or any(digest(source / 'inputs' / n) != sha for n, sha in prior['inputSHA256'].items()):
        raise ValueError('completed source experiment and intact inputs required')
    commands = [json.loads(line)['argv'] for line in (source / 'commands.jsonl').read_text().splitlines()]
    pool_size = next(c[2] for c in commands if '--belief-lab' in c)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    (output / 'engine').mkdir()
    generator = output / 'engine/generate'
    shutil.copy2(args.generator, generator)
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', output / 'engine/PokePartyCore_BattleCore.bundle')
    scripts = output / 'source'
    scripts.mkdir()
    paths = ['rl/learn_opponent_style.py', 'rl/train_opponent_style.py', 'rl/main.swift', 'rl/BeliefSwitchLab.swift',
             'rl/PublicOpponentStyle.swift', 'rl/PublicChampionPilot.swift', 'rl/PublicTrackerAudit.swift', 'rl/build.sh',
             'PokeParty/Engine/OpponentTracker.swift', 'PokeParty/Engine/OpponentCatalog.swift',
             'PokeParty/Engine/FormPrintGallery.swift', 'PokeParty/Services/OpponentNameMatcher.swift',
             'PokeParty/Services/OpponentTypeReader.swift', 'Core/Sources/BattleCore/Battle.swift',
             'Core/Sources/BattleCore/ThreeVThreeBattle.swift', 'Core/Sources/BattleCore/PublicBattleObservation.swift']
    for path in paths:
        shutil.copy2(ROOT / path, scripts / Path(path).name)
    excluded = json.loads(args.exclude_teams.read_text()) + json.loads((source / 'all_seen_teams.json').read_text())
    manifest = dict(status='running', stage='rosters', deployment='unchanged', configuration={k:str(v) if isinstance(v,Path) else v for k,v in vars(args).items()},
        generatorSHA256=digest(generator), inputSHA256={p.name:digest(p) for p in (output / 'inputs').iterdir()},
        sourceSHA256={p.name:digest(p) for p in scripts.iterdir()}, partitions={}, completedEpisodes=0,
        interpretation='Supervised synthetic opponent-style experiment; targets never enter public features or planner state.')
    lock = threading.Lock()

    def save():
        exclusions = output / 'all_seen_teams.json'
        exclusions.write_text(json.dumps(list({roster_key(t):t for t in excluded}.values())) + '\n')
        manifest['exclusionsSHA256'] = digest(exclusions)
        temporary = output / 'learning.json.tmp'
        temporary.write_text(json.dumps(manifest, indent=2) + '\n')
        temporary.replace(output / 'learning.json')

    def execute(argv, log):
        argv = list(map(str, argv))
        with lock, (output / 'commands.jsonl').open('a') as stream:
            stream.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with log.open('w') as stream:
            subprocess.run(argv, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True,
                env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))

    common = [generator, output / 'inputs', pool_size, output / 'inputs']
    rows, cases = [], []
    try:
        save()
        if args.reuse_cases:
            reused = args.reuse_cases.resolve()
            previous = json.loads((reused / 'learning.json').read_text())
            if previous['status'] != 'complete' or digest(reused / 'public-style-dataset.jsonl') != previous['datasetSHA256']:
                raise ValueError('completed, intact public-style dataset required for recollection')
            if previous['inputSHA256'] != manifest['inputSHA256']:
                raise ValueError('recollection must use identical game data and reference models')
            prior_rows = {}
            for line in (reused / 'public-style-dataset.jsonl').read_text().splitlines():
                row = json.loads(line)
                prior_rows.setdefault(int(row['episode'].split(':')[-1]), []).append(row)
            prior_commands = [json.loads(line)['argv'] for line in (reused / 'commands.jsonl').read_text().splitlines()]
            for index, samples in sorted(prior_rows.items()):
                folder = reused / f'episode-{index:04d}'
                command = next(c for c in prior_commands if str(folder / 'episode.json') in c)
                teams = json.loads((folder / 'teams.json').read_text())
                style = command[command.index('--belief-opponent') + 1]
                if any(r['style'] != style or r['rosters'] != ['+'.join(roster_key(t)) for t in teams] for r in samples):
                    raise ValueError('reused labels or roster identities do not match captured episode')
                cases.append(dict(partition=samples[0]['partition'], teams=teams, style=style,
                    seat=int(command[command.index('--seat') + 1]), actor=int(command[command.index('--belief-actor') + 1]),
                    expectedScore=json.loads((folder / 'episode.json').read_text())['score'], priorSamples=samples))
                excluded.extend(teams)
            manifest.update(reusedManifestSHA256=digest(reused / 'learning.json'), partitions=previous['partitions'])
            save()
        for offset, (partition, count, pair_count) in enumerate([] if args.reuse_cases else [
                ('train', args.train_teams, args.train_pairs), ('validation', args.validation_teams, args.validation_pairs)]):
            report = output / f'{partition}-rosters.json'
            execute([*common, '--blind-league', count, '--seed', args.seed + offset, '--offmeta', 30,
                     '--players', 'rules-blind,nuke', '--exclude-teams', output / 'all_seen_teams.json', '--league-report', report],
                    report.with_suffix('.log'))
            teams = json.loads(report.read_text())['teams']
            keys = {roster_key(t) for t in teams}
            if len(teams) != count or len(keys) != count or keys & {roster_key(t) for t in excluded}:
                raise ValueError('generated classifier rosters overlap exclusions or are not unique')
            excluded.extend(teams)
            # Leads and bench order are varied independently of the style label.
            rng = random.Random(args.seed + offset)
            for team in teams:
                rng.shuffle(team)
            pairs = list(itertools.combinations(range(count), 2))
            rng.shuffle(pairs)
            for pair_index, (a,b) in enumerate(pairs[:pair_count]):
                for style, seat, actor in itertools.product(CLASSES, [0,1], [0,1]):
                    cases.append(dict(partition=partition, pair=pair_index, teams=[teams[a],teams[b]], style=style, seat=seat, actor=actor))
            manifest['partitions'][partition] = dict(teams=count, pairs=pair_count, rosterKeys=sorted('+'.join(k) for k in keys))
            save()

        def collect(item):
            index, case = item
            folder = output / f'episode-{index:04d}'
            folder.mkdir()
            (folder / 'teams.json').write_text(json.dumps(case['teams']) + '\n')
            trace = folder / 'public-style.json'
            episode = folder / 'episode.json'
            execute([*common, '--belief-lab', '--belief-champion', '--teams', folder / 'teams.json', '--seat', case['seat'],
                     '--belief-actor', case['actor'], '--belief-opponent', case['style'], '--belief-style-trace', trace, '--out', episode],
                    folder / 'native.log')
            recorded = json.loads(trace.read_text())
            if recorded['featureNames'] != FEATURES:
                raise ValueError('native public behavior feature schema mismatch')
            if 'expectedScore' in case:
                if json.loads(episode.read_text())['score'] != case['expectedScore']:
                    raise ValueError('feature recollection changed the executed game outcome')
                old, new = case['priorSamples'], recorded['samples']
                if len(old) != len(new) or any(a['clock'] != b['clock'] or a['evidence'] != b['evidence'] or
                    a['x'] != b['x'][:len(a['x'])] for a,b in zip(old,new)):
                    raise ValueError('feature recollection changed existing public observations')
            identity = f'{case["partition"]}:{index}'
            return [dict(sample, partition=case['partition'], episode=identity, style=case['style'],
                         rosters=['+'.join(roster_key(t)) for t in case['teams']]) for sample in recorded['samples']]

        manifest['stage'] = 'public-behavior'
        save()
        with ThreadPoolExecutor(max_workers=args.workers) as workers:
            for start in range(0, len(cases), args.workers * 16):
                for episode_rows in workers.map(collect, list(enumerate(cases[start:start + args.workers * 16], start))):
                    rows.extend(episode_rows)
                    manifest['completedEpisodes'] += 1
                save()
                print(f'Public behavior episodes {manifest["completedEpisodes"]}/{len(cases)}', flush=True)
        dataset = output / 'public-style-dataset.jsonl'
        dataset.write_text(''.join(json.dumps(r) + '\n' for r in rows))
        manifest.update(stage='training', datasetSHA256=digest(dataset), samples=len(rows))
        save()
        model = output / 'opponent-style.json'
        execute([sys.executable, scripts / 'train_opponent_style.py', dataset, model], output / 'training.log')
        trained = json.loads(model.read_text())
        if digest(generator) != manifest['generatorSHA256'] or any(digest(output / 'inputs' / n) != sha for n,sha in manifest['inputSHA256'].items()):
            raise ValueError('frozen classifier context changed')
        manifest.update(status='complete', stage='complete', modelSHA256=digest(model), validation=trained['validation'],
                        classificationGatePassed=trained['classificationGatePassed'])
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
