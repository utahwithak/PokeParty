#!/usr/bin/env python3
"""Compare generated throw values with exact replays and capped policy changes.

Exploratory only: never trains or promotes a policy. All output, including the
frozen native executable and inputs, lives in a new audit directory.
"""

import argparse
import concurrent.futures as cf
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import subprocess

import numpy as np

from coach_iteration import GENERATOR, Net, field, load_banks, write_json


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def compare_labels(exact, worlds, net, margin):
    if exact['prefixMismatches'] or worlds['prefixMismatches']:
        raise ValueError('replay prefix mismatch; cannot compare counterfactual outcomes')
    if exact['score'] != worlds['score'] or exact['featureNames'] != worlds['featureNames']:
        raise ValueError('baseline or feature schema changed between exact and world runs')
    if exact['featureNames'] != net.names or len(exact['labels']) != len(worlds['labels']):
        raise ValueError('missing paired labels or incompatible policy features')
    rows = []
    for actual, sampled in zip(exact['labels'], worlds['labels']):
        if any(actual[k] != sampled[k] for k in ['x', 'kind', 'legal', 'base', 'clock']):
            raise ValueError('world and exact labels describe different decisions')
        if actual['kind'] != 'throw':
            raise ValueError('throw audit received another decision kind')
        logits = net.forward(np.asarray([actual['x']], dtype=float))[2][0, :3]
        if not np.isfinite(logits).all():
            raise ValueError('nonfinite predictions')
        legal, base = actual['legal'], actual['base']
        if base not in legal or not legal or any(a not in [0, 1, 2] for a in legal):
            raise ValueError('illegal baseline action')
        best = max(legal, key=lambda action: logits[action])
        changed = best != base and logits[best] - logits[base] > margin
        for label in [actual, sampled]:
            if not all(label['q'][a] is not None and np.isfinite(label['q'][a])
                       and 0 <= label['q'][a] <= 1 for a in legal):
                raise ValueError('missing or invalid action outcomes')
        rows.append(dict(clock=actual['clock'], coach=base, candidate=best, override=bool(changed),
                         predictedGain=float(logits[best] - logits[base]),
                         worldGain=sampled['q'][best] - sampled['q'][base],
                         exactGain=actual['q'][best] - actual['q'][base],
                         exactValues=actual['q'], worldValues=sampled['q']))
    return rows


def summarize(cases):
    if not cases:
        raise ValueError('no completed audit games')
    selected = [row for case in cases for row in case['comparisons'] if row['override']]
    result = dict(games=len(cases), sampledDecisions=sum(len(c['comparisons']) for c in cases),
                  sampledOverrides=len(selected),
                  predictedGain=float(np.mean([r['predictedGain'] for r in selected])) if selected else None,
                  worldGain=float(np.mean([r['worldGain'] for r in selected])) if selected else None,
                  exactGain=float(np.mean([r['exactGain'] for r in selected])) if selected else None,
                  positiveExactOverrides=sum(r['exactGain'] > 0 for r in selected),
                  negativeExactOverrides=sum(r['exactGain'] < 0 for r in selected),
                  policies={})
    for name in ['baseline', 'zero', 'single', 'repeated']:
        scores = [c[name] for c in cases]
        by_style = {style: float(np.mean([c[name] for c in cases if c['game']['style'] == style]))
                    for style in sorted({c['game']['style'] for c in cases})}
        result['policies'][name] = dict(score=float(np.mean(scores)), byStyle=by_style,
                                        byActor={str(actor): float(np.mean([c[name] for c in cases if c['game'].get('actor') == actor]))
                                                 for actor in sorted({c['game']['actor'] for c in cases if 'actor' in c['game']})},
                                        delta=float(np.mean([c[name] - c['baseline'] for c in cases])))
    result['singleOverrides'] = sum(c['singleOverrides'] for c in cases)
    result['repeatedOverrides'] = sum(c['repeatedOverrides'] for c in cases)
    return result


