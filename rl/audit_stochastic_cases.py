#!/usr/bin/env python3
"""Replay selected discordant games with one public-coach action substituted."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import math
import os
from pathlib import Path
import shutil
import subprocess

import coach_iteration as ci
from start_verified_training import digest


def equivalent(a, b):
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(equivalent(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(equivalent(x, y) for x, y in zip(a, b))
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return math.isclose(a, b, rel_tol=1e-10, abs_tol=1e-10)
    return a == b


def targets(episode):
    """First disagreement of each kind plus the first three overall; fixed before probing outcomes."""
    differences = [i for i, r in enumerate(episode['transitions']) if r['a'] != r['input']['coach']]
    chosen = set(differences[:3])
    for kind in ci.KINDS:
        first = next((i for i in differences if episode['transitions'][i]['input']['kind'] == kind), None)
        if first is not None:
            chosen.add(first)
    return sorted(chosen)


def execute(generate, run, policy, game, folder, name, choices=None):
    path = folder / f'{name}.json'
    command = list(map(str, [generate, run / 'inputs', 150, run / 'inputs', '--battle-agent',
        '--belief-champion', '--agent-hints', '--teams', folder / 'teams.json', '--seat', 0,
        '--agent-actor', game['actor'], '--agent-opponent', game['style'], '--agent-seed', game['seed'],
        '--agent-policy', policy, '--out', path]))
    if choices is not None:
        forced = folder / f'{name}-choices.json'
        ci.write_json(forced, {str(k): v for k, v in choices.items()})
        command += ['--agent-force-choices', str(forced)]
    ci.write_json(folder / f'{name}-command.json', command)
    with (folder / f'{name}.log').open('w') as stream:
        subprocess.run(command, cwd=run, check=True, stdout=stream, stderr=subprocess.STDOUT,
            env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))
    episode = json.loads(path.read_text())
    ci.require_rules(episode)
    return episode


def audit_case(run, output, generate, policy, case):
    index = case['index']
    original_folder = run / 'cases' / f'game-{index:04d}'
    original = json.loads((original_folder / 'candidate.json').read_text())
    game = json.loads((original_folder / 'game.json').read_text())
    folder = output / f'game-{index:04d}'
    folder.mkdir()
    ci.write_json(folder / 'teams.json', game['teams'])
    baseline = execute(generate, run, policy, game, folder, 'baseline')
    if not equivalent(original, baseline):
        raise ValueError('rebuilt audit executable differs from frozen original trajectory')
    results = []
    for target in targets(original):
        row = original['transitions'][target]
        # A no-op forced choice must preserve the entire stochastic trajectory.
        control = execute(generate, run, policy, game, folder, f'{target}-control', {target: row['a']})
        if not equivalent(control, baseline):
            raise ValueError('forcing an unchanged choice shifted stochastic replay')
        repaired = execute(generate, run, policy, game, folder, f'{target}-coach', {target: row['input']['coach']})
        if len(repaired['transitions']) <= target or not equivalent(
                baseline['transitions'][:target], repaired['transitions'][:target]):
            raise ValueError('intervention changed the prefix before its target')
        if not equivalent(repaired['transitions'][target]['input'], row['input']):
            raise ValueError('intervention targets a different public state')
        if repaired['transitions'][target]['a'] != row['input']['coach']:
            raise ValueError('requested intervention did not apply')
        results.append(dict(index=target, kind=row['input']['kind'],
            clock=row['input']['observation']['clock'], action=row['a'], coachAction=row['input']['coach'],
            baselineScore=baseline['score'], repairedScore=repaired['score'], gain=repaired['score']-baseline['score']))
    return dict(index=index, style=game['style'], candidate=case['candidate'], coach=case['coach'], interventions=results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('comparison', type=Path)
    parser.add_argument('--generator', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--workers', type=int, default=2)
    args = parser.parse_args()
    if args.workers < 1:
        parser.error('workers must be positive')
    run, output = args.comparison.resolve(), args.output.resolve()
    job = json.loads((run / 'analysis.json').read_text())
    if job['status'] != 'complete':
        raise ValueError('comparison and case selection must finish first')
    nomination = json.loads((run / 'nomination.json').read_text())
    policy = run / f'policies/steady-{nomination["generation"]:04d}.json'
    if digest(policy) != nomination['policySHA256']:
        raise ValueError('nominated policy changed')
    cases = json.loads((run / 'cases.json').read_text())
    output.mkdir(parents=True, exist_ok=False)
    (output / 'engine').mkdir()
    generate = output / 'engine/generate'
    shutil.copy2(args.generator, generate)
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', output / 'engine/PokePartyCore_BattleCore.bundle')
    shutil.copy2(__file__, output / 'audit_stochastic_cases.py')
    shutil.copy2(Path(__file__).parent / 'PublicBattleAgent.swift', output / 'PublicBattleAgent.swift')
    report = dict(status='running', nominatedGeneration=nomination['generation'],
        generatorSHA256=digest(generate), policySHA256=digest(policy), originalGeneratorSHA256=job['generatorSHA256'],
        publicAgentSourceSHA256=digest(output / 'PublicBattleAgent.swift'), cases=[])
    ci.write_json(output / 'audit.json', report)
    with ThreadPoolExecutor(args.workers) as pool:
        for result in pool.map(lambda case: audit_case(run, output, generate, policy, case), cases):
            report['cases'].append(result)
            ci.write_json(output / 'audit.json', report)
            print(f'case {result["index"]}: {len(result["interventions"])} replay interventions passed controls', flush=True)
    all_rows = [row for case in report['cases'] for row in case['interventions']]
    report['byKind'] = {}
    for kind in ci.KINDS:
        rows = [row for row in all_rows if row['kind'] == kind]
        report['byKind'][kind] = dict(probes=len(rows), improved=sum(r['gain'] > 0 for r in rows),
            worsened=sum(r['gain'] < 0 for r in rows), unchanged=sum(r['gain'] == 0 for r in rows),
            meanGain=sum(r['gain'] for r in rows)/len(rows) if rows else None)
    report.update(status='complete', baselineParity='All selected original trajectories reproduced.',
        controls='All no-op forced choices reproduced the full stochastic trajectory; interventions preserved pre-choice prefixes.',
        limitations=['Selected discordant fixed-field cases, not an unbiased policy-quality sample.',
            'Single-action effects are specific to the saved state, seed and own-policy continuation.',
            'Unchanged terminal scores do not prove that a strategy is coordinated or an action is harmless.',
            'No model trained or promoted; live-game validation remains outstanding.'])
    ci.write_json(output / 'audit.json', report)
    print(json.dumps(report['byKind'], indent=2))


if __name__ == '__main__':
    main()
