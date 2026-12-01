#!/usr/bin/env python3
"""Persistent hint/state-only learners comparing PPO with paired action credit."""

import argparse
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
from coach_validation import assess_gate, evaluation_banks, grouped_holdout
from paired_action_credit import ResearchAgent, paired_update
from public_battle_ppo import KEYS
from selective_coach_training import paired_interval
from start_verified_training import digest, verify_frozen


class CreditRunner(ci.Runner):
    def __init__(self, run, workers, config):
        super().__init__(run, workers)
        self.config = config

    def one(self, game, policy, mode, branches=0):
        policy = Path(policy).resolve()
        model = json.loads(policy.read_text())
        ci.require_rules(model)
        hinted = model['featureNames'][-3:] == ['coach_action_0', 'coach_action_1', 'coach_action_2']
        key = hashlib.sha256(json.dumps([game, digest(policy), mode, self.config], sort_keys=True).encode()).hexdigest()[:24]
        folder = self.scratch / key
        folder.mkdir(exist_ok=True)
        out = folder / 'out.json'
        if not out.exists():
            ci.write_json(folder / 'teams.json', game['teams'])
            command = list(map(str, [self.generator, self.inputs, 150, self.inputs, '--battle-agent', '--belief-champion',
                '--teams', folder / 'teams.json', '--seat', 0, '--agent-actor', game['actor'],
                '--agent-policy', policy, '--agent-seed', game['seed'], '--agent-opponent', game['style'], '--out', out]))
            if hinted:
                command += ['--agent-hints']
            command += {'sample': [], 'coach': ['--agent-coach'], 'greedy': ['--agent-evaluate'],
                'paired': ['--agent-stochastic-branch', str(self.config['branches']),
                           '--agent-replay-continuations', str(self.config['continuations'])]}[mode]
            subprocess.run(command, cwd=self.run, check=True, capture_output=True)
        result = json.loads(out.read_text())
        ci.require_rules(result)
        if result['featureNames'] != model['featureNames']:
            raise ValueError('native/model feature schema mismatch')
        if mode == 'paired' and (not result.get('stochastic') or result.get('continuations') != self.config['continuations']
                                 or result['prefixMismatches']):
            raise ValueError('invalid stochastic replay controls or continuations')
        out.unlink()
        (folder / 'teams.json').unlink(missing_ok=True)
        folder.rmdir()
        return result


def save_labels(path, packets, behavior_hash):
    rows = [(game, row) for game, packet in enumerate(packets) for row in packet['labels']]
    legal = np.zeros((len(rows), 3), bool)
    q = np.full((len(rows), 3), np.nan)
    for index, (_, row) in enumerate(rows):
        legal[index, row['legal']] = True
        q[index, row['legal']] = [row['q'][action] for action in row['legal']]
    np.savez_compressed(path, x=np.asarray([r['x'] for _, r in rows]), legal=legal, q=q,
        kinds=np.asarray([r['kind'] for _, r in rows]), game=np.asarray([g for g, _ in rows]),
        behaviorSHA256=np.asarray(behavior_hash))


def evaluate_checkpoint(run, runner, banks, state, config, generation, log):
    screen, confirm = evaluation_banks(banks['heldOut'], config['seed'])
    games = ci.field(screen, config['screenField'], random.Random(config['seed'] + generation*2))
    coach_scores = run / f'check-{generation:04d}-coach.json'
    coach = runner.evaluate(games, run / 'reference-hint.json', mode='coach', scores_path=coach_scores)
    report = dict(generation=generation, learners={}, selected=None, accepted=False)
    passed = []
    for name, learner in state['learners'].items():
        path = run / f'check-{generation:04d}-{name}.json'
        candidate = runner.evaluate(games, run / learner['policy'], mode='sample', scores_path=path)
        assessment = assess_gate(candidate, coach, .005, .01, .01)
        report['learners'][name] = dict(policy=learner['policy'], candidate=candidate, coach=coach,
            assessment=assessment, paired=paired_interval(path, coach_scores, config['seed']))
        log(f'generation {generation} {name}: paired screen gain {assessment["gain"]:+.4f}; learner continues')
        if assessment['passed']:
            passed.append((assessment['gain'], name))
    if passed:
        _, name = max(passed)
        report['selected'] = name
        ci.write_json(run / f'check-{generation:04d}-gate.json', report)
        games = ci.field(confirm, config['confirmField'], random.Random(config['seed']+generation*2+1))
        paths = [run / f'check-{generation:04d}-confirm-{label}.json' for label in ['candidate', 'coach']]
        candidate = runner.evaluate(games, run / state['learners'][name]['policy'], mode='sample', scores_path=paths[0])
        coach = runner.evaluate(games, run / 'reference-hint.json', mode='coach', scores_path=paths[1])
        assessment = assess_gate(candidate, coach, .005, .01, .01)
        interval = paired_interval(*paths, config['seed'])
        head_to_head = candidate['champion'] >= .51
        accepted = assessment['passed'] and interval['lower95'] > 0 and head_to_head
        incumbent_assessment = None
        if accepted and state['champion'] != 'coach':
            incumbent = runner.evaluate(games, run / state['champion'], mode='sample')
            incumbent_assessment = assess_gate(candidate, incumbent, .005, .01, .01)
            accepted = incumbent_assessment['passed']
        report['confirmation'] = dict(candidate=candidate, coach=coach, assessment=assessment,
            paired=interval, incumbent=incumbent_assessment, headToHeadAtLeast51=head_to_head)
        report['accepted'] = accepted
        if accepted:
            state['champion'] = state['learners'][name]['policy']
    ci.write_json(run / f'check-{generation:04d}-gate.json', report)
    return report


