#!/usr/bin/env python3
"""Three bounded endgame diagnostics: exact planning, hidden energy, learnability."""
import argparse
from collections import defaultdict
import itertools
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys

import numpy as np

from evaluate_video_tactic import ROOT, digest, write

sys.path.insert(0, str(ROOT/'rl'))
from coach_iteration import Net


def verify_tree(row):
    nodes = {tuple(n['path']): n for n in row['nodes']}
    leaves = {tuple(n['path']): n for n in row['leaves']}
    if len(nodes) != len(row['nodes']) or len(leaves) != len(row['leaves']) or nodes.keys() & leaves.keys():
        raise ValueError('duplicate or overlapping tree entries')
    visited = set()

    def value(path):
        visited.add(path)
        if path in leaves:
            score = leaves[path]['score']
            if score not in [0, .5, 1]:
                raise ValueError('invalid terminal score')
            return score
        if path not in nodes:
            raise ValueError('missing legal child: incomplete tree')
        legal = nodes[path]['legal']
        if not legal or len(set(legal)) != len(legal) or 0 not in legal or not set(legal) <= {0, 1, 2}:
            raise ValueError('invalid node legality')
        return max(value(path+(action,)) for action in legal)

    best = value(())
    if visited != nodes.keys() | leaves.keys():
        raise ValueError('orphan tree entries')
    if row['legal'] != nodes[()]['legal'] or row['coachAction'] not in row['legal']:
        raise ValueError('root legal actions mismatch')
    replay = row['bestReplay']
    if replay != leaves.get(tuple(replay['path'])) or replay['score'] != best:
        raise ValueError('best script replay mismatch')
    if best < row['coachScore'] or row['coachedRootScores'][row['coachAction']] != row['coachScore']:
        raise ValueError('reference underperforms baseline or unchanged control differs')
    q = [None]*3
    for action in row['legal']:
        q[action] = value((action,))
        actual = row['coachedRootScores'][action]
        if actual not in [0, .5, 1] or actual > q[action]:
            raise ValueError('first-action coach exceeds exhaustive solution')
    if any(row['coachedRootScores'][i] is not None for i in set(range(3))-set(row['legal'])):
        raise ValueError('illegal action has outcome')
    if row['replays'] != len(nodes)+len(leaves)+len(row['legal'])+3 or row['prefixChecks'] < 1:
        raise ValueError('replay accounting mismatch')
    return best, q


def public_key(row):
    return (row['pair'], row.get('publicOwnHP', row['ownHP']),
            row.get('publicOpponentHPBar', row['opponentHP']), row['ownEnergy'])


def training_groups(rows, hp_values, energies=(0, 40)):
    if len(energies) != 2 or len(set(energies)) != 2:
        raise ValueError('two distinct training energy hypotheses required')
    groups = defaultdict(list)
    for row in rows:
        if row['ownHP'] in hp_values and row['opponentEnergy'] in energies:
            groups[public_key(row)].append(row)
    result = []
    for key, group in sorted(groups.items()):
        if ({r['opponentEnergy'] for r in group} != set(energies) or
                sum(r['opponentEnergy'] == energies[0] for r in group) !=
                sum(r['opponentEnergy'] == energies[1] for r in group)):
            raise ValueError('missing training energy prior')
        if any(r['legal'] != group[0]['legal'] for r in group):
            raise ValueError('hidden energy changed own legal mask')
        q = [statistics.mean(r['coachedRootScores'][a] for r in group) if a in group[0]['legal'] else None for a in range(3)]
        result.append((key, group[0]['legal'], q))
    return result


def features(key, pairs):
    pair, hp, enemy_hp, energy = key
    return [float(pair == i) for i in range(pairs)] + [hp, energy/100, enemy_hp]


def fit_network(rows, protocol):
    # The held-out own HP and opponent energies never enter training targets.
    split = protocol.get('split', {})
    groups = training_groups(rows, split.get('trainHP', [.15, .35]),
                             split.get('trainOpponentEnergy', [0, 40]))
    names = [f'pair_{i}' for i in range(len(protocol['pairs']))] + ['own_hp', 'own_energy', 'opponent_hp_bar']
    config = protocol['network']
    net = Net(names, hidden=config['hidden'], seed=config['seed'])
    x = np.asarray([features(key, len(protocol['pairs'])) for key, _, _ in groups])
    legal = np.asarray([[a in mask for a in range(3)] for _, mask, _ in groups])
    q = np.asarray([[np.nan if v is None else v for v in values] for _, _, values in groups])
    net.fit_values(x, legal, q, np.ones(len(groups)), epochs=config['epochs'],
                   batch=config['batch'], lr=config['learningRate'], seed=config['seed'])
    return net, groups


