#!/usr/bin/env python3
"""Start a bounded, detached training job using frozen corrected-rule artifacts."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import traceback
from types import SimpleNamespace

import numpy as np

import coach_iteration as trainer


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_frozen(run, job):
    for directory, key in [('inputs', 'inputSHA256'), ('source', 'sourceSHA256')]:
        for name, expected in job[key].items():
            if digest(run / directory / name) != expected:
                raise ValueError(f'frozen {directory} changed: {name}')
    if digest(run / 'engine/generate') != job['generatorSHA256']:
        raise ValueError('frozen generator changed')
    trainer.require_rules(job)


def work(run):
    job_path = run / 'training.json'
    job = json.loads(job_path.read_text())

    def save(status, phase):
        job.update(status=status, phase=phase, pid=os.getpid(), updatedAt=datetime.now(timezone.utc).isoformat())
        trainer.write_json(job_path, job)

    try:
        verify_frozen(run, job)
        config = job['configuration']
        save('running', 'clone')
        trainer.clone(SimpleNamespace(run=run, source=run / 'league', games=config['cloneGames'],
            field=config['field'], hidden=64, epochs=20, seed=config['seed'], workers=config['workers']))
        if (run / 'STOP').exists():
            save('stopped', 'after_clone')
            return
        verify_frozen(run, job)
        save('running', 'policy_iteration')
        trainer.iterate(SimpleNamespace(run=run, rounds=config['rounds'], games=config['games'],
            branches=config['branches'], field=config['field'], workers=config['workers'],
            epochs=20, q_epochs=20, q_hidden=128, lr=.001, decay=.7, margin=.03,
            min_gain=.005, style_slack=.01, coach_slack=.01))
        state = json.loads((run / 'state.json').read_text())
        job.update(completedRounds=state['round'], retainedPolicy=state['champion'])
        save('stopped' if (run / 'STOP').exists() else 'complete', 'finished')
    except BaseException as error:
        job['error'] = f'{type(error).__name__}: {error}'
        save('stopped' if isinstance(error, KeyboardInterrupt) else 'failed', job.get('phase', 'startup'))
        traceback.print_exc()
        raise


def start(args):
    run, source = args.output.resolve(), args.source.resolve()
    source_state = json.loads((source / 'state.json').read_text())
    training, held = trainer.load_banks(Path(source_state['source']))
    run.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', run / 'inputs')
    (run / 'league').mkdir()
    trainer.write_json(run / 'league/league.json', dict(trainingTeams=training, seenTeams=training + held))
    (run / 'engine').mkdir()
    generator = run / 'engine/generate'
    shutil.copy2(args.generator, generator)
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', run / 'engine/PokePartyCore_BattleCore.bundle')
    (run / 'source').mkdir()
    for name in ['coach_iteration.py', 'coach_validation.py', 'start_verified_training.py']:
        shutil.copy2(Path(__file__).parent / name, run / 'source' / name)
    # Keep the source for the changed mechanics alongside the executable, without
    # depending on the working tree once the job starts.
    project = Path(__file__).resolve().parents[1]
    native_sources = ['Core/Sources/BattleCore/BattleRules.swift', 'Core/Sources/BattleCore/Battle.swift',
                      'Core/Sources/BattleCore/ThreeVThreeBattle.swift', 'rl/PublicBattleAgent.swift',
                      'rl/BeliefSwitchLab.swift', 'rl/PublicChampionPilot.swift']
    for path in native_sources:
        shutil.copy2(project / path, run / 'source' / Path(path).name)
    command = list(map(str, [generator, run / 'inputs', 150, run / 'inputs', '--battle-agent', '--agent-schema',
                            '--agent-hints', '--out', run / 'schema.json']))
    subprocess.run(command, cwd=run, check=True, capture_output=True)
    schema = json.loads((run / 'schema.json').read_text())
    trainer.require_rules(schema)
    if schema['switchCooldownMilliseconds'] != 45000:
        raise ValueError('generator uses an incompatible switch timer')
    job = dict(status='prepared', phase='startup', rulesVersion=trainer.RULES_VERSION,
               createdAt=datetime.now(timezone.utc).isoformat(), deployment='unchanged',
               sourceRun=str(source), sourceStateSHA256=digest(source / 'state.json'),
               python=sys.version, numpy=np.__version__, generatorSHA256=digest(generator),
               inputSHA256={p.name: digest(p) for p in (run / 'inputs').iterdir() if p.is_file()},
               sourceSHA256={p.name: digest(p) for p in (run / 'source').iterdir() if p.is_file()},
               configuration=dict(cloneGames=args.clone_games, rounds=args.rounds, games=args.games,
                                  branches=args.branches, field=args.field, seed=args.seed, workers=args.workers),
               labelSource='exact counterfactual replay outcomes for all decision kinds',
               rules='Fresh coach clone and labels; stable whole-game splits; roster-disjoint screen/confirmation.',
               limitations=['Historical teacher weights are initialization, not evidence of optimal play.',
                            'Chance buffs and equal-Attack CMP remain deterministic approximations.',
                            'The 240-second battle-clock convention still needs independent live-game calibration.',
                            'Research acceptance never deploys a model to the app.'])
    trainer.write_json(run / 'training.json', job)
    environment = dict(os.environ, VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1', OMP_NUM_THREADS='1')
    with (run / 'training.log').open('ab') as stream:
        process = subprocess.Popen([sys.executable, str(run / 'source/start_verified_training.py'), '_work', str(run)],
            cwd=run, env=environment, stdout=stream, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
            start_new_session=True)
    (run / 'worker.pid').write_text(str(process.pid) + '\n')
    print(json.dumps(dict(run=str(run), pid=process.pid, rulesVersion=trainer.RULES_VERSION), indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('start')
    p.add_argument('--source', required=True, type=Path)
    p.add_argument('--generator', required=True, type=Path)
    p.add_argument('--output', required=True, type=Path)
    p.add_argument('--clone-games', type=int, default=1000)
    p.add_argument('--rounds', type=int, default=3)
    p.add_argument('--games', type=int, default=2000)
    p.add_argument('--branches', type=int, default=8)
    p.add_argument('--field', type=int, default=60)
    p.add_argument('--seed', type=int, default=5000001)
    p.add_argument('--workers', type=int, default=4)
    w = sub.add_parser('_work')
    w.add_argument('run', type=Path)
    s = sub.add_parser('status')
    s.add_argument('run', type=Path)
    args = parser.parse_args()
    if args.command == 'start':
        if min(args.clone_games, args.rounds, args.games, args.branches, args.field, args.workers) < 1:
            parser.error('all counts must be positive')
        start(args)
    elif args.command == '_work':
        work(args.run.resolve())
    else:
        report = json.loads((args.run / 'training.json').read_text())
        pid_path = args.run / 'worker.pid'
        if not pid_path.exists():
            report['processAlive'] = False
            report['processCheck'] = 'not started'
        else:
            pid = int(pid_path.read_text())
            try:
                os.kill(pid, 0)
                report['processAlive'] = True
            except ProcessLookupError:
                report['processAlive'] = False
            except PermissionError:
                # The IDE sandbox can deny inspection of our detached worker.
                report['processAlive'] = None
                report['processCheck'] = 'permission denied; inspect progress timestamps'
        progress = args.run / 'progress.json'
        if progress.exists():
            report['progress'] = json.loads(progress.read_text())
        print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
