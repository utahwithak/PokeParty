#!/usr/bin/env python3
"""Fixed-field checkpoint diagnosis followed by one reserved-roster evaluation."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import traceback

import numpy as np

import coach_iteration as ci
from audit_policy_actions import action_counts
from coach_validation import roster_key
from selective_coach_training import paired_interval
from start_verified_training import digest, verify_frozen


GENERATIONS = [0, 10, 15, 20, 25, 30, 35, 40]


def verify_context(run, job):
    verify_frozen(run, job)
    for name, expected in job['modelSHA256'].items():
        if digest(run / 'policies' / name) != expected:
            raise ValueError('frozen model changed')
    for name, key in [('fixed-games.json', 'fixedGamesSHA256'), ('external-games.json', 'externalGamesSHA256')]:
        if digest(run / name) != job[key]:
            raise ValueError('frozen evaluation field changed')


def embedded_teams(value):
    if isinstance(value, list):
        if len(value) == 3 and all(isinstance(m, dict) and 'speciesId' in m and 'fastMoveId' in m for m in value):
            yield value
        else:
            for child in value:
                yield from embedded_teams(child)
    elif isinstance(value, dict):
        for child in value.values():
            yield from embedded_teams(child)


def unused_teams(known, count, seed):
    excluded = {roster_key(t) for t in known}
    # Recombine valid ranked members; species/moves remain familiar, roster triples do not.
    members = {json.dumps(m, sort_keys=True): m for t in known for m in t}
    members = list(members.values())
    rng = random.Random(seed)
    result = []
    for _ in range(count * 1000):
        team = rng.sample(members, 3)
        key = roster_key(team)
        if len(set(key)) == 3 and key not in excluded:
            result.append(team)
            excluded.add(key)
        if len(result) == count:
            return result
    raise ValueError('could not construct enough unused rosters')


def score_summary(games):
    result = {style: float(np.mean([g['score'] for g in games if g['style'] == style])) for style in ci.STYLES}
    result['all'] = float(np.mean([g['score'] for g in games]))
    return result


def first_deviation(episode):
    for index, row in enumerate(episode['transitions']):
        data = row['input']
        if row['a'] != data['coach']:
            observation = data['observation']
            own = observation['own'][observation['active']]
            return dict(index=index, kind=data['kind'], action=row['a'], coach=data['coach'],
                clock=observation['clock'], own=own, opponent=observation['opponent'],
                ownShields=observation['ownShields'], opponentShields=observation['opponentShields'])
    return None


def evaluate(run, runner, games, policy, path, phase, mode='sample'):
    metadata = dict(policySHA256=digest(policy), gamesSHA256=hashlib.sha256(
        json.dumps(games, sort_keys=True).encode()).hexdigest(), mode=mode)
    if path.exists():
        saved = json.loads(path.read_text())
        if saved['request'] != metadata:
            raise ValueError('cached evaluation context differs')
        return saved
    results = []
    with ThreadPoolExecutor(runner.workers) as pool:
        for index, episode in enumerate(pool.map(lambda game: runner.one(game, policy, mode), games), 1):
            results.append(dict(**games[index-1], score=episode['score']))
            if index % 100 == 0 or index == len(games):
                ci.write_json(run / 'progress.json', dict(phase=phase, policy=policy.name,
                    completed=index, total=len(games), updatedAt=datetime.now(timezone.utc).isoformat()))
                print(f'{phase} {policy.name}: {index}/{len(games)}', flush=True)
    saved = dict(request=metadata, games=results, summary=score_summary(results))
    ci.write_json(path, saved)
    return saved


def work(run):
    job_path = run / 'analysis.json'
    job = json.loads(job_path.read_text())
    runner = ci.Runner(run, job['workers'])

    def save(status, phase):
        job.update(status=status, phase=phase, updatedAt=datetime.now(timezone.utc).isoformat())
        ci.write_json(job_path, job)

    try:
        verify_context(run, job)
        games = json.loads((run / 'fixed-games.json').read_text())
        save('running', 'fixed_coach')
        baseline_path = run / 'fixed-coach.json'
        coach = evaluate(run, runner, games, run / 'policies/coach.json', baseline_path, 'fixed')
        curve = []
        for generation in job['generations']:
            verify_context(run, job)
            save('running', f'fixed_generation_{generation}')
            path = run / f'fixed-{generation:04d}.json'
            policy = run / f'policies/steady-{generation:04d}.json'
            result = evaluate(run, runner, games, policy, path, 'fixed')
            interval = paired_interval(path, baseline_path, job['seed'])
            curve.append(dict(generation=generation, summary=result['summary'], coach=coach['summary'],
                gain=result['summary']['all']-coach['summary']['all'], paired=interval))
            ci.write_json(run / 'curve.json', curve)
        # Generation zero is context, not a nominee. Lock one winner before opening external scores.
        selected = max((r for r in curve if r['generation'] >= 10), key=lambda r: (r['gain'], -r['generation']))
        ci.write_json(run / 'nomination.json', dict(generation=selected['generation'],
            policySHA256=digest(run / f'policies/steady-{selected["generation"]:04d}.json'),
            criterion='Highest fixed-field score; earlier generation breaks ties. No external results used.'))
        policy = run / f'policies/steady-{selected["generation"]:04d}.json'
        save('running', 'external')
        external_games = json.loads((run / 'external-games.json').read_text())
        external_coach = evaluate(run, runner, external_games, run / 'policies/coach.json', run / 'external-coach.json', 'external')
        external = evaluate(run, runner, external_games, policy, run / 'external-candidate.json', 'external')
        external_report = dict(generation=selected['generation'], candidate=external['summary'],
            coach=external_coach['summary'], gain=external['summary']['all']-external_coach['summary']['all'],
            paired=paired_interval(run / 'external-candidate.json', run / 'external-coach.json', job['seed']+1))
        ci.write_json(run / 'external-report.json', external_report)
        save('running', 'discordant_cases')
        chosen = json.loads((run / f'fixed-{selected["generation"]:04d}.json').read_text())['games']
        baseline = coach['games']
        cases = []
        # Reproducibly retain up to three wins/losses per style. This is a selected case series.
        for style in ci.STYLES:
            for sign in [-1, 1]:
                indices = [i for i, (a, b) in enumerate(zip(chosen, baseline))
                           if games[i]['style'] == style and (a['score']-b['score'])*sign > 0]
                for index in indices[:3]:
                    folder = run / 'cases' / f'game-{index:04d}'
                    folder.mkdir(parents=True, exist_ok=True)
                    a = runner.one(games[index], policy, 'sample')
                    b = runner.one(games[index], run / 'policies/coach.json', 'sample')
                    if a['score'] != chosen[index]['score'] or b['score'] != baseline[index]['score']:
                        raise ValueError('selected-case replay does not reproduce original outcomes')
                    ci.write_json(folder / 'game.json', games[index])
                    ci.write_json(folder / 'candidate.json', a)
                    ci.write_json(folder / 'coach.json', b)
                    cases.append(dict(index=index, style=style, candidate=a['score'], coach=b['score'],
                                      firstDeviation=first_deviation(a)))
        ci.write_json(run / 'cases.json', cases)
        game_master = json.loads((run / 'inputs/gamemaster.json').read_text())
        action_report = {}
        for sign, name in [(-1, 'candidate_worse'), (1, 'candidate_better')]:
            group = [c for c in cases if (c['candidate']-c['coach'])*sign > 0]
            episodes = [json.loads((run / 'cases' / f'game-{c["index"]:04d}' / 'candidate.json').read_text()) for c in group]
            action_report[name] = dict(games=len(group), actions=action_counts(episodes, game_master),
                firstDeviations={kind: sum(c['firstDeviation'] is not None and c['firstDeviation']['kind'] == kind for c in group)
                                 for kind in ci.KINDS})
        ci.write_json(run / 'case-actions.json', action_report)
        job.update(selectedGeneration=selected['generation'], externalGain=external_report['gain'],
                   interpretation='Selection curve and reserved-roster simulator diagnosis; no model promotion or training.')
        verify_context(run, job)
        save('complete', 'finished')
    except BaseException as error:
        job['error'] = f'{type(error).__name__}: {error}'
        save('failed', job.get('phase', 'startup'))
        traceback.print_exc()
        raise


def start(args):
    source, run = args.source.resolve(), args.output.resolve()
    source_job = json.loads((source / 'training.json').read_text())
    verify_frozen(source, source_job)
    state = json.loads((source / 'state.json').read_text())
    if source_job['status'] != 'complete' or state['generation'] != 40:
        raise ValueError('requires completed 40-generation run')
    if digest(source / 'team_banks.json') != source_job['teamBanksSHA256']:
        raise ValueError('source banks changed')
    run.mkdir(parents=True, exist_ok=False)
    for folder in ['inputs', 'engine']:
        shutil.copytree(source / folder, run / folder)
    (run / 'source').mkdir()
    for name in ['compare_steady_checkpoints.py', 'coach_iteration.py', 'coach_validation.py',
                 'audit_policy_actions.py', 'audit_throw_replay.py', 'selective_coach_training.py', 'start_verified_training.py']:
        shutil.copy2(Path(__file__).parent / name, run / 'source' / name)
    (run / 'policies').mkdir()
    shutil.copy2(source / 'coach.json', run / 'policies/coach.json')
    for generation in GENERATIONS:
        src = source / 'initial/steady.json' if generation == 0 else source / f'generation-{generation:04d}/steady.json'
        ci.require_rules(json.loads(src.read_text()))
        shutil.copy2(src, run / f'policies/steady-{generation:04d}.json')
    banks = json.loads((source / 'team_banks.json').read_text())
    known = banks['training'] + banks['heldOut']
    for path in (source / 'inputs').glob('*.json'):
        known.extend(embedded_teams(json.loads(path.read_text())))
    external = unused_teams(known, args.rosters, args.seed + 1)
    assert not {roster_key(t) for t in external} & {roster_key(t) for t in known}
    ci.write_json(run / 'external-rosters.json', external)
    ci.write_json(run / 'fixed-games.json', ci.field(banks['heldOut'], args.field, random.Random(args.seed)))
    ci.write_json(run / 'external-games.json', ci.field(external, args.field, random.Random(args.seed + 2)))
    job = dict(status='prepared', phase='startup', rulesVersion=ci.RULES_VERSION, sourceRun=str(source),
        seed=args.seed, workers=args.workers, generations=GENERATIONS, gamesPerPolicy=args.field*8,
        externalRosters=args.rosters, excludedRosterKeys=len({roster_key(t) for t in known}),
        sourceManifestSHA256=digest(source / 'training.json'), generatorSHA256=digest(run / 'engine/generate'),
        inputSHA256={p.name:digest(p) for p in (run / 'inputs').iterdir() if p.is_file()},
        sourceSHA256={p.name:digest(p) for p in (run / 'source').iterdir() if p.is_file()},
        modelSHA256={p.name:digest(p) for p in (run / 'policies').iterdir()},
        fixedGamesSHA256=digest(run / 'fixed-games.json'), externalGamesSHA256=digest(run / 'external-games.json'),
        limitations=['New roster triples exclude recorded source banks and input team files; older teacher exposure is not fully known.',
            'Species and moves are familiar; this is roster generalization, not a new league or live-game test.',
            'Shared rosters and repeated checkpoint selection make bootstrap intervals descriptive.',
            'Case series is selected by discordant outcomes; first deviations alone do not establish causality.'])
    ci.write_json(run / 'analysis.json', job)
    environment = dict(os.environ, VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1', OMP_NUM_THREADS='1')
    with (run / 'analysis.log').open('ab') as stream:
        process = subprocess.Popen([sys.executable, str(run / 'source/compare_steady_checkpoints.py'), '_work', str(run)],
            cwd=run, env=environment, stdout=stream, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True)
    (run / 'worker.pid').write_text(str(process.pid)+'\n')
    print(json.dumps(dict(run=str(run), pid=process.pid, gamesPerPolicy=job['gamesPerPolicy']), indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('start')
    p.add_argument('--source', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--field', type=int, default=250)
    p.add_argument('--rosters', type=int, default=256)
    p.add_argument('--workers', type=int, default=4)
    p.add_argument('--seed', type=int, default=9000101)
    p = sub.add_parser('_work')
    p.add_argument('run', type=Path)
    args = parser.parse_args()
    if args.command == 'start':
        if min(args.field, args.workers) < 1 or args.rosters < 4 or args.seed < 0:
            parser.error('positive field/workers, four rosters and nonnegative seed required')
        start(args)
    else:
        work(args.run.resolve())


if __name__ == '__main__':
    main()
