#!/usr/bin/env python3
"""Teach an observable switch classifier from verified multi-decision reference trajectories."""

import argparse
import json
import os
import random
import shutil
import subprocess
import sys
from pathlib import Path

from battle_training_loop import assess
from review_battler import policy_games
from tactical_benchmark import validate_result
from training_artifacts import review_inputs
from train_battler import ROOT, digest, roster_key, summarize


def teaching_cases(reports, fixtures, train_count, validation_count, seed):
    fixed = {roster_key(t) for c in fixtures for t in c['teams']}
    available = sorted({roster_key(t) for r in reports for t in r['teams']} - fixed)
    if len(available) < 4:
        raise ValueError('need more rosters outside the diagnostic fixtures')
    rng = random.Random(seed)
    rng.shuffle(available)
    held_out = set(available[:max(2, len(available) // 4)])
    pools = {'train': {}, 'validation': {}}
    seen = {json.dumps([c['teams'], c['opponent'], c['seat'], c['energyBias']], sort_keys=True) for c in fixtures}
    for r in reports:
        for (opponent, a, b, seat), outcome in policy_games(r, 'chain', set(r['players']) - {'chain', 'chain2'}).items():
            teams = [r['teams'][a], r['teams'][b]]
            split = [roster_key(t) in held_out for t in teams]
            if split[0] != split[1]:
                continue
            key = json.dumps([teams, opponent, seat, r['energyBias']], sort_keys=True)
            if key in seen:
                continue
            seen.add(key)
            partition = 'validation' if all(split) else 'train'
            case = dict(teams=teams, opponent=opponent, seat=seat, energyBias=r['energyBias'],
                        baseline=dict(score=outcome['score'], rating=outcome['rating']), partition=partition)
            pools[partition].setdefault((opponent, seat, outcome['score']), []).append(case)
    result = [dict(c, partition='train') for c in fixtures]
    for partition, count in [('train', train_count), ('validation', validation_count)]:
        buckets = pools[partition]
        for values in buckets.values():
            rng.shuffle(values)
        selected = []
        while len(selected) < count and any(buckets.values()):
            for key in sorted(buckets):
                if buckets[key] and len(selected) < count:
                    selected.append(buckets[key].pop())
        if len(selected) != count:
            raise ValueError('insufficient roster-disjoint teaching cases: ' + partition)
        result.extend(selected)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source_run', type=Path)
    parser.add_argument('--benchmark', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--exclude-teams', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--train-cases', type=int, default=160)
    parser.add_argument('--validation-cases', type=int, default=48)
    parser.add_argument('--eval-teams', type=int, default=40)
    parser.add_argument('--confirm-teams', type=int, default=60)
    parser.add_argument('--seed', type=int, default=1530001)
    parser.add_argument('--workers', type=int, default=4)
    args = parser.parse_args()
    if min(args.train_cases, args.validation_cases) < 2 or min(args.eval_teams, args.confirm_teams) < 4 or args.workers < 1:
        parser.error('invalid distillation bounds')
    source = args.source_run.resolve()
    captured = review_inputs(source)
    benchmark = json.loads((args.benchmark / 'benchmark.json').read_text())
    if benchmark['status'] != 'complete' or benchmark['sourceManifestSHA256'] != digest(captured['manifestPath']):
        parser.error('benchmark must be complete and use the same source champion')
    fixtures = [{k: c[k] for k in ['teams', 'opponent', 'seat', 'energyBias', 'baseline']} for c in benchmark['cases']]
    reports = [json.loads(p.read_text()) for p in captured['reports']]
    cases = teaching_cases(reports, fixtures, args.train_cases, args.validation_cases, args.seed)
    config = captured['manifest']['configuration']
    screen_seeds = [args.seed + 10000, args.seed + 10001]
    confirm_seeds = [args.seed + 20000, args.seed + 20001]
    if {config['train_seed'], *[r['seed'] for r in reports]} & {*screen_seeds, *confirm_seeds}:
        parser.error('fresh evaluation seeds required')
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
    shutil.copy2(ROOT / 'rl/main.swift', engine / 'main.swift')
    for name in ['distill_switch.py', 'train_observable_switch.py']:
        shutil.copy2(ROOT / 'rl' / name, output / name)
    chain = [output / 'inputs' / f'throw_base_{i}.json' for i in range(len(config['base_chain']))]
    excluded = json.loads(args.exclude_teams.read_text())
    for report in reports:
        excluded.extend(report['teams'])
    excluded.extend(t for case in cases for t in case['teams'])
    exclusions = output / 'all_seen_teams.json'
    environment = dict(os.environ, RL_WORKERS=str(args.workers), VECLIB_MAXIMUM_THREADS=str(args.workers),
                       OPENBLAS_NUM_THREADS=str(args.workers), OMP_NUM_THREADS=str(args.workers))
    model = output / 'switch_candidate.json'
    manifest = dict(schemaVersion=1, status='running', stage='teaching', deployment='unchanged', cases=[],
        sourceRun=str(source), sourceManifestSHA256=digest(captured['manifestPath']),
        benchmarkSHA256=digest(args.benchmark / 'benchmark.json'), generatorSHA256=digest(generator),
        inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
        configuration={k: str(v) if isinstance(v, Path) else v for k, v in vars(args).items()},
        limitations=['Privileged search supplies targets, not student inputs.',
            'Only switch inputs are sanitized. Existing throw/shield policies and opponent remain unchanged.',
            'Switching occurs at existing simulator seams, not arbitrary live moments.',
            'Teacher imitation metrics are not outcome evidence; separate fresh screening and confirmation decide acceptance.',
            'No population archive or bundled live weights are changed.'])

    def save():
        exclusions.write_text(json.dumps(list({roster_key(t): t for t in excluded}.values())) + '\n')
        manifest['allSeenTeamsSHA256'] = digest(exclusions)
        pending = output / 'distillation.json.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(output / 'distillation.json')

    def execute(command, log):
        if digest(generator) != manifest['generatorSHA256'] or any(
                digest(output / 'inputs' / name) != expected for name, expected in manifest['inputSHA256'].items()):
            raise ValueError('captured distillation inputs changed')
        if 'candidateSHA256' in manifest and digest(model) != manifest['candidateSHA256']:
            raise ValueError('student changed during evaluation')
        argv = list(map(str, command))
        with (output / 'commands.jsonl').open('a') as history:
            history.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with log.open('w') as stream:
            subprocess.run(argv, cwd=ROOT, env=environment, stdout=stream, stderr=subprocess.STDOUT, check=True)

    samples, names = [], None
    try:
        save()
        for index, case in enumerate(cases, 1):
            folder = output / f'teacher-{index:03d}'
            folder.mkdir()
            teams = folder / 'teams.json'
            teams.write_text(json.dumps(case['teams']) + '\n')
            path = folder / 'search.json'
            execute([generator, output / 'inputs', config['pool_size'], output / 'inputs',
                '--tactical-search', '--switch-teacher', '--teams', teams, '--out', path,
                '--throw-chain', ','.join(map(str, chain)), '--margin', config['margin'],
                '--opponent', case['opponent'], '--seat', case['seat'], '--bias', case['energyBias'],
                '--search-depth', 3, '--beam-width', 6, '--search-budget', 1600], folder / 'search.log')
            report = json.loads(path.read_text())
            validate_result(case, report, {'switch'})
            if names is not None and names != report['observableSwitchFeatureNames']:
                raise ValueError('teacher feature schema changed')
            names = report['observableSwitchFeatureNames']
            rosters = [list(roster_key(t)) for t in case['teams']]
            trajectory = report['searches']['switch']
            for decision in trajectory['decisions']:
                if decision['kind'] == 'switch':
                    x = decision['observableSwitchFeatures']
                    if len(x) != len(names):
                        raise ValueError('missing sanitized switch features')
                    samples.append(dict(x=x, y=decision['chosen'], legal=decision['legal'], rosters=rosters,
                                        partition=case['partition'], teacherCase=index))
            manifest['cases'].append(dict(case, reportSHA256=digest(path), teacher=trajectory['best']))
            save()
            if index % 20 == 0:
                print(f'Taught {index}/{len(cases)} cases; {len(samples)} switch positions', flush=True)
        dataset = output / 'switch_dataset.jsonl'
        dataset.write_text(''.join(json.dumps(s) + '\n' for s in samples))
        (output / 'switch_meta.json').write_text(json.dumps(dict(featureNames=names)) + '\n')
        manifest.update(stage='training', datasetSHA256=digest(dataset), positions=len(samples))
        save()
        execute([sys.executable, output / 'train_observable_switch.py', dataset, model], output / 'train.log')
        manifest.update(candidateSHA256=digest(model), localValidation={k: v for k, v in json.loads(model.read_text()).items()
                        if k in ['validationLoss', 'validationAccuracy', 'trainingPositions', 'validationPositions']})

        def evaluate(seeds, count, stage):
            manifest['stage'] = stage
            save()
            evaluated = []
            for seed in seeds:
                for bias in config['biases']:
                    path = output / f'{stage}-{seed}-bias-{bias}.json'
                    execute([generator, output / 'inputs', config['pool_size'], output / 'inputs',
                        '--blind-league', count, '--seed', seed, '--bias', bias, '--offmeta', 30,
                        '--exclude-teams', exclusions, '--observable-switch-candidate', model,
                        '--throw-chain', ','.join(map(str, chain)), '--throw-chain2', ','.join(map(str, chain)),
                        '--margin', config['margin'], '--players', 'chain,chain2,rules-blind,engine-blind,nuke,spam',
                        '--league-report', path], path.with_suffix('.log'))
                    report = json.loads(path.read_text())
                    if {roster_key(t) for t in excluded} & {roster_key(t) for t in report['teams']}:
                        raise ValueError('student evaluation reused a consumed roster')
                    excluded.extend(report['teams'])
                    evaluated.append(report)
                    save()
                    print(f'{stage}: seed {seed}, bias {bias} complete', flush=True)
            return summarize(evaluated)

        screening = evaluate(screen_seeds, args.eval_teams, 'screening')
        manifest['screening'] = screening
        reasons = assess(screening)
        if not reasons:
            manifest['confirmation'] = evaluate(confirm_seeds, args.confirm_teams, 'confirmation')
            reasons = assess(manifest['confirmation'])
        manifest.update(status='complete', stage='complete', acceptedOffline=not reasons, reasons=reasons)
        print(f'Complete: switch student field delta {screening["meanFieldDelta"]:+.2%}; accepted={not reasons}', flush=True)
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
