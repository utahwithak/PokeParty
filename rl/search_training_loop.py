#!/usr/bin/env python3
"""Bounded public-belief search / learner-state aggregation experiment.

Uses a controlled observable throw/shield baseline. It is deliberately separate
from incumbent promotion, whose information and action interfaces differ.
"""

import argparse
import itertools
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np

from distill_switch import teaching_cases
from train_battler import ROOT, digest, roster_key
from training_artifacts import review_inputs


def parity_dataset(folder):
    folder.mkdir()
    rng = np.random.default_rng(17)
    rows = []
    for part, count in [('train', 512), ('validation', 128)]:
        for signal in rng.uniform(-1, 1, count):
            values = [.5 + .4 * signal, .5 - .4 * signal, 0]
            rows.append(dict(x=[float(signal), 1], v=list(map(float, values)), legal=[0, 1], c=0,
                y=int(values[1] > values[0] + .05), partition=part, rosters=[[part + '-a'], [part + '-b']]))
    path = folder / 'switch_dataset.jsonl'
    path.write_text(''.join(json.dumps(r) + '\n' for r in rows))
    (folder / 'switch_meta.json').write_text(json.dumps(dict(featureNames=['public_signal', 'constant'])) + '\n')
    return path


def episode_rows(case, episode, iteration):
    names = episode['featureNames']
    rows = []
    for label in episode['labels']:
        public = {'own', 'active', 'ownShields', 'opponentShields', 'opponent', 'history', 'opponentOthers', 'mandatory', 'locked', 'clock', 'timing'}
        if set(label['observation']) != public:
            raise ValueError('unexpected fields crossed the public observation boundary')
        if len(label['x']) != len(names) or label['c'] not in label['legal'] or label['chosen'] not in label['legal']:
            raise ValueError('invalid learner-state label')
        if len(label['v']) != 3 or any(not np.isfinite(v) or not 0 <= v <= 1 for v in label['v']):
            raise ValueError('invalid sampled action values')
        rows.append(dict(x=label['x'], v=label['v'], c=label['c'], y=label['y'], legal=label['legal'],
            chosen=label['chosen'], iteration=iteration, partition=case['partition'],
            rosters=[list(roster_key(t)) for t in case['teams']]))
    return rows