def policy_scores(rows, choose):
    deltas, by_pair = [], defaultdict(list)
    scores, baseline, actions = [], [], []
    for row in rows:
        action = choose(row)
        if action not in row['legal']:
            raise ValueError('policy chose illegal action')
        score = row['coachedRootScores'][action]
        delta = score-row['coachScore']
        deltas.append(delta); by_pair[str(row['pair'])].append(delta)
        scores.append(score); baseline.append(row['coachScore']); actions.append(action)
    return dict(states=len(rows), coachScore=statistics.mean(baseline), score=statistics.mean(scores),
                pairedGain=statistics.mean(deltas), perPairGain={k: statistics.mean(v) for k, v in by_pair.items()},
                improvedStates=sum(d > 0 for d in deltas), worsenedStates=sum(d < 0 for d in deltas), actions=actions)


def conservative_choice(values, legal, coach, *, tolerance=1e-12, margin=0):
    """Retain the public coach unless a legal alternative has a strict advantage."""
    if (coach not in legal or not legal or not np.isfinite(tolerance) or
            not np.isfinite(margin) or tolerance < 0 or margin < 0):
        raise ValueError('invalid conservative selector configuration')
    if any(values[a] is None or not np.isfinite(values[a]) for a in legal):
        raise ValueError('missing/nonfinite legal action estimate')
    best = max(legal, key=lambda a: values[a])
    return best if values[best]-values[coach] > margin+tolerance else coach


def verify_fresh_states(rows, previous, protocol):
    """Exclude previous simulator roots and previous public observations."""
    if previous['config']['pairs'] != protocol['pairs']:
        raise ValueError('pair identity must match for this replication exclusion')
    if {public_key(r) for r in rows} & {public_key(r) for r in previous['rows']}:
        raise ValueError('replication reuses a previous public root')
    def truth_key(row):
        root = next(n for n in row['nodes'] if not n['path'])
        return row['pair'], root['state']
    if {truth_key(r) for r in rows} & {truth_key(r) for r in previous['rows']}:
        raise ValueError('replication reuses a previous simulator root')
    return dict(previousStates=len(previous['rows']), newStates=len(rows),
                overlappingPublicRoots=0, overlappingSimulatorRoots=0,
                scope='Fresh HP/energy configurations in the same six pairs; not an unseen-species or full-game test.')


