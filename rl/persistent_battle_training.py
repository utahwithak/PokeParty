#!/usr/bin/env python3
"""Persistent public battle learners; research promotion never controls survival."""

import argparse
from datetime import datetime, timezone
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
from coach_validation import assess_gate, evaluation_banks
from public_battle_ppo import KEYS, PPO, masked_probabilities
from selective_coach_training import paired_interval
from start_verified_training import digest, verify_frozen


PROFILES = [('steady', .90, .0001, .01), ('balanced', .75, .0002, .03), ('exploring', .60, .0003, .06)]


class Learner(PPO):
    def model(self):
        return dict(super().model(), rulesVersion=ci.RULES_VERSION, switchCooldownMilliseconds=45000,
                    teacherActions=True, note='Public coach hint available; learner chooses all actions, without overrides or caps.')


def initialize(model_path, examples, confidence, seed):
    model = json.loads(Path(model_path).read_text())
    ci.require_rules(model)
    agent = Learner(model['featureNames'], model['hidden'], seed=seed)
    for target, key in zip(agent.params, KEYS):
        target[:] = np.asarray(model[key])
    x, legal = examples
    logits = agent.forward(x)[2][:, :3]
    # Lower confidence opens actions that the deterministic imitation almost never samples.
    low, high = 1., 1000.
    for _ in range(60):
        temperature = (low + high) / 2
        maximum = masked_probabilities(logits / temperature, legal).max(axis=1).mean()
        if maximum > confidence:
            low = temperature
        else:
            high = temperature
    temperature = (low + high) / 2
    agent.params[4][:, :3] /= temperature
    agent.params[5][:3] /= temperature
    return agent, dict(temperature=temperature, meanMaximumProbability=float(
        masked_probabilities(agent.forward(x)[2][:, :3], legal).max(axis=1).mean()))


