#!/usr/bin/env python3
"""Experiment 004: public-mechanics endgame features, worst-case gate, unseen pairs."""
import argparse
from collections import defaultdict
import json
import math
import os
from pathlib import Path
import shutil
import statistics
import subprocess

import numpy as np

from confirm_endgame_candidate import public_input
from evaluate_endgames import Net, policy_scores, public_key, verify_tree
from evaluate_video_tactic import ROOT, digest, write

FEATURE_NAMES = [
    'own_hp_fraction', 'own_energy', 'opponent_hp_bar',
    'own_fast_hits_to_ko', 'opponent_fast_hits_to_ko', 'own_fast_turns', 'opponent_fast_turns',
    'own_fast_energy', 'opponent_fast_energy',
    'slot0_damage_ratio', 'slot1_damage_ratio', 'slot0_certain_ko', 'slot1_certain_ko',
    'slot0_possible_ko', 'slot1_possible_ko', 'slot0_fast_to_afford', 'slot1_fast_to_afford',
    'slot0_buff', 'slot1_buff',
    'opponent_cheapest_cost', 'opponent_max_charged_ratio', 'opponent_any_charged_ko',
    'opponent_cheapest_charged_ko', 'opponent_turns_to_cheapest', 'fast_race_margin',
]
OBSERVATION = {'pair', 'ownHP', 'opponentHP', 'ownEnergy', 'legal', 'coachAction'}


def features(observation, mechanics):
    """Public features; the observation must be exactly the public input contract."""
    if set(observation) != OBSERVATION:
        raise ValueError('only the public input contract may reach the features')
    own, enemy = mechanics['own'], mechanics['opponent']
    if len(own['chargedDamage']) != 2 or len(enemy['chargedDamage']) != 2:
        raise ValueError('two charged moves per side required')
    hp = max(1., observation['ownHP']*own['maxHP'])
    bar, energy = observation['opponentHP'], observation['ownEnergy']
    # The bar shows tenths, so true opponent HP lies within ±5% of max HP.
    mid = max(1., bar*enemy['maxHP'])
    low, high = max(1., (bar-.05)*enemy['maxHP']), (bar+.05)*enemy['maxHP']
    own_hits, enemy_hits = mid/own['fastDamage'], hp/enemy['fastDamage']
    slots = range(2)
    damage = [own['chargedDamage'][s] for s in slots]
    afford = [max(0, math.ceil((own['chargedEnergy'][s]-energy)/own['fastEnergy'])) for s in slots]
    buff = [own['chargedSelfAttackBuff'][s]-own['chargedOpponentDefenseBuff'][s] for s in slots]
    cheapest = min(range(2), key=lambda s: enemy['chargedEnergy'][s])
    return [
        observation['ownHP'], energy/100, bar,
        min(own_hits, 40)/20, min(enemy_hits, 40)/20, own['fastTurns']/5, enemy['fastTurns']/5,
        own['fastEnergy']/20, enemy['fastEnergy']/20,
        *[min(d/mid, 3) for d in damage], *[float(d >= high) for d in damage], *[float(d >= low) for d in damage],
        *[min(a, 20)/10 for a in afford], *buff,
        enemy['chargedEnergy'][cheapest]/100, min(max(enemy['chargedDamage'])/hp, 3),
        float(max(enemy['chargedDamage']) >= hp), float(enemy['chargedDamage'][cheapest] >= hp),
        math.ceil(enemy['chargedEnergy'][cheapest]/enemy['fastEnergy'])*enemy['fastTurns']/20,
        max(-2., min(2., (math.ceil(own_hits)*own['fastTurns']-math.ceil(enemy_hits)*enemy['fastTurns'])/20)),
    ]


def groups(rows, mechanics, source):
    """Public roots with mean and worst-case paired targets over the hidden energies."""
    by_key = defaultdict(list)
    for row in rows:
        by_key[public_key(row)].append(row)
    result = []
    for key, group in sorted(by_key.items()):
        observation = public_input(group[0])
        if any(public_input(r) != observation for r in group):
            raise ValueError('hidden energy changed the public input or coach action')
        legal, coach = observation['legal'], observation['coachAction']
        mean = [statistics.mean(r['coachedRootScores'][a] for r in group) if a in legal else None for a in range(3)]
        worst = [min(r['coachedRootScores'][a]-r['coachedRootScores'][coach] for r in group) if a in legal else None
                 for a in range(3)]
        result.append(dict(source=source, pair=group[0]['pair'], observation=observation,
                           x=features(observation, mechanics[group[0]['pair']]), mean=mean, worst=worst, rows=group))
    return result


