#!/usr/bin/env python3
"""Compare frozen sampled policies on consumed greedy-screen cases. No training.

This diagnoses an objective/evaluation mismatch; it cannot qualify a checkpoint
or replace fresh confirmation. Both policies use common random seeds per case.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import threading

from train_battler import ROOT, digest


def replay_command(command, generator, inputs, teams, policy, output, seed, greedy):
    argv = list(map(str, command))
    argv[0], argv[1], argv[3] = str(generator), str(inputs), str(inputs)
    argv = [v for v in argv if v not in ['--agent-evaluate', '--agent-collect']]
    for flag, value in [('--teams', teams), ('--agent-policy', policy), ('--out', output), ('--agent-seed', seed)]:
        argv[argv.index(flag) + 1] = str(value)
    if greedy:
        argv.append('--agent-evaluate')
    return argv


def summarize(rows):
    if not rows or any(r[k] not in [0, .5, 1] for r in rows for k in ['candidate', 'champion']):
        raise ValueError('complete finite terminal scores required')
    def score(group):
        return dict(comparisons=len(group), candidateScore=sum(r['candidate'] for r in group) / len(group),
                    championScore=sum(r['champion'] for r in group) / len(group),
                    difference=sum(r['candidate'] - r['champion'] for r in group) / len(group))
    return dict(**score(rows), byStyle={s: score([r for r in rows if r['style'] == s]) for s in sorted({r['style'] for r in rows})},
                byField={str(s): score([r for r in rows if r['field'] == s]) for s in sorted({r['field'] for r in rows})},
                byReplicate={str(s): score([r for r in rows if r['replicate'] == s]) for s in sorted({r['replicate'] for r in rows})})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('league', type=Path)
    parser.add_argument('--round', type=int, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--replicates', type=int, default=4)
    parser.add_argument('--workers', type=int, default=1)
    parser.add_argument('--seed', type=int, default=3000001)
    args = parser.parse_args()
    if not 1 <= args.replicates <= 16 or not 1 <= args.workers <= 2 or args.seed < 0:
        parser.error('invalid bounded diagnostic configuration')
    league = args.league.resolve()
    original = json.loads((league / 'league.json').read_text())
    completed = next(r for r in original['rounds'] if r['round'] == args.round)
    folder = league / f'round-{args.round:03d}' / 'screen'
    metadata = sorted(folder.glob('field-*/*/candidate.command.json'))
    if len(metadata) != completed['screen']['games'] or any(digest(league / 'inputs' / n) != sha for n, sha in original['inputSHA256'].items()):
        raise ValueError('completed screen and intact frozen inputs required')
    if digest(league / 'engine/generate') != original['generatorSHA256']:
        raise ValueError('captured native engine changed')
    if digest(league / completed['policy']) != completed['policySHA256']:
        raise ValueError('completed checkpoint changed')
    cases = []
    for path in metadata:
        pair = {}
        for name in ['candidate', 'champion']:
            meta = json.loads(path.with_name(name + '.command.json').read_text())
            if meta['request']['generator'] != original['generatorSHA256']:
                raise ValueError('screen used a different native engine')
            command = meta['request']['argv']
            for dependency, sha in meta['request']['dependencies'].items():
                if digest(Path(dependency)) != sha:
                    raise ValueError('archived command dependency changed')
            outcome = path.with_name(name + '.json')
            if digest(outcome) != meta['outputSHA256']:
                raise ValueError('archived screen output changed')
            pair[name] = dict(command=command, score=json.loads(outcome.read_text())['score'])
        cases.append(dict(field=int(path.parent.parent.name.removeprefix('field-')),
                          style=pair['candidate']['command'][pair['candidate']['command'].index('--agent-opponent') + 1], **pair))
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(league / 'inputs', output / 'inputs')
    shutil.copytree(league / 'engine', output / 'engine')
    (output / 'source').mkdir()
    for name in ['evaluate_sampled_agent.py', 'train_battler.py']:
        shutil.copy2(ROOT / 'rl' / name, output / 'source' / name)
    for name in ['candidate', 'champion']:
        source = Path(cases[0][name]['command'][cases[0][name]['command'].index('--agent-policy') + 1])
        if any(c[name]['command'][c[name]['command'].index('--agent-policy') + 1] != str(source) for c in cases):
            raise ValueError('screen used multiple policies in one arm')
        shutil.copy2(source, output / (name + '.json'))
    manifest = dict(status='running', sourceRound=args.round, configuration=dict(replicates=args.replicates, seed=args.seed),
                    sourceScreenSHA256=digest(folder / 'summary.json'), generatorSHA256=digest(output / 'engine/generate'),
                    inputSHA256=original['inputSHA256'], policySHA256={n: digest(output / (n + '.json')) for n in ['candidate', 'champion']},
                    sourceSHA256={p.name: digest(p) for p in (output / 'source').iterdir()},
                    completedCases=0, deployment='unchanged',
                    interpretation='Consumed-roster sampling diagnostic; no parameter update, checkpoint selection or generalization claim.')
    rows, controls = [], []
    lock = threading.Lock()

    def save():
        (output / 'paired-outcomes.json').write_text(json.dumps(rows) + '\n')
        pending = output / 'sampling.json.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(output / 'sampling.json')

    def episode(case, index, name, replicate, greedy):
        directory = output / f'case-{index:03d}'
        directory.mkdir(exist_ok=True)
        teams = directory / 'teams.json'
        command = case[name]['command']
        if not teams.exists():
            shutil.copy2(command[command.index('--teams') + 1], teams)
        path = directory / f'{name}-{replicate}.json'
        seed = args.seed + index * args.replicates + max(0, replicate)
        argv = replay_command(command, output / 'engine/generate', output / 'inputs', teams,
                              output / (name + '.json'), path, seed, greedy)
        with lock:
            with (output / 'commands.jsonl').open('a') as stream:
                stream.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with path.with_suffix('.log').open('w') as stream:
            subprocess.run(argv, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True,
                           env=dict(os.environ, RL_WORKERS='1', OPENBLAS_NUM_THREADS='1', VECLIB_MAXIMUM_THREADS='1'))
        return json.loads(path.read_text())['score']

    def compare(item):
        index, case = item
        control = {n: episode(case, index, n, -1, True) for n in ['candidate', 'champion']}
        if any(control[n] != case[n]['score'] for n in control):
            raise ValueError('greedy replay failed to reproduce archived screen')
        sampled = []
        for replicate in range(args.replicates):
            sampled.append(dict(case=index, field=case['field'], style=case['style'], replicate=replicate,
                                **{n: episode(case, index, n, replicate, False) for n in ['candidate', 'champion']}))
        return control, sampled

    try:
        save()
        with ThreadPoolExecutor(max_workers=args.workers) as workers:
            for control, sampled in workers.map(compare, enumerate(cases)):
                controls.append(control)
                rows.extend(sampled)
                manifest['completedCases'] = len(controls)
                if len(controls) % 16 == 0:
                    save()
                    print(f'Sampling diagnostic: {len(controls)}/{len(cases)} cases', flush=True)
        if digest(output / 'engine/generate') != manifest['generatorSHA256'] or any(
                digest(output / (n + '.json')) != sha for n, sha in manifest['policySHA256'].items()):
            raise ValueError('frozen diagnostic engine or policy changed')
        if any(digest(output / 'inputs' / n) != sha for n, sha in manifest['inputSHA256'].items()):
            raise ValueError('frozen diagnostic inputs changed')
        manifest.update(status='complete', greedyReplayVerified=len(controls), sampled=summarize(rows),
                        greedy=dict(candidateScore=sum(c['candidate'] for c in controls) / len(controls),
                                    championScore=sum(c['champion'] for c in controls) / len(controls)))
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