def training_games(teams, count, seed, population, archive):
    """Half scripted/coach, one quarter current peers, one quarter historical peers."""
    rng = random.Random(seed)
    result = []
    for block in range(count // 2):
        pair = rng.sample(teams, 2)
        game_seed = rng.randrange(1, 2**31)
        category = block % 4
        opponent = None
        style = ci.STYLES[(block // 4) % len(ci.STYLES)]
        if category == 2:
            opponent = rng.choice(population)
        elif category == 3:
            opponent = rng.choice(archive or population)
        for actor in [0, 1]:
            game = dict(teams=pair, actor=actor, seed=game_seed, style=style)
            if opponent:
                game['opponentPolicy'] = str(opponent)
            result.append(game)
    return result


def checkpoint_population(run, runner, banks, config, state, generation, log):
    screen_bank, confirmation_bank = evaluation_banks(banks['heldOut'], config['seed'])
    games = ci.field(screen_bank, config['screenField'], random.Random(config['seed'] + generation * 2))
    coach_path = run / 'coach.json'
    coach_scores = run / f'check-{generation:04d}-screen-coach.json'
    coach = runner.evaluate(games, coach_path, mode='sample', scores_path=coach_scores)
    report = dict(generation=generation, learners={}, nominated=None, accepted=False,
                  evaluation='Stochastic full policy on paired reproducible game seeds; coach baseline uses its own action directly.')
    passing = []
    for name, lineage in state['learners'].items():
        candidate = run / lineage['policy']
        scores = run / f'check-{generation:04d}-{name}-screen.json'
        result = runner.evaluate(games, candidate, mode='sample', scores_path=scores)
        assessment = assess_gate(result, coach, .005, .01, .01)
        report['learners'][name] = dict(policy=lineage['policy'], screen=result,
            coach=coach, assessment=assessment, paired=paired_interval(scores, coach_scores, config['seed'] + generation))
        log(f'generation {generation} {name}: screen vs coach {assessment["gain"]:+.4f}; learner continues regardless')
        if generation >= config['minimumGenerations'] and assessment['passed']:
            passing.append((assessment['gain'], name, candidate))
    # Nominate before opening the disjoint confirmation field. Never reset a learner after rejection.
    if passing:
        _, name, candidate = max(passing, key=lambda item: item[0])
        report['nominated'] = name
        ci.write_json(run / f'check-{generation:04d}-gate.json', report)
        games = ci.field(confirmation_bank, config['confirmField'], random.Random(config['seed'] + generation * 2 + 1))
        paths = [run / f'check-{generation:04d}-confirm-{label}.json' for label in ['candidate', 'coach']]
        result = runner.evaluate(games, candidate, mode='sample', scores_path=paths[0])
        coach = runner.evaluate(games, coach_path, mode='sample', scores_path=paths[1])
        assessment = assess_gate(result, coach, .005, .01, .01)
        interval = paired_interval(*paths, config['seed'] + generation)
        accepted = assessment['passed'] and interval['lower95'] > 0
        incumbent_assessment = None
        if accepted and state['champion'] != 'coach.json':
            incumbent = runner.evaluate(games, run / state['champion'], mode='sample')
            incumbent_assessment = assess_gate(result, incumbent, .005, .01, .01)
            accepted = incumbent_assessment['passed']
        report['confirmation'] = dict(candidate=result, coach=coach, assessment=assessment,
            paired=interval, incumbent=incumbent_assessment)
        report['accepted'] = accepted
        if accepted:
            state['champion'] = str(candidate.relative_to(run))
    ci.write_json(run / f'check-{generation:04d}-gate.json', report)
    return report


def advance(lineage, policy, optimizer, metrics):
    """Training progress commits independently of any evaluation decision."""
    return dict(lineage, policy=policy, optimizer=optimizer, policySHA256=digest(Path(policy)),
                optimizerSHA256=digest(Path(optimizer)), metrics=metrics)


def work(run):
    job_path = run / 'training.json'
    job = json.loads(job_path.read_text())
    state = json.loads((run / 'state.json').read_text())
    config = job['configuration']
    banks = json.loads((run / 'team_banks.json').read_text())
    runner = ci.Runner(run, config['workers'])
    log = ci.log_to(run)

    def save_job(status, phase):
        job.update(status=status, phase=phase, pid=os.getpid(), updatedAt=datetime.now(timezone.utc).isoformat())
        ci.write_json(job_path, job)

    try:
        verify_frozen(run, job)
        for generation in range(state['generation'] + 1, config['generations'] + 1):
            if (run / 'STOP').exists():
                break
            verify_frozen(run, job)
            if digest(run / 'team_banks.json') != job['teamBanksSHA256'] or digest(run / 'coach.json') != job['coachSHA256']:
                raise ValueError('frozen bank or coach changed')
            save_job('running', f'generation_{generation}_train')
            # Every learner uses the preceding committed population, never a partially updated peer.
            population = [run / value['policy'] for value in state['learners'].values()]
            archive = [run / path for path in state['archive'][-12:]]
            following = json.loads(json.dumps(state))
            for index, (name, lineage) in enumerate(state['learners'].items()):
                for key in ['policy', 'optimizer']:
                    if digest(run / lineage[key]) != lineage[key + 'SHA256']:
                        raise ValueError('committed learner or optimizer changed')
                save_job('running', f'generation_{generation}_{name}_collect')
                games = training_games(banks['training'], config['games'],
                    config['seed'] + generation * 100 + index, population, archive)
                episodes = runner.many(games, run / lineage['policy'], 'sample')
                learner = Learner.load(run / lineage['policy'], run / lineage['optimizer'])
                metrics = learner.update(episodes, epochs=3, lr=lineage['learningRate'], entropy=lineage['entropy'])
                folder = run / f'generation-{generation:04d}'
                folder.mkdir(exist_ok=True)
                policy, optimizer = folder / f'{name}.json', folder / f'{name}-optimizer.json'
                learner.save(policy, optimizer)
                updated = advance(lineage, policy, optimizer, metrics)
                updated.update(policy=str(policy.relative_to(run)), optimizer=str(optimizer.relative_to(run)))
                following['learners'][name] = updated
                # Outcomes and action counts diagnose collapse; no teacher actions are training targets.
                counts = {kind: [0, 0, 0] for kind in ci.KINDS}
                for episode in episodes:
                    for row in episode['transitions']:
                        counts[row['input']['kind']][row['a']] += 1
                ci.write_json(folder / f'{name}-training.json', dict(metrics=metrics, actions=counts,
                    behaviorPolicySHA256=lineage['policySHA256'],
                    games=[dict(**g, score=e['score']) for g, e in zip(games, episodes)]))
                log(f'generation {generation} {name}: {metrics["episodes"]} full-policy games, '
                    f'{metrics["decisions"]} decisions, reward {metrics["meanGameReward"]:+.3f}')
            if generation % config['checkpointEvery'] == 0 or generation == config['generations']:
                save_job('running', f'generation_{generation}_evaluate')
                result = checkpoint_population(run, runner, banks, config, following, generation, log)
                following['evaluations'].append(result)
                following['archive'].extend(v['policy'] for v in following['learners'].values())
            following['generation'] = generation
            ci.write_json(run / 'state.json', following)
            state = following
            save_job('running', f'generation_{generation}_committed')
        job.update(completedGenerations=state['generation'], retainedPolicy=state['champion'])
        save_job('stopped' if (run / 'STOP').exists() else 'complete', 'finished')
    except BaseException as error:
        job['error'] = f'{type(error).__name__}: {error}'
        save_job('failed', job.get('phase', 'startup'))
        traceback.print_exc()
        raise


def prepare(args):
    source, run = args.source.resolve(), args.output.resolve()
    source_job = json.loads((source / 'training.json').read_text())
    verify_frozen(source, source_job)
    source_state = json.loads((source / 'state.json').read_text())
    ci.require_rules(source_state)
    if digest(source / 'team_banks.json') != source_state['teamBanksSHA256']:
        raise ValueError('source roster banks changed')
    run.mkdir(parents=True, exist_ok=False)
    for folder in ['inputs', 'engine']:
        shutil.copytree(source / folder, run / folder)
    shutil.copy2(source / 'team_banks.json', run / 'team_banks.json')
    (run / 'source').mkdir()
    for name in ['persistent_battle_training.py', 'public_battle_ppo.py', 'coach_iteration.py',
                 'coach_validation.py', 'selective_coach_training.py', 'start_verified_training.py']:
        shutil.copy2(Path(__file__).parent / name, run / 'source' / name)
    shutil.copytree(source / 'source', run / 'native_provenance')
    baseline = source / 'round-000.json'
    model = json.loads(baseline.read_text())
    ci.require_rules(model)
    if model['featureNames'][-3:] != ['coach_action_0', 'coach_action_1', 'coach_action_2']:
        raise ValueError('requires public-coach feature schema')
    ci.write_json(run / 'coach.json', dict(model, decision='q-margin', margin=1e9, maximumOverrides=0))
    with np.load(source / 'coach_decisions.npz') as examples:
        take = np.arange(0, len(examples['x']), max(1, len(examples['x']) // 3000))
        initial_examples = examples['x'][take], examples['legal'][take]
    state = dict(generation=0, champion='coach.json', source=str(run), rulesVersion=ci.RULES_VERSION,
                 teamBanksSHA256=digest(run / 'team_banks.json'), learners={}, archive=[], evaluations=[])
    folder = run / 'initial'
    folder.mkdir()
    for index, (name, confidence, learning_rate, entropy) in enumerate(PROFILES):
        learner, diagnostic = initialize(baseline, initial_examples, confidence, args.seed + index)
        policy, optimizer = folder / f'{name}.json', folder / f'{name}-optimizer.json'
        learner.save(policy, optimizer)
        state['learners'][name] = dict(policy=str(policy.relative_to(run)), optimizer=str(optimizer.relative_to(run)),
            policySHA256=digest(policy), optimizerSHA256=digest(optimizer), learningRate=learning_rate,
            entropy=entropy, initialization=diagnostic)
    job = dict(status='prepared', phase='not_started', rulesVersion=ci.RULES_VERSION,
        createdAt=datetime.now(timezone.utc).isoformat(), deployment='unchanged', sourceRun=str(source),
        generatorSHA256=digest(run / 'engine/generate'), coachSHA256=digest(run / 'coach.json'),
        teamBanksSHA256=state['teamBanksSHA256'],
        inputSHA256={p.name: digest(p) for p in (run / 'inputs').iterdir() if p.is_file()},
        sourceSHA256={p.name: digest(p) for p in (run / 'source').iterdir() if p.is_file()},
        configuration=dict(generations=args.generations, games=args.games, workers=args.workers, seed=args.seed,
            checkpointEvery=args.checkpoint_every, minimumGenerations=args.minimum_generations,
            screenField=args.screen_field, confirmField=args.confirm_field),
        protocol='Three persistent stochastic PPO learners, full own-policy continuations, coach-initialized; '
            'mixed opponents and archived checkpoints; no reset or elimination after a failed gate.',
        limitations=['Coach hint remains a public feature, not a training target.',
            'Terminal-only credit assignment can remain noisy; additional time does not guarantee improvement.',
            'Historical research rosters and repeated gates require an untouched final test.',
            'Existing deterministic chance-buff/CMP and battle-clock approximations remain.'])
    ci.write_json(run / 'state.json', state)
    ci.write_json(run / 'training.json', job)
    print(json.dumps(dict(run=str(run), status='prepared', configuration=job['configuration']), indent=2))


def start(run):
    job = json.loads((run / 'training.json').read_text())
    if job['status'] not in ['prepared', 'stopped', 'failed']:
        raise ValueError('only prepared, stopped or failed jobs can start; completed budgets need a new experiment')
    if (run / 'STOP').exists():
        raise ValueError('STOP marker present; remove it only when intentionally resuming')
    verify_frozen(run, job)
    # Claim the run before spawning, so repeated starts cannot create two workers.
    lock = run / 'worker.lock'
    with lock.open('x') as stream:
        stream.write('worker claimed\n')
    environment = dict(os.environ, VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1', OMP_NUM_THREADS='1')
    try:
        with (run / 'training.log').open('ab') as stream:
            process = subprocess.Popen([sys.executable, str(run / 'source/persistent_battle_training.py'), '_work', str(run)],
                cwd=run, env=environment, stdin=subprocess.DEVNULL, stdout=stream,
                stderr=subprocess.STDOUT, start_new_session=True)
        (run / 'worker.pid').write_text(str(process.pid) + '\n')
    except BaseException:
        lock.unlink(missing_ok=True)
        raise
    print(json.dumps(dict(run=str(run), pid=process.pid)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('prepare')
    p.add_argument('--source', required=True, type=Path)
    p.add_argument('--output', required=True, type=Path)
    p.add_argument('--generations', type=int, default=40)
    p.add_argument('--games', type=int, default=1024, help='full games per learner per generation')
    p.add_argument('--workers', type=int, default=4)
    p.add_argument('--seed', type=int, default=8000101)
    p.add_argument('--checkpoint-every', type=int, default=5)
    p.add_argument('--minimum-generations', type=int, default=10)
    p.add_argument('--screen-field', type=int, default=100)
    p.add_argument('--confirm-field', type=int, default=200)
    for name in ['start', '_work']:
        p = sub.add_parser(name)
        p.add_argument('run', type=Path)
    args = parser.parse_args()
    if args.command == 'prepare':
        if min(args.generations, args.games, args.workers, args.checkpoint_every,
               args.minimum_generations, args.screen_field, args.confirm_field) < 1 or args.games % 2 or args.seed < 0:
            parser.error('positive counts, even games and nonnegative seed required')
        prepare(args)
    elif args.command == 'start':
        start(args.run.resolve())
    else:
        run = args.run.resolve()
        try:
            work(run)
        finally:
            (run / 'worker.lock').unlink(missing_ok=True)


if __name__ == '__main__':
    main()