def fit(examples, network, seed):
    net = Net(FEATURE_NAMES, hidden=network['hidden'], seed=seed)
    x = np.asarray([e['x'] for e in examples])
    legal = np.asarray([[a in e['observation']['legal'] for a in range(3)] for e in examples])
    return net, x, legal


def fit_heads(examples, network):
    heads = {}
    for name, seed in [('mean', network['seed']), ('worst', network['seed']+1)]:
        net, x, legal = fit(examples, network, seed)
        q = np.asarray([[np.nan if v is None else v for v in e[name]] for e in examples])
        net.fit_values(x, legal, q, np.ones(len(examples)), epochs=network['epochs'], batch=network['batch'],
                       lr=network['learningRate'], seed=seed)
        heads[name] = net
    return heads


def predict(heads, x):
    out = {}
    for name, net in heads.items():
        values = net.forward(np.asarray([x]))[2][0, :3]
        if not np.isfinite(values).all():
            raise ValueError('nonfinite model output')
        out[name] = values.tolist()
    return out


def gated_choice(prediction, observation, selection):
    legal, coach = observation['legal'], observation['coachAction']
    if coach not in legal:
        raise ValueError('coach action illegal')
    mean, worst = prediction['mean'], prediction['worst']
    best = max(legal, key=lambda a: mean[a])
    if (best != coach and mean[best]-mean[coach] > selection['meanAdvantageMargin']+selection['tieTolerance']
            and worst[best] >= selection['worstCaseDeltaFloor']-selection['tieTolerance']):
        return best
    return coach


def score(examples, heads, selection):
    """Choose once per public root, then score every hidden-energy row of that root."""
    choice = {}
    for e in examples:
        choice[id(e)] = gated_choice(predict(heads, e['x']), e['observation'], selection)
    rows, actions = [], {}
    for e in examples:
        for r in e['rows']:
            rows.append(r); actions[id(r)] = choice[id(e)]
    summary = policy_scores(rows, lambda r: actions[id(r)])
    summary.pop('actions')
    summary['overrideRoots'] = sum(choice[id(e)] != e['observation']['coachAction'] for e in examples)
    summary['publicRoots'] = len(examples)
    return summary, choice


def native(engine, inputs, protocol_path, out, log):
    command = [str(engine/'generate'), str(inputs), '150', str(inputs), '--belief-champion',
               '--endgame-protocol', str(protocol_path), '--out', str(out)]
    with log.open('w') as handle:
        subprocess.run(command, cwd=ROOT, stdout=handle, stderr=subprocess.STDOUT, check=True,
                       env=dict(os.environ, RL_WORKERS='1', OPENBLAS_NUM_THREADS='1', OMP_NUM_THREADS='1',
                                VECLIB_MAXIMUM_THREADS='1'))
    return command