def work(run):
    job = json.loads((run / 'training.json').read_text())
    state = json.loads((run / 'state.json').read_text())
    config = job['configuration']
    banks = json.loads((run / 'team_banks.json').read_text())
    runner = CreditRunner(run, config['workers'], config)
    log = ci.log_to(run)

    def save(status, phase):
        job.update(status=status, phase=phase, pid=os.getpid(), updatedAt=datetime.now(timezone.utc).isoformat())
        ci.write_json(run / 'training.json', job)

    try:
        verify_frozen(run, job)
        for generation in range(state['generation']+1, config['generations']+1):
            if (run / 'STOP').exists():
                break
            verify_frozen(run, job)
            for name, expected in job['artifactSHA256'].items():
                if digest(run / name) != expected:
                    raise ValueError('frozen initialization or roster artifact changed')
            following = json.loads(json.dumps(state))
            folder = run / f'generation-{generation:04d}'
            folder.mkdir(exist_ok=True)
            for name, lineage in state['learners'].items():
                save('running', f'generation_{generation}_{name}_collect')
                for key in ['policy', 'optimizer']:
                    if digest(run / lineage[key]) != lineage[key+'SHA256']:
                        raise ValueError('committed policy/optimizer changed')
                size = config['pairedGames'] if lineage['method'] == 'paired' else config['ppoGames']
                # Same first matchup blocks across methods; paired rollouts cost more per base game.
                games = ci.field(banks['training'], size//8, random.Random(config['seed']+generation))
                packets = runner.many(games, run / lineage['policy'], 'paired' if lineage['method']=='paired' else 'sample')
                verify_frozen(run, job)
                for key in ['policy', 'optimizer']:
                    if digest(run / lineage[key]) != lineage[key+'SHA256']:
                        raise ValueError('collecting policy or optimizer changed during collection')
                learner = ResearchAgent.load(run / lineage['policy'], run / lineage['optimizer'])
                save('running', f'generation_{generation}_{name}_update')
                if lineage['method'] == 'paired':
                    save_labels(folder / f'{name}-labels.npz', packets, lineage['policySHA256'])
                    metrics = paired_update(learner, packets, epochs=3, lr=.0001, entropy=.01)
                else:
                    metrics = learner.update(packets, epochs=3, lr=.0001, entropy=.01)
                policy, optimizer = folder / f'{name}.json', folder / f'{name}-optimizer.json'
                learner.save(policy, optimizer)
                following['learners'][name].update(policy=str(policy.relative_to(run)), optimizer=str(optimizer.relative_to(run)),
                    policySHA256=digest(policy), optimizerSHA256=digest(optimizer), metrics=metrics)
                ci.write_json(folder / f'{name}-training.json', dict(metrics=metrics, behaviorPolicySHA256=lineage['policySHA256'],
                    games=[dict(**g, score=p['score']) for g,p in zip(games,packets)],
                    method=lineage['method'], hints=lineage['hints']))
                log(f'generation {generation} {name}: {size} base games, {metrics["decisions"]} decisions, {metrics["updates"]} updates')
            if generation % config['checkpointEvery'] == 0 or generation == config['generations']:
                save('running', f'generation_{generation}_evaluate')
                following['evaluations'].append(evaluate_checkpoint(run, runner, banks, following, config, generation, log))
            following['generation'] = generation
            ci.write_json(run / 'state.json', following)
            state = following
            save('running', f'generation_{generation}_committed')
        job.update(completedGenerations=state['generation'], retainedPolicy=state['champion'])
        save('stopped' if (run / 'STOP').exists() else 'complete', 'finished')
    except BaseException as error:
        job['error'] = f'{type(error).__name__}: {error}'
        save('failed', job.get('phase','startup'))
        traceback.print_exc()
        raise


def warm_state_agent(source, run, seed, epochs):
    job = json.loads((source / 'training.json').read_text())
    coach_source = Path(job['sourceRun'])
    data_path = coach_source / 'coach_decisions.npz'
    shutil.copy2(data_path, run / 'warmstart.npz')
    model = ci.Net.load(source / 'generation-0040/steady.json')
    net = ci.Net(model.names[:-3], hidden=model.hidden, seed=seed)
    with np.load(run / 'warmstart.npz') as data:
        held = grouped_holdout(data['game'], json.loads((coach_source/'state.json').read_text())['seed'])
        net.p = [p.copy() for p in model.p]
        net.p[0] = model.p[0][:-3].copy()
        net.p[1] += data['x'][~held,-3:].mean(axis=0) @ model.p[0][-3:]
        net.m = [np.zeros_like(p) for p in net.p]
        net.v = [np.zeros_like(p) for p in net.p]
        x = data['x'][:,:-3]
        weight = np.ones(len(x))
        for kind in ci.KINDS:
            selected = data['kinds']==kind
            weight[selected] = len(x)/(3*max(selected.sum(),1))
        net.fit(x[~held],data['legal'][~held],data['actions'][~held],weight[~held],
                value=data['value'][~held],epochs=epochs,lr=.001,seed=seed)
        diagnostic = ci.agreement(net,x[held],data['legal'][held],data['actions'][held],data['kinds'][held])
    agent = ResearchAgent(net.names, net.hidden, seed=seed)
    for target,value in zip(agent.params,net.p):
        target[:]=value
    ci.write_json(run / 'warmstart-report.json', dict(heldOutGameAgreement=diagnostic,
        sourceDatasetSHA256=digest(run/'warmstart.npz'),epochs=epochs,
        initialization='Generation-40 weights projected to state features, then teacher-action warm start without hint inputs; fresh optimizer required by changed input shape.'))
    return agent


def prepare(args):
    source,run=args.source.resolve(),args.output.resolve()
    source_job=json.loads((source/'training.json').read_text())
    verify_frozen(source,source_job)
    source_state=json.loads((source/'state.json').read_text())
    if source_job['status']!='complete' or source_state['generation']!=40:
        raise ValueError('requires completed generation-40 source')
    for key in ['policy','optimizer']:
        lineage=source_state['learners']['steady']
        if digest(source/lineage[key])!=lineage[key+'SHA256']:
            raise ValueError('generation-40 source policy or optimizer changed')
    run.mkdir(parents=True,exist_ok=False)
    shutil.copytree(source/'inputs',run/'inputs')
    (run/'engine').mkdir()
    shutil.copy2(args.generator,run/'engine/generate')
    shutil.copytree(args.generator.parent/'PokePartyCore_BattleCore.bundle',run/'engine/PokePartyCore_BattleCore.bundle')
    shutil.copy2(source/'team_banks.json',run/'team_banks.json')
    if digest(run/'team_banks.json')!=source_job['teamBanksSHA256']:
        raise ValueError('source roster bank changed')
    (run/'source').mkdir()
    for name in ['credit_assignment_training.py','paired_action_credit.py','public_battle_ppo.py','coach_iteration.py',
                 'coach_validation.py','selective_coach_training.py','start_verified_training.py','PublicBattleAgent.swift','main.swift']:
        shutil.copy2(Path(__file__).parent/name,run/'source'/name)
    state_agent=warm_state_agent(source,run,args.seed,args.warm_epochs)
    hint_agent=ResearchAgent.load(source/'generation-0040/steady.json',source/'generation-0040/steady-optimizer.json')
    (run/'initial').mkdir()
    state=dict(generation=0,champion='coach',rulesVersion=ci.RULES_VERSION,learners={},evaluations=[])
    for family,agent in [('hint',hint_agent),('state',state_agent)]:
        for method in ['ppo','paired']:
            name=f'{family}-{method}'
            policy,optimizer=run/'initial'/f'{name}.json',run/'initial'/f'{name}-optimizer.json'
            agent.save(policy,optimizer)
            state['learners'][name]=dict(policy=str(policy.relative_to(run)),optimizer=str(optimizer.relative_to(run)),
                policySHA256=digest(policy),optimizerSHA256=digest(optimizer),method=method,hints=family=='hint')
        ci.write_json(run/f'reference-{family}.json',agent.model())
        command=[str(run/'engine/generate'),str(run/'inputs'),'150',str(run/'inputs'),'--battle-agent','--agent-schema','--out',str(run/f'schema-{family}.json')]
        if family=='hint':command+=['--agent-hints']
        subprocess.run(command,cwd=run,check=True,capture_output=True)
        schema=json.loads((run/f'schema-{family}.json').read_text());ci.require_rules(schema)
        if schema['featureNames']!=agent.names or schema['switchCooldownMilliseconds']!=45000:
            raise ValueError('native feature or rule schema mismatch')
    artifacts=['team_banks.json','warmstart.npz','reference-hint.json','reference-state.json']
    artifacts += [str(p.relative_to(run)) for p in (run/'initial').iterdir()]
    job=dict(status='prepared',phase='not_started',rulesVersion=ci.RULES_VERSION,sourceRun=str(source),
        createdAt=datetime.now(timezone.utc).isoformat(),deployment='unchanged',
        generatorSHA256=digest(run/'engine/generate'),
        sourcePolicySHA256=digest(source/'generation-0040/steady.json'),
        sourceOptimizerSHA256=digest(source/'generation-0040/steady-optimizer.json'),
        inputSHA256={p.name:digest(p) for p in (run/'inputs').iterdir() if p.is_file()},
        sourceSHA256={p.name:digest(p) for p in (run/'source').iterdir() if p.is_file()},
        artifactSHA256={name:digest(run/name) for name in artifacts},
        configuration=dict(generations=args.generations,ppoGames=args.ppo_games,pairedGames=args.paired_games,
            branches=args.branches,continuations=args.continuations,workers=args.workers,seed=args.seed,
            checkpointEvery=args.checkpoint_every,screenField=args.screen_field,confirmField=args.confirm_field),
        protocol='Hint/no-hint × PPO/paired-credit, persistent lineages, matched own-policy continuations, no resets after rejected gates.',
        limitations=['Paired value estimates use a small number of own-action continuation seeds; opponent style and simulator state remain fixed within each root.',
            'The paired method uses more simulated continuations per base game than the PPO control.',
            'State-only input shape requires a new optimizer and supervised warm start; it is not an exact continuation of the old optimizer.',
            'Research roster banks are selection data; reserve new external rosters after tuning.',
            'Simulator/live-tracking differences and existing rule approximations remain.'])
    ci.write_json(run/'state.json',state);ci.write_json(run/'training.json',job)
    print(json.dumps(dict(run=str(run),status='prepared',configuration=job['configuration']),indent=2))


def start(run):
    job=json.loads((run/'training.json').read_text())
    if job['status'] not in ['prepared','stopped','failed'] or (run/'STOP').exists():
        raise ValueError('requires a prepared/stopped/failed run without a STOP marker')
    verify_frozen(run,job)
    lock=run/'worker.lock'
    with lock.open('x') as stream:stream.write('claimed\n')
    try:
        with (run/'training.log').open('ab') as stream:
            process=subprocess.Popen([sys.executable,str(run/'source/credit_assignment_training.py'),'_work',str(run)],cwd=run,
                env=dict(os.environ,VECLIB_MAXIMUM_THREADS='1',OPENBLAS_NUM_THREADS='1',OMP_NUM_THREADS='1'),
                stdout=stream,stderr=subprocess.STDOUT,stdin=subprocess.DEVNULL,start_new_session=True)
        (run/'worker.pid').write_text(str(process.pid)+'\n')
    except BaseException:
        lock.unlink(missing_ok=True);raise
    print(json.dumps(dict(run=str(run),pid=process.pid)))


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    sub=parser.add_subparsers(dest='command',required=True)
    p=sub.add_parser('prepare')
    p.add_argument('--source',type=Path,required=True);p.add_argument('--generator',type=Path,required=True)
    p.add_argument('--output',type=Path,required=True)
    for name,value in [('generations',40),('ppo-games',1024),('paired-games',256),('branches',6),('continuations',3),
                       ('workers',4),('seed',10000101),('checkpoint-every',5),('screen-field',100),('confirm-field',200),('warm-epochs',40)]:
        p.add_argument('--'+name,type=int,default=value)
    for name in ['start','_work']:
        p=sub.add_parser(name);p.add_argument('run',type=Path)
    args=parser.parse_args()
    if args.command=='prepare':
        counts=[args.generations,args.ppo_games,args.paired_games,args.branches,args.workers,args.checkpoint_every,
                args.screen_field,args.confirm_field,args.warm_epochs]
        if min(counts)<1 or args.ppo_games%8 or args.paired_games%8 or not 2<=args.continuations<=16 or args.seed<0:
            parser.error('positive counts, game counts divisible by eight, 2–16 continuations and nonnegative seed required')
        prepare(args)
    elif args.command=='start':start(args.run.resolve())
    else:
        run=args.run.resolve()
        try:work(run)
        finally:(run/'worker.lock').unlink(missing_ok=True)


if __name__=='__main__':main()
