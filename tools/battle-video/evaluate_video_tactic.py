#!/usr/bin/env python3
"""Run one declared synthetic video hypothesis against the public coach."""
import argparse
from collections import Counter, defaultdict
import hashlib
import itertools
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess

ROOT = Path(__file__).resolve().parents[2]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write(path, value):
    path.write_text(json.dumps(value, indent=2) + '\n')


def summarize(packet, protocol):
    if packet['rules'] != 'gbl-2026-turns-v2':
        raise ValueError('wrong simulator rules')
    dimensions = ['ownHP', 'ownEnergy', 'opponentHP', 'opponentEnergy', 'style', 'roster']
    expected = set(itertools.product(protocol['ownHP'], protocol['ownEnergy'], protocol['opponentHP'],
                                    protocol['opponentEnergy'], protocol['styles'], range(protocol['rosterPairs'])))
    keys = [tuple(row[k] for k in dimensions) for row in packet['rows']]
    if len(keys) != len(expected) or set(keys) != expected:
        raise ValueError('incomplete or duplicated grid')
    roots = len(protocol['ownHP']) * len(protocol['ownEnergy']) * len(protocol['opponentHP'])
    if packet['controlChecks'] != roots:
        raise ValueError('missing unchanged-action replay controls')
    for key in ['seed', 'ownHP', 'ownEnergy', 'opponentHP', 'opponentEnergy', 'styles', 'rosterPairs']:
        if packet['protocolConfig'][key] != protocol[key]:
            raise ValueError('native protocol mismatch')
    groups = defaultdict(list)
    deltas = []
    for row in packet['rows']:
        if row['coachAction'] not in [0, 1, 2] or len(row['scores']) != 3 or any(x not in [0, .5, 1] for x in row['scores']):
            raise ValueError('invalid action outcomes')
        delta = row['scores'][protocol['primaryAlternative']] - row['scores'][row['coachAction']]
        deltas.append(delta)
        for dimension in ['ownHP', 'ownEnergy', 'style']:
            groups[f'{dimension}={row[dimension]}'].append(delta)
    strata = {key: statistics.mean(values) for key, values in groups.items()}
    mean = statistics.mean(deltas)
    worst = min(strata.values())
    accepted = (mean >= protocol['success']['meanPairedScoreGainAtLeast'] - 1e-12 and
                worst >= protocol['success']['worstHPOrEnergyOrStyleStratumGainAtLeast'] - 1e-12)
    return dict(publicStates=roots, matchedWorlds=len(keys), simulatedBattles=len(keys)*3+roots,
                controlChecks=packet['controlChecks'], primaryAlternative=protocol['primaryAlternative'],
                coachScore=statistics.mean(row['scores'][row['coachAction']] for row in packet['rows']),
                actionScores=[statistics.mean(row['scores'][i] for row in packet['rows']) for i in range(3)],
                meanPairedGain=mean, worstStratumGain=worst, strata=strata, success=accepted,
                betterWorlds=sum(d > 0 for d in deltas), worseWorlds=sum(d < 0 for d in deltas),
                tiedWorlds=sum(d == 0 for d in deltas),
                coachActionsByWorld=dict(Counter(row['coachAction'] for row in packet['rows'])),
                decision='hypothesis-qualified-for-independent-testing' if accepted else 'negative-stop-this-grid')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--generator', required=True, type=Path)
    parser.add_argument('--inputs', type=Path, default=ROOT/'rl/experiments/paired-credit-002/inputs')
    parser.add_argument('--protocol', type=Path, default=Path(__file__).with_name('reviews')/'cheap-attack-protocol-001.json')
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    engine = output/'engine'
    engine.mkdir()
    shutil.copy2(args.generator, engine/'generate')
    shutil.copytree(args.generator.parent/'PokePartyCore_BattleCore.bundle', engine/'PokePartyCore_BattleCore.bundle')
    inputs = output/'inputs'
    inputs.mkdir()
    for name in ['rankings-1500.json', 'shield_policy.json', 'switch_policy.json', *[f'throw_base_{i}.json' for i in range(3)]]:
        shutil.copy2(args.inputs/name, inputs/name)
    shutil.copy2(ROOT/'PokeParty/Resources/seed_gamemaster.json', inputs/'gamemaster.json')
    shutil.copy2(args.protocol, output/'protocol.json')
    protocol = json.loads(args.protocol.read_text())
    sources = [Path(__file__), ROOT/'rl/VideoTacticLab.swift', ROOT/'rl/build-video-tactics.sh',
               *ROOT.joinpath('rl').glob('*.swift'), *ROOT.joinpath('Core/Sources').rglob('*.swift'),
               *ROOT.joinpath('PokeParty/Engine').rglob('*.swift'), *ROOT.joinpath('PokeParty/Models').glob('*.swift'),
               ROOT/'PokeParty/Services/OpponentNameMatcher.swift', ROOT/'PokeParty/Services/OpponentTypeReader.swift']
    source = output/'source'
    source.mkdir()
    for path in set(sources):
        destination = source/path.relative_to(ROOT)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, destination)
    # Preserve the actual injected entry point alongside its unmodified source.
    shutil.copy2(args.generator.parent/'main.swift', source/'compiled-main.swift')
    manifest = dict(status='running', protocolSHA256=digest(output/'protocol.json'),
                    generatorSHA256=digest(engine/'generate'),
                    inputSHA256={p.name: digest(p) for p in inputs.iterdir()},
                    sourceSHA256={str(p.relative_to(source)): digest(p) for p in source.rglob('*') if p.is_file()},
                    bundleSHA256={str(p.relative_to(engine)): digest(p) for p in engine.rglob('*') if p.is_file()},
                    limitations=protocol['limitations'])
    write(output/'manifest.json', manifest)
    command = [str(engine/'generate'), str(inputs), '150', str(inputs), '--belief-champion',
               '--video-tactic-protocol', str(output/'protocol.json'), '--out', str(output/'outcomes.json')]
    write(output/'command.json', command)
    environment = dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1', OMP_NUM_THREADS='1')
    try:
        with (output/'simulation.log').open('w') as log:
            subprocess.run(command, cwd=ROOT, env=environment, stdout=log, stderr=subprocess.STDOUT, check=True)
        packet = json.loads((output/'outcomes.json').read_text())
        summary = summarize(packet, protocol)
        write(output/'summary.json', summary)
        manifest.update(status='complete', outcomesSHA256=digest(output/'outcomes.json'), summary=summary)
    except Exception as error:
        manifest.update(status='failed', error=str(error))
        raise
    finally:
        write(output/'manifest.json', manifest)
    print(json.dumps(summary, indent=2))


if __name__ == '__main__':
    main()