def verify_mechanics_against_trees(packet, mechanics):
    """Every non-buffed HP drop between consecutive decision states is explained by the damage table."""
    unexplained = 0
    hp = lambda s: [int(x.split(',')[0]) for x in s.split(':')[2].split(';')]
    for row in packet['rows']:
        states = {tuple(n['path']): n['state'] for n in row['nodes']}
        for side, who in [(1, 'own'), (0, 'opponent')]:
            m = mechanics[row['pair']][who]
            allowed = {m['fastDamage']*k + c for k in range(80)
                       for c in [0, *m['chargedDamage'], *[a+b for a in m['chargedDamage'] for b in m['chargedDamage']]]}
            # Guaranteed attack buffs or target-defense debuffs change later damage dealt.
            buffing = any(m['chargedSelfAttackBuff']) or any(m['chargedOpponentDefenseBuff'])
            for path, state in states.items():
                if path and path[:-1] in states and not buffing:
                    unexplained += hp(states[path[:-1]])[side]-hp(state)[side] not in allowed
    return unexplained


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--engine', required=True, type=Path, help='Directory with the mechanics-emitting generate')
    parser.add_argument('--inputs', type=Path, default=Path(__file__).with_name('data')/'endgame-confirmation-003/inputs')
    parser.add_argument('--protocol', type=Path, default=Path(__file__).with_name('reviews')/'endgame-protocol-004.json')
    parser.add_argument('--fixtures', type=Path, default=Path(__file__).with_name('reviews')/'endgame-regression-fixtures-003.json')
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    protocol = json.loads(args.protocol.read_text())
    if protocol['features']['names'] != FEATURE_NAMES:
        raise ValueError('feature schema differs from the declared protocol')
    data = Path(__file__).with_name('data')
    output = args.output.resolve(); output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(args.engine, output/'engine'); shutil.copytree(args.inputs, output/'inputs')
    shutil.copy2(args.protocol, output/'protocol.json')
    source = output/'source'; source.mkdir()
    for path in [Path(__file__), ROOT/'rl/EndgameDiagnostic.swift', ROOT/'rl/coach_iteration.py',
                 Path(__file__).with_name('evaluate_endgames.py'), Path(__file__).with_name('confirm_endgame_candidate.py')]:
        shutil.copy2(path, source/path.name)
    manifest = dict(status='running', protocolSHA256=digest(output/'protocol.json'),
                    engineSHA256={str(p.relative_to(output/'engine')): digest(p) for p in (output/'engine').rglob('*') if p.is_file()},
                    inputSHA256={p.name: digest(p) for p in (output/'inputs').iterdir()},
                    sourceSHA256={p.name: digest(p) for p in source.iterdir()}, development={})
    write(output/'manifest.json', manifest)
    try:
        # Development mechanics come from a one-state native run of the same engine.
        dev_pairs = protocol['developmentData']['developmentPairs']
        write(output/'development-mechanics-protocol.json', dict(pairs=dev_pairs, ownHP=[.3], opponentHP=[.3], ownEnergy=[50],
                                                                 opponentEnergy=[50], maximumReplaysPerState=20000))
        native(output/'engine', output/'inputs', output/'development-mechanics-protocol.json',
               output/'development-mechanics.json', output/'development-mechanics.log')
        dev_mechanics = json.loads((output/'development-mechanics.json').read_text())['mechanics']
        examples = []
        for name in protocol['developmentData']['experiments']:
            path = data/name/'trees.json'
            source_manifest = json.loads((data/name/'manifest.json').read_text())
            if digest(path) != source_manifest['treeSHA256']:
                raise ValueError(f'{name} trees differ from their frozen manifest')
            packet = json.loads(path.read_text())
            if packet['config']['pairs'] != dev_pairs:
                raise ValueError('development pair identity changed')
            for row in packet['rows']:
                verify_tree(row)
            unexplained = verify_mechanics_against_trees(packet, dev_mechanics)
            if unexplained:
                raise ValueError(f'{name}: {unexplained} HP transitions disagree with emitted mechanics')
            examples += groups(packet['rows'], dev_mechanics, name)
            manifest['development'][name] = dict(treeSHA256=digest(path), rows=len(packet['rows']))
        matchup = lambda pair: pair//2
        folds = []
        for held in sorted({matchup(e['pair']) for e in examples}):
            train = [e for e in examples if matchup(e['pair']) != held]
            test = [e for e in examples if matchup(e['pair']) == held]
            summary, _ = score(test, fit_heads(train, protocol['network']), protocol['selection'])
            folds.append(dict(heldOutMatchup=held, **summary))
        rows = sum(f['states'] for f in folds)
        gain = sum(f['pairedGain']*f['states'] for f in folds)/rows
        worsened = sum(f['worsenedStates'] for f in folds)
        gate = protocol['qualification']
        stage_a = dict(folds=folds, heldOutRows=rows, pairedGain=gain, improvedStates=sum(f['improvedStates'] for f in folds),
                       worsenedStates=worsened, overrideRoots=sum(f['overrideRoots'] for f in folds),
                       passed=gain > gate['minimumPairedGainExclusive'] and worsened <= gate['maximumNewLosses'])
        write(output/'stage-a.json', stage_a)
        manifest.update(stageA=stage_a)
        if not stage_a['passed']:
            manifest.update(status='stopped-stage-a-failed-keep-coach')
            return print(json.dumps(stage_a, indent=2))
        heads = fit_heads(examples, protocol['network'])
        for name, net in heads.items():
            net.save(output/f'candidate-{name}.json', f'Experiment 004 {name} head; research only, not app policy.')
        manifest['candidateSHA256'] = {name: digest(output/f'candidate-{name}.json') for name in heads}
        fixtures = json.loads(args.fixtures.read_text())
        fixture_report = []
        for fixture in fixtures['fixtures']:
            observation = fixture['observation']
            prediction = predict(heads, features(observation, dev_mechanics[observation['pair']]))
            action = gated_choice(prediction, observation, protocol['selection'])
            coach = observation['coachAction']
            fixture_report.append(dict(observation=observation, prediction=prediction, action=action,
                                       violates=any(o['coachedRootScores'][action] < o['coachedRootScores'][coach]
                                                    for o in fixture['outcomes'])))
        write(output/'fixture-report.json', fixture_report)
        manifest.update(status='candidate-frozen', fixtureViolations=sum(f['violates'] for f in fixture_report))
        write(output/'manifest.json', manifest)
        # Stage C: the unseen field is generated only now, after the candidate is frozen.
        field = {k: protocol[k] for k in ['pairs', 'ownHP', 'opponentHP', 'ownEnergy', 'opponentEnergy', 'maximumReplaysPerState']}
        write(output/'field-protocol.json', field)
        manifest['command'] = native(output/'engine', output/'inputs', output/'field-protocol.json',
                                     output/'trees.json', output/'simulation.log')
        packet = json.loads((output/'trees.json').read_text())
        if packet['rules'] != 'gbl-2026-turns-v2' or packet['config'] != field:
            raise ValueError('native field mismatch')
        seen = {p['own']['species'] for p in dev_pairs} | {p['opponent']['species'] for p in dev_pairs}
        if seen & ({p['own']['species'] for p in field['pairs']} | {p['opponent']['species'] for p in field['pairs']}):
            raise ValueError('field reuses a development species')
        optimal = [verify_tree(row)[0] for row in packet['rows']]
        unexplained = verify_mechanics_against_trees(packet, packet['mechanics'])
        field_examples = groups(packet['rows'], packet['mechanics'], 'field')
        decisions = [dict(observation=e['observation'], action=gated_choice(predict(heads, e['x']), e['observation'],
                                                                            protocol['selection'])) for e in field_examples]
        write(output/'decisions.json', decisions)
        manifest.update(status='decisions-frozen-before-scoring', decisionsSHA256=digest(output/'decisions.json'))
        write(output/'manifest.json', manifest)
        summary, _ = score(field_examples, heads, protocol['selection'])
        if any(digest(output/f'candidate-{n}.json') != h for n, h in manifest['candidateSHA256'].items()):
            raise ValueError('candidate changed during scoring')
        per_pair = {}
        for pair in range(len(field['pairs'])):
            per_pair[pair] = score([e for e in field_examples if e['pair'] == pair], heads, protocol['selection'])[0]
        summary.update(perPair=per_pair, exactBestResponseScore=statistics.mean(optimal),
                       exactImprovableStates=sum(v > r['coachScore'] for v, r in zip(optimal, packet['rows'])),
                       nativeReplays=sum(r['replays'] for r in packet['rows']), unexplainedHPTransitions=unexplained,
                       passed=summary['pairedGain'] > gate['minimumPairedGainExclusive'] and
                       summary['worsenedStates'] <= gate['maximumNewLosses'])
        summary['decision'] = 'bounded-unseen-pair-confirmation-passed' if summary['passed'] else 'unseen-pair-confirmation-failed-keep-coach'
        write(output/'summary.json', summary)
        manifest.update(status='complete', summary=summary, treeSHA256=digest(output/'trees.json'))
        print(json.dumps(summary, indent=2))
    except Exception as error:
        manifest.update(status='failed', error=str(error))
        raise
    finally:
        write(output/'manifest.json', manifest)


if __name__ == '__main__':
    main()