def analyze(packet, protocol, output):
    if packet['rules'] != 'gbl-2026-turns-v2':
        raise ValueError('wrong rules')
    for key, value in packet['config'].items():
        if protocol[key] != value:
            raise ValueError('native protocol mismatch')
    rows = packet['rows']
    split = protocol.get('split', {})
    safe = protocol.get('selection', {}).get('kind') == 'retain-coach-on-ties'
    expected = set(itertools.product(range(len(protocol['pairs'])), protocol['ownHP'], protocol['opponentHP'],
                                    protocol['ownEnergy'], protocol['opponentEnergy']))
    actual = [(r['pair'], r['ownHP'], r['opponentHP'], r['ownEnergy'], r['opponentEnergy']) for r in rows]
    if len(actual) != len(expected) or set(actual) != expected:
        raise ValueError('incomplete state grid')
    solved = [verify_tree(row) for row in rows]
    all_rows = rows
    if safe:
        # Reserve the middle-HP outcomes from screening and the fit/no-fit decision.
        screened = [(r, s) for r, s in zip(rows, solved) if r['ownHP'] in split['trainHP']]
        rows, solved = map(list, zip(*screened))
    best = [score for score, _ in solved]
    stage_one = dict(states=len(rows), replayedBattles=sum(r['replays'] for r in rows),
                     decisionNodes=sum(len(r['nodes']) for r in rows), terminalLeaves=sum(len(r['leaves']) for r in rows),
                     replayedPrefixChecks=sum(r['prefixChecks'] for r in rows),
                     coachScore=statistics.mean(r['coachScore'] for r in rows), exactBestResponseScore=statistics.mean(best),
                     meanHeadroom=statistics.mean(b-r['coachScore'] for b, r in zip(best, rows)),
                     improvableStates=sum(b > r['coachScore'] for b, r in zip(best, rows)),
                     firstChoiceImprovableStates=sum(max(v for v in r['coachedRootScores'] if v is not None) > r['coachScore'] for r in rows))
    examples = []
    for row, (score, q) in zip(rows, solved):
        if score > row['coachScore'] and len(examples) < 12:
            examples.append({k: row[k] for k in ['pair', 'ownHP', 'opponentHP', 'ownEnergy', 'opponentEnergy', 'coachAction', 'coachScore', 'coachedRootScores', 'bestReplay']})
            examples[-1]['exactRootValues'] = q
    summary = dict(stageOne=stage_one, examples=examples, stageTwo=None, stageThree=None)
    if safe:
        summary['verifiedStates'] = len(all_rows)
        summary['reservedHPStates'] = len(all_rows)-len(rows)
    if not stage_one['improvableStates']:
        summary['decision'] = 'stop-no-headroom-in-this-endgame-grid'
        return summary
    rows = all_rows
    tolerance = protocol.get('selection', {}).get('tieTolerance', 1e-12)
    table = {key: (legal, q) for key, legal, q in training_groups(
        rows, protocol['ownHP'], split.get('trainOpponentEnergy', [0, 40]))}
    def table_choice(row):
        legal, q = table[public_key(row)]
        if safe:
            return conservative_choice(q, legal, row['coachAction'], tolerance=tolerance)
        return max(legal, key=lambda a: q[a])
    held_energy = [r for r in rows if r['opponentEnergy'] in split.get('testOpponentEnergy', [20, 60])]
    screen = [r for r in held_energy if not safe or r['ownHP'] in split['trainHP']]
    summary['stageTwo'] = policy_scores(screen, table_choice)
    passes = summary['stageTwo']['pairedGain'] > 0
    if safe:
        passes = passes and min(summary['stageTwo']['perPairGain'].values()) >= -.05-tolerance
    summary['stageTwo']['passesTrainingGate'] = passes
    if not passes:
        summary['decision'] = 'stop-first-action-gain-does-not-survive-hidden-energy-test'
        return summary
    net, groups = fit_network(rows, protocol)
    net.save(output/'diagnostic-network.json', 'Bounded endgame first-action Q regression; research only, not app policy.')

    def choose(row):
        x = np.asarray([features(public_key(row), len(protocol['pairs']))])
        logits = net.forward(x)[2][0, :3]
        if not np.isfinite(logits).all():
            raise ValueError('nonfinite model')
        if safe:
            return conservative_choice(logits, row['legal'], row['coachAction'], tolerance=tolerance,
                                       margin=protocol['selection']['networkOverrideMargin'])
        return max(row['legal'], key=lambda a: logits[a])

    test = [r for r in held_energy if r['ownHP'] in split.get('testHP', [.25])]
    stage_three = policy_scores(test, choose)
    table_same_test = policy_scores(test, table_choice)
    qualified = stage_three['pairedGain'] >= .05-1e-12 and min(stage_three['perPairGain'].values()) >= -.05-1e-12
    if safe:
        gate = protocol['qualification']
        qualified = (stage_three['pairedGain'] > 0 and table_same_test['pairedGain'] > 0 and
                     stage_three['pairedGain'] >= gate['minimumFractionOfTableGain']*table_same_test['pairedGain']-tolerance and
                     stage_three['worsenedStates'] <= gate['maximumNewLosses'])
    training_rows = [r for r in rows if r['ownHP'] in split.get('trainHP', [.15, .35]) and
                     r['opponentEnergy'] in split.get('trainOpponentEnergy', [0, 40])]
    training_score = policy_scores(training_rows, choose)
    representative = {public_key(r): r for r in training_rows}
    training_regret = [max(q[a] for a in legal)-q[choose(representative[key])] for key, legal, q in groups]
    stage_three.update(trainingPublicStates=len(groups), trainingMeanActionRegret=statistics.mean(training_regret),
                       trainingOutcome=training_score, tableOnSameTest=table_same_test, qualifiesForFurtherResearch=qualified)
    summary['stageThree'] = stage_three
    summary['decision'] = 'bounded-learning-signal-requires-independent-confirmation' if qualified else 'bounded-network-failed-generalization-gate-stop'
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--generator', required=True, type=Path)
    parser.add_argument('--protocol', type=Path, default=Path(__file__).with_name('reviews')/'endgame-protocol-001.json')
    parser.add_argument('--inputs', type=Path, default=ROOT/'rl/experiments/paired-credit-002/inputs')
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--exclude-results', type=Path, help='Required prior experiment folder for corrected-selector replication')
    args = parser.parse_args()
    output = args.output.resolve(); output.mkdir(parents=True, exist_ok=False)
    engine = output/'engine'; engine.mkdir()
    shutil.copy2(args.generator, engine/'generate')
    shutil.copytree(args.generator.parent/'PokePartyCore_BattleCore.bundle', engine/'PokePartyCore_BattleCore.bundle')
    inputs = output/'inputs'; inputs.mkdir()
    for name in ['rankings-1500.json', 'shield_policy.json', 'switch_policy.json', *[f'throw_base_{i}.json' for i in range(3)]]:
        shutil.copy2(args.inputs/name, inputs/name)
    shutil.copy2(ROOT/'PokeParty/Resources/seed_gamemaster.json', inputs/'gamemaster.json')
    shutil.copy2(args.protocol, output/'protocol.json')
    protocol = json.loads(args.protocol.read_text())
    corrected = protocol.get('selection', {}).get('kind') == 'retain-coach-on-ties'
    if corrected:
        if args.exclude_results is None:
            parser.error('corrected replication requires --exclude-results')
        shutil.copy2(args.exclude_results/'trees.json', output/'excluded-trees.json')
        previous_manifest = json.loads((args.exclude_results/'manifest.json').read_text())
        if digest(output/'excluded-trees.json') != previous_manifest['treeSHA256']:
            raise ValueError('previous trees do not match their frozen manifest')
        shutil.copy2(args.exclude_results/'manifest.json', output/'previous-manifest.json')
        split = protocol['split']
        for values, train, test in [('ownHP', 'trainHP', 'testHP'),
                                    ('opponentEnergy', 'trainOpponentEnergy', 'testOpponentEnergy')]:
            if (set(split[train]) & set(split[test]) or
                    set(split[train]) | set(split[test]) != set(protocol[values])):
                raise ValueError('invalid training/test partition')
    source = output/'source'; source.mkdir()
    sources = [Path(__file__), Path(__file__).with_name('evaluate_video_tactic.py'),
               *ROOT.joinpath('rl').glob('*.swift'), ROOT/'rl/coach_iteration.py', ROOT/'rl/build-video-tactics.sh',
               *ROOT.joinpath('Core/Sources').rglob('*.swift'), *ROOT.joinpath('PokeParty/Engine').rglob('*.swift'),
               *ROOT.joinpath('PokeParty/Models').glob('*.swift'), ROOT/'PokeParty/Services/OpponentNameMatcher.swift',
               ROOT/'PokeParty/Services/OpponentTypeReader.swift']
    for path in set(sources):
        destination = source/path.relative_to(ROOT); destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, destination)
    compiled = args.generator.parent/'main.swift'
    if not compiled.exists():
        compiled = args.generator.parent.parent/'source/compiled-main.swift'
    shutil.copy2(compiled, source/'compiled-main.swift')
    manifest = dict(status='running', protocolSHA256=digest(output/'protocol.json'),
                    engineSHA256={str(p.relative_to(engine)): digest(p) for p in engine.rglob('*') if p.is_file()},
                    inputSHA256={p.name: digest(p) for p in inputs.iterdir()},
                    sourceSHA256={str(p.relative_to(source)): digest(p) for p in source.rglob('*') if p.is_file()})
    if corrected:
        manifest['excludedTreeSHA256'] = digest(output/'excluded-trees.json')
        manifest['previousManifestSHA256'] = digest(output/'previous-manifest.json')
    write(output/'manifest.json', manifest)
    command = [str(engine/'generate'), str(inputs), '150', str(inputs), '--belief-champion',
               '--endgame-protocol', str(output/'protocol.json'), '--out', str(output/'trees.json')]
    write(output/'command.json', command)
    try:
        with (output/'simulation.log').open('w') as log:
            subprocess.run(command, cwd=ROOT, env=dict(os.environ, RL_WORKERS='1', OPENBLAS_NUM_THREADS='1',
                           OMP_NUM_THREADS='1', VECLIB_MAXIMUM_THREADS='1'), stdout=log, stderr=subprocess.STDOUT, check=True)
        packet = json.loads((output/'trees.json').read_text())
        if corrected:
            freshness = verify_fresh_states(packet['rows'], json.loads((output/'excluded-trees.json').read_text()), protocol)
            write(output/'freshness.json', freshness)
        summary = analyze(packet, protocol, output)
        write(output/'summary.json', summary)
        manifest.update(status='complete', treeSHA256=digest(output/'trees.json'), summary=summary)
        if (output/'diagnostic-network.json').exists():
            manifest['networkSHA256'] = digest(output/'diagnostic-network.json')
    except Exception as error:
        manifest.update(status='failed', error=str(error))
        raise
    finally:
        write(output/'manifest.json', manifest)
    print(json.dumps({k: v for k, v in summary.items() if k != 'examples'}, indent=2))


if __name__ == '__main__':
    main()