def evaluation_summary(rows):
    def scores(group):
        return dict(pairedGames=len(group),
            baselineScore=sum(r['baseline'] for r in group) / len(group),
            searchMinusBaseline=sum(r['search']-r['baseline'] for r in group) / len(group),
            studentMinusBaseline=sum(r['student']-r['baseline'] for r in group) / len(group))
    return dict(**scores(rows), fields=[dict(seed=seed, **scores([r for r in rows if r['seed'] == seed]))
                                       for seed in sorted({r['seed'] for r in rows})],
                interpretation='Descriptive paired results on shared rosters; not independent-game confidence or incumbent promotion.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source_run', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--exclude-teams', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--iterations', type=int, default=2)
    parser.add_argument('--train-cases', type=int, default=48)
    parser.add_argument('--validation-cases', type=int, default=16)
    parser.add_argument('--eval-teams', type=int, default=8)
    parser.add_argument('--worlds', type=int, default=8)
    parser.add_argument('--seed', type=int, default=1700001)
    args = parser.parse_args()
    if not 1 <= args.iterations <= 5 or min(args.train_cases, args.validation_cases) < 2 or not 4 <= args.eval_teams <= 20 or not 1 <= args.worlds <= 64 or args.seed < 0:
        parser.error('invalid bounded search experiment')
    source = args.source_run.resolve()
    artifacts = review_inputs(source)
    reports = [json.loads(p.read_text()) for p in artifacts['reports']]
    cases = teaching_cases(reports, [], args.train_cases, args.validation_cases, args.seed)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    engine = output / 'engine'
    engine.mkdir()
    generator = engine / 'generate'
    shutil.copy2(args.generator, generator)
    bundle = args.generator.parent / 'PokePartyCore_BattleCore.bundle'
    if bundle.is_dir():
        shutil.copytree(bundle, engine / bundle.name)
    for name in ['main.swift', 'BeliefSwitchLab.swift', 'PublicChampionPilot.swift', 'PublicTrackerAudit.swift']:
        shutil.copy2(ROOT / 'rl' / name, engine / name)
    scripts = output / 'source'
    scripts.mkdir()
    for name in ['search_training_loop.py', 'train_search_switch.py', 'train_observable_switch.py', 'throw_training_metrics.py']:
        shutil.copy2(ROOT / 'rl' / name, scripts / name)
    for path in ['Core/Sources/BattleCore/PublicBattleObservation.swift', 'PokeParty/Engine/OpponentTracker.swift',
                 'PokeParty/Engine/OpponentCatalog.swift', 'PokeParty/Engine/FormPrintGallery.swift',
                 'PokeParty/Services/OpponentNameMatcher.swift', 'PokeParty/Services/OpponentTypeReader.swift']:
        shutil.copy2(ROOT / path, scripts / Path(path).name)
    config = artifacts['manifest']['configuration']
    if {args.seed + 10000, args.seed + 10001} & {config['train_seed'], *[r['seed'] for r in reports]}:
        parser.error('fresh evaluation seeds required')
    excluded = json.loads(args.exclude_teams.read_text())
    for report in reports:
        excluded.extend(report['teams'])
    exclusions = output / 'all_seen_teams.json'
    manifest = dict(schemaVersion=1, status='running', stage='parity', deployment='unchanged', rounds=[],
        configuration={k: str(v) if isinstance(v, Path) else v for k, v in vars(args).items()},
        generatorSHA256=digest(generator), inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
        sourceSHA256={p.name: digest(p) for p in scripts.iterdir()}, sourceManifestSHA256=digest(artifacts['manifestPath']),
        limitations=['Restricted observable research task; not a promotion comparison with the privileged champion.',
            'Root-sampled rollout search, not full POMCP or minimax.',
            'Sampled worlds use ranked move/stat priors, coarse HP and broad energy hypotheses; they are not a calibrated posterior.',
            'Confirmed observed faints are excluded; unobserved status and stale last-seen counts remain approximate.',
            'Timing assumes exact public animation/counter tracking; counter-swap phases and hidden ability state remain approximate.',
            'Simulator switch seams may use hidden state to decide when policies are called.',
            'Analytic parity is a training preflight, not evidence of battle skill.'])

    def save():
        exclusions.write_text(json.dumps(list({roster_key(t): t for t in excluded}.values())) + '\n')
        manifest['exclusionsSHA256'] = digest(exclusions)
        pending = output / 'learning.json.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(output / 'learning.json')

    def execute(command, log):
        if digest(generator) != manifest['generatorSHA256'] or any(
                digest(output / 'inputs' / name) != sha for name, sha in manifest['inputSHA256'].items()):
            raise ValueError('frozen experiment context changed')
        argv = list(map(str, command))
        with (output / 'commands.jsonl').open('a') as history:
            history.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with log.open('w') as stream:
            subprocess.run(argv, cwd=ROOT, env=dict(os.environ, RL_WORKERS='2', VECLIB_MAXIMUM_THREADS='2', OPENBLAS_NUM_THREADS='2'),
                           stdout=stream, stderr=subprocess.STDOUT, check=True)

    common = [generator, output / 'inputs', config['pool_size'], output / 'inputs']
    def episode(case, path, model=None, collect=False, search=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        teams = path.with_suffix('.teams.json')
        teams.write_text(json.dumps(case['teams']) + '\n')
        command = [*common, '--belief-lab', '--teams', teams, '--seat', case['seat'], '--out', path,
                   '--worlds', args.worlds, '--belief-seed', 7001]
        if model:
            command.extend(['--belief-student', model])
        if collect:
            command.append('--collect')
        if search:
            command.append('--belief-search-player')
        execute(command, path.with_suffix('.log'))
        return json.loads(path.read_text())

    try:
        save()
        probe = parity_dataset(output / 'parity')
        execute([sys.executable, scripts / 'train_search_switch.py', probe, output / 'parity/student.json'], output / 'parity/train.log')
        parity = json.loads((output / 'parity/student.json').read_text())
        passed = parity['validationRegret'] < .25 * parity['baselineRegret'] and parity['validationOverrides'] > 0
        manifest['parity'] = dict(passed=passed, baselineRegret=parity['baselineRegret'], studentRegret=parity['validationRegret'])
        if not passed:
            raise ValueError('analytic equal-information learning preflight failed')

        aggregate, student, first_observation = [], None, None
        for iteration in range(1, args.iterations + 1):
            folder = output / f'round-{iteration:03d}'
            folder.mkdir()
            manifest['stage'] = f'collecting-{iteration}'
            entry = dict(iteration=iteration, behavior='observable baseline' if student is None else str(student), positions=0)
            manifest['rounds'].append(entry)
            save()
            for i, case in enumerate(cases, 1):
                result = episode(case, folder / f'episode-{i:03d}.json', model=student, collect=True)
                aggregate.extend(episode_rows(case, result, iteration))
                if first_observation is None and result['labels']:
                    first_observation = result['labels'][0]['observation']
                if i % 16 == 0:
                    print(f'Round {iteration}: collected {i}/{len(cases)} learner episodes', flush=True)
            dataset = folder / 'switch_dataset.jsonl'
            dataset.write_text(''.join(json.dumps(r) + '\n' for r in aggregate))
            (folder / 'switch_meta.json').write_text(json.dumps(dict(featureNames=result['featureNames'])) + '\n')
            model = folder / 'student.json'
            execute([sys.executable, scripts / 'train_search_switch.py', dataset, model], folder / 'train.log')
            entry.update(positions=len(aggregate), modelSHA256=digest(model), datasetSHA256=digest(dataset),
                local={k: v for k, v in json.loads(model.read_text()).items() if k in ['validationRegret', 'baselineRegret', 'validationOverrides']})
            student = model
            save()

        if first_observation is None:
            raise ValueError('no public observations collected')
        public = output / 'public-query.json'
        public.write_text(json.dumps(first_observation) + '\n')
        poisoned = output / 'public-query-with-hidden-extras.json'
        poisoned.write_text(json.dumps(dict(first_observation, actualOpponentTeam=['forbidden'], trueOpponentEnergy=99,
                                           trueOpponentMoves=['forbidden'])) + '\n')
        queries = []
        for i, query in enumerate([public, poisoned]):
            path = output / f'query-{i}.json'
            execute([*common, '--belief-lab', '--belief-query', query, '--worlds', args.worlds, '--out', path], path.with_suffix('.log'))
            queries.append(path.read_bytes())
        if queries[0] != queries[1]:
            raise ValueError('hidden extras affected public query')
        visible_change = json.loads(public.read_text())
        own = visible_change['own'][visible_change['active']]
        own['energy'] = (own['energy'] + 20) % 101
        changed = output / 'public-query-changed-visible.json'
        changed.write_text(json.dumps(visible_change) + '\n')
        result = output / 'query-visible-changed.json'
        execute([*common, '--belief-lab', '--belief-query', changed, '--worlds', args.worlds, '--out', result], result.with_suffix('.log'))
        if json.loads(result.read_text())['x'] == json.loads(queries[0])['x']:
            raise ValueError('changed known own energy did not affect public features')
        manifest['publicBoundaryCheck'] = 'passed: hidden extras leave features/action values unchanged; changed known own energy changes features'

        manifest['stage'] = 'fresh-evaluation'
        save()
        evaluations = []
        for seed in [args.seed + 10000, args.seed + 10001]:
            path = output / f'fresh-rosters-{seed}.json'
            execute([*common, '--blind-league', args.eval_teams, '--seed', seed, '--offmeta', 30,
                     '--players', 'rules-blind,nuke', '--exclude-teams', exclusions, '--league-report', path], path.with_suffix('.log'))
            teams = json.loads(path.read_text())['teams']
            if {roster_key(t) for t in teams} & {roster_key(t) for t in excluded}:
                raise ValueError('fresh evaluation reused consumed rosters')
            for index, (a, b) in enumerate(itertools.combinations(range(len(teams)), 2)):
                for seat in [0, 1]:
                    case = dict(teams=[teams[a], teams[b]], seat=seat)
                    directory = output / f'evaluation-{seed}/{index:03d}-{seat}'
                    outcomes = {name: episode(case, directory / f'{name}.json', model=student if name=='student' else None,
                                             search=name=='search')['score'] for name in ['baseline', 'search', 'student']}
                    evaluations.append(dict(seed=seed, pairing=[a,b], seat=seat, **outcomes))
            excluded.extend(teams)
            save()
            print(f'Fresh field {seed} completed', flush=True)
        manifest['evaluation'] = evaluation_summary(evaluations)
        (output / 'paired-outcomes.json').write_text(json.dumps(evaluations) + '\n')
        manifest.update(status='complete', stage='complete', student=str(student), promotion='not evaluated against incumbent')
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
