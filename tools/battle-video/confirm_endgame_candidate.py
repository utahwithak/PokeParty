#!/usr/bin/env python3
"""Confirm a frozen endgame model on fresh states, without a fitting path."""
import argparse
from collections import defaultdict
import itertools
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess

import numpy as np

from evaluate_endgames import (Net, conservative_choice, features, policy_scores,
                               public_key, verify_fresh_states, verify_tree)
from evaluate_video_tactic import ROOT, digest, write


def public_input(row):
    return dict(pair=row['pair'], ownHP=row['publicOwnHP'], opponentHP=row['publicOpponentHPBar'],
                ownEnergy=row['ownEnergy'], legal=list(row['legal']), coachAction=row['coachAction'])


def frozen_action(net, observation, pairs, selection):
    allowed = {'pair', 'ownHP', 'opponentHP', 'ownEnergy', 'legal', 'coachAction'}
    if set(observation) != allowed:
        raise ValueError('only the public input contract may reach the model selector')
    values = net.forward(np.asarray([features(public_key(observation), pairs)]))[2][0, :3]
    return conservative_choice(values, observation['legal'], observation['coachAction'],
                               tolerance=selection['tieTolerance'], margin=selection['networkOverrideMargin'])


def score_fixed_actions(packet, protocol, decisions):
    if packet['rules'] != 'gbl-2026-turns-v2':
        raise ValueError('wrong simulator rules')
    for key, value in packet['config'].items():
        if protocol[key] != value:
            raise ValueError('native protocol mismatch')
    rows = packet['rows']
    expected = set(itertools.product(range(len(protocol['pairs'])), protocol['ownHP'], protocol['opponentHP'],
                                    protocol['ownEnergy'], protocol['opponentEnergy']))
    actual = [(r['pair'], r['ownHP'], r['opponentHP'], r['ownEnergy'], r['opponentEnergy']) for r in rows]
    if len(actual) != len(expected) or set(actual) != expected or len(decisions) != len(rows):
        raise ValueError('incomplete/duplicated field or decision list')
    optimal = [verify_tree(row)[0] for row in rows]
    actions = []
    public_actions = defaultdict(set)
    overrides = []
    for index, (row, decision) in enumerate(zip(rows, decisions, strict=True)):
        observation = public_input(row)
        if decision['index'] != index or decision['input'] != observation or decision['action'] not in row['legal']:
            raise ValueError('decision does not match its public root or legal mask')
        actions.append(decision['action'])
        public_actions[public_key(observation)].add((decision['action'], observation['coachAction'], tuple(observation['legal'])))
        if decision['action'] != row['coachAction']:
            overrides.append(dict(index=index, pair=row['pair'], ownHP=row['ownHP'], opponentHP=row['opponentHP'],
                                  ownEnergy=row['ownEnergy'], opponentEnergy=row['opponentEnergy'],
                                  coachAction=row['coachAction'], action=decision['action'],
                                  coachScore=row['coachScore'], score=row['coachedRootScores'][decision['action']]))
    if any(len(options) != 1 for options in public_actions.values()):
        raise ValueError('selection, fallback or legality depends on hidden energy')
    by_identity = {id(row): action for row, action in zip(rows, actions, strict=True)}
    choose = lambda row: by_identity[id(row)]
    summary = policy_scores(rows, choose)
    gate = protocol['qualification']
    passed = (summary['pairedGain'] > gate['minimumPairedGainExclusive'] and
              summary['worsenedStates'] <= gate['maximumNewLosses'])
    summary.update(passedConfirmation=passed, decision='bounded-confirmation-passed' if passed else 'confirmation-failed-keep-coach',
                   modelSHA256=protocol['modelSHA256'], overrides=len(overrides), publicRoots=len(public_actions),
                   nativeReplays=sum(r['replays'] for r in rows),
                   exactBestResponseScore=statistics.mean(optimal),
                   exactImprovableStates=sum(v > r['coachScore'] for v, r in zip(optimal, rows)),
                   hiddenEnergyInvariant=True)
    strata = {}
    for dimension in ['ownHP', 'opponentHP', 'ownEnergy', 'opponentEnergy']:
        groups = defaultdict(list)
        for row in rows:
            groups[str(row[dimension])].append(row)
        strata[dimension] = {key: {k: v for k, v in policy_scores(group, choose).items() if k != 'actions'}
                             for key, group in groups.items()}
    return summary, overrides, strata


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', required=True, type=Path, help='Frozen experiment 002 directory')
    parser.add_argument('--exclude-results', required=True, type=Path, action='append')
    parser.add_argument('--protocol', type=Path, default=Path(__file__).with_name('reviews')/'endgame-confirmation-protocol-003.json')
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    source = args.source.resolve()
    protocol = json.loads(args.protocol.read_text())
    parent = json.loads((source/'manifest.json').read_text())
    parent_protocol = json.loads((source/'protocol.json').read_text())
    if (digest(source/'diagnostic-network.json') != protocol['modelSHA256'] or
            parent['networkSHA256'] != protocol['modelSHA256'] or protocol['selection'] != parent_protocol['selection'] or
            protocol['pairs'] != parent_protocol['pairs']):
        raise ValueError('frozen candidate, threshold or pair identity changed')
    for category, folder in [('inputSHA256', 'inputs'), ('engineSHA256', 'engine')]:
        for name, checksum in parent[category].items():
            if digest(source/folder/name) != checksum:
                raise ValueError('frozen engine/input changed')
    # Keep model loading and feature construction identical to the fitted candidate.
    for relative in ['rl/coach_iteration.py', 'tools/battle-video/evaluate_endgames.py',
                     'tools/battle-video/evaluate_video_tactic.py']:
        if digest(ROOT/relative) != parent['sourceSHA256'][relative]:
            raise ValueError('candidate execution dependency changed')
    output = args.output.resolve(); output.mkdir(parents=True, exist_ok=False)
    for folder in ['engine', 'inputs', 'source']:
        shutil.copytree(source/folder, output/folder)
    shutil.copy2(Path(__file__), output/'source/tools/battle-video'/Path(__file__).name)
    shutil.copy2(source/'diagnostic-network.json', output/'candidate.json')
    shutil.copy2(args.protocol, output/'protocol.json')
    shutil.copy2(source/'manifest.json', output/'parent-manifest.json')
    exclusions = []
    excluded = output/'excluded'; excluded.mkdir()
    for index, previous in enumerate(args.exclude_results):
        previous_manifest = json.loads((previous/'manifest.json').read_text())
        path = excluded/f'{index:03d}.json'
        shutil.copy2(previous/'trees.json', path)
        if digest(path) != previous_manifest['treeSHA256']:
            raise ValueError('excluded experiment tree differs from frozen manifest')
        exclusions.append(dict(path=str(path), SHA256=digest(path), source=str(previous.resolve())))
    if source not in {previous.resolve() for previous in args.exclude_results}:
        raise ValueError('candidate source field must be excluded')
    net = Net.load(output/'candidate.json')
    names = [f'pair_{i}' for i in range(len(protocol['pairs']))]+['own_hp', 'own_energy', 'opponent_hp_bar']
    if net.names != names:
        raise ValueError('candidate feature schema changed')
    manifest = dict(status='running', fittingAllowed=False, modelSHA256=digest(output/'candidate.json'),
                    protocolSHA256=digest(output/'protocol.json'), parentManifestSHA256=digest(output/'parent-manifest.json'),
                    engineSHA256=parent['engineSHA256'], inputSHA256=parent['inputSHA256'], exclusions=exclusions,
                    sourceSHA256={str(p.relative_to(output/'source')): digest(p) for p in (output/'source').rglob('*') if p.is_file()})
    write(output/'manifest.json', manifest)
    command = [str(output/'engine/generate'), str(output/'inputs'), '150', str(output/'inputs'),
               '--belief-champion', '--endgame-protocol', str(output/'protocol.json'), '--out', str(output/'trees.json')]
    write(output/'command.json', command)
    try:
        with (output/'simulation.log').open('w') as log:
            subprocess.run(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True,
                           env=dict(os.environ, RL_WORKERS='1', OPENBLAS_NUM_THREADS='1', OMP_NUM_THREADS='1', VECLIB_MAXIMUM_THREADS='1'))
        packet = json.loads((output/'trees.json').read_text())
        freshness = [verify_fresh_states(packet['rows'], json.loads(Path(item['path']).read_text()), protocol)
                     for item in exclusions]
        write(output/'freshness.json', freshness)
        decisions = [dict(index=i, input=public_input(row), action=frozen_action(
            net, public_input(row), len(protocol['pairs']), protocol['selection'])) for i, row in enumerate(packet['rows'])]
        write(output/'decisions.json', decisions)
        manifest.update(status='decisions-frozen-before-scoring', decisionsSHA256=digest(output/'decisions.json'))
        write(output/'manifest.json', manifest)
        summary, overrides, strata = score_fixed_actions(packet, protocol, decisions)
        if digest(output/'candidate.json') != protocol['modelSHA256']:
            raise ValueError('candidate changed during confirmation')
        write(output/'summary.json', summary); write(output/'overrides.json', overrides); write(output/'strata.json', strata)
        manifest.update(status='complete', summary=summary, treeSHA256=digest(output/'trees.json'))
    except Exception as error:
        manifest.update(status='failed', error=str(error))
        raise
    finally:
        write(output/'manifest.json', manifest)
    print(json.dumps({k: v for k, v in summary.items() if k != 'actions'}, indent=2))


if __name__ == '__main__':
    main()