def check_controls(baseline, zero, single):
    if baseline != zero['score'] or zero['policyOverrides'] != 0:
        raise ValueError('zero-override policy does not reproduce coach baseline')
    if not 0 <= single['policyOverrides'] <= 1:
        raise ValueError('single-override control exceeded its budget')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run', type=Path)
    parser.add_argument('--policy', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--generator', type=Path, default=GENERATOR)
    parser.add_argument('--field', type=int, default=24)
    parser.add_argument('--branches', type=int, default=4)
    parser.add_argument('--worlds', type=int, default=16)
    parser.add_argument('--workers', type=int, default=4)
    parser.add_argument('--seed', type=int, default=4000061)
    args = parser.parse_args()
    if min(args.field, args.branches, args.worlds, args.workers) < 1 or args.seed < 0:
        parser.error('counts must be positive and seed nonnegative')
    run, output = args.run.resolve(), args.output.resolve()
    model = json.loads(args.policy.read_text())
    if (model.get('decision') != 'q-margin' or model['featureNames'][-3:] != [f'coach_action_{i}' for i in range(3)]
            or not np.isfinite(model.get('margin', float('nan'))) or model['margin'] < 0):
        parser.error('a q-margin policy with coach hints and a finite nonnegative margin is required')
    net = Net.load(args.policy)
    state = json.loads((run / 'state.json').read_text())
    frozen = run / 'team_banks.json'
    if frozen.exists():
        if state.get('teamBanksSHA256') and state['teamBanksSHA256'] != digest(frozen):
            raise ValueError('frozen team banks changed')
        teams = json.loads(frozen.read_text())['heldOut']
    else:
        _, teams = load_banks(Path(state['source']))
    games = field(teams, args.field, random.Random(args.seed))
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(run / 'inputs', output / 'inputs')
    engine = output / 'engine'
    engine.mkdir()
    generator = engine / 'generate'
    shutil.copy2(args.generator, generator)
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', engine / 'PokePartyCore_BattleCore.bundle')
    source = output / 'source'
    source.mkdir()
    for path in [Path(__file__), Path(__file__).with_name('PublicBattleAgent.swift'),
                 Path(__file__).with_name('BeliefSwitchLab.swift'), Path(__file__).with_name('PublicChampionPilot.swift')]:
        shutil.copy2(path, source / path.name)
    policies = {}
    for name, cap in [('zero', 0), ('single', 1), ('repeated', None)]:
        variant = dict(model, kindMargins=dict(throw=model['margin'], shield=1e9, switch=1e9))
        variant.pop('maximumOverrides', None)
        if cap is not None:
            variant['maximumOverrides'] = cap
        policies[name] = output / f'{name}.json'
        write_json(policies[name], variant)
    manifest = dict(status='running', deployment='unchanged', sourceRun=str(run),
                    configuration={k: str(v) if isinstance(v, Path) else v for k, v in vars(args).items()},
                    generatorSHA256=digest(generator), sourcePolicySHA256=digest(args.policy),
                    inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir() if p.is_file()},
                    sourceSHA256={p.name: digest(p) for p in source.iterdir()},
                    limitations=['Exploratory reuse of historical selection rosters, not independent confirmation.',
                                 'Sampled decisions within games and games sharing rosters are correlated.',
                                 'Exact outcomes are diagnostic labels and never policy inputs.',
                                 'World labels retain sampled opponent resources and reconstructed root timing.'],
                    cases=[])
    write_json(output / 'audit.json', manifest)
    environment = dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1', OMP_NUM_THREADS='1')

    def one(item):
        index, game = item
        folder = output / f'game-{index:04d}'
        folder.mkdir()
        write_json(folder / 'teams.json', game['teams'])

        def execute(name, policy, flags):
            destination = folder / f'{name}.json'
            cmd = list(map(str, [generator, output / 'inputs', 150, output / 'inputs', '--battle-agent',
                                '--belief-champion', '--agent-hints', '--teams', folder / 'teams.json',
                                '--seat', 0, '--agent-actor', game['actor'], '--agent-seed', game['seed'],
                                '--agent-opponent', game['style'], '--agent-policy', policy, '--out', destination,
                                *flags]))
            write_json(folder / f'{name}-command.json', cmd)
            with (folder / f'{name}.log').open('w') as stream:
                subprocess.run(cmd, cwd=output, env=environment, stdout=stream, stderr=subprocess.STDOUT, check=True)
            return json.loads(destination.read_text())

        common = ['--agent-coach', '--agent-branch', args.branches, '--agent-branch-kind', 'throw']
        exact = execute('exact', policies['repeated'], common)
        worlds = execute('worlds', policies['repeated'], common + ['--agent-worlds', args.worlds, '--belief-prior', 'both'])
        comparisons = compare_labels(exact, worlds, net, model['margin'])
        outcomes = {name: execute(name, path, ['--agent-evaluate']) for name, path in policies.items()}
        check_controls(exact['score'], outcomes['zero'], outcomes['single'])
        return dict(game=game, baseline=exact['score'], zero=outcomes['zero']['score'],
                    single=outcomes['single']['score'], repeated=outcomes['repeated']['score'],
                    singleOverrides=outcomes['single']['policyOverrides'],
                    repeatedOverrides=outcomes['repeated']['policyOverrides'], comparisons=comparisons)

    with cf.ThreadPoolExecutor(args.workers) as pool:
        for case in pool.map(one, enumerate(games)):
            manifest['cases'].append(case)
            write_json(output / 'audit.json', manifest)
            count = len(manifest['cases'])
            if count % 32 == 0:
                print(f'{count}/{len(games)} games audited', flush=True)
    manifest.update(status='complete', summary=summarize(manifest['cases']))
    write_json(output / 'audit.json', manifest)
    print(json.dumps(manifest['summary'], indent=2), flush=True)


if __name__ == '__main__':
    main()
