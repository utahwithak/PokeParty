#!/usr/bin/env python3
"""Check passive public tracking against archived, consumed diagnostic cases."""

import argparse
import json
from pathlib import Path
import shutil
import subprocess

from train_battler import ROOT, digest


def check_samples(samples):
    if not samples or samples[0]['event'] != 'field':
        raise ValueError('missing initial public field')
    previous = {}
    previous_active = None
    banners = 0
    bench_checks = 0
    for sample in samples:
        current = {}
        for opponent in sample['opponents']:
            hypotheses = opponent['hypotheses']
            if not hypotheses or abs(sum(h['probability'] for h in hypotheses) - 1) > 1e-8:
                raise ValueError('missing or unnormalized public fast-move hypotheses')
            if any(not 0 <= h['lowEnergy'] <= h['highEnergy'] <= 100 for h in hypotheses):
                raise ValueError('invalid public energy bounds')
            name = opponent['name']
            current[name] = opponent
            if name in previous and name != sample['active'] and name != previous_active:
                if opponent != previous[name]:
                    raise ValueError('benched opponent accrued resources or evidence')
                bench_checks += 1
        if sample['event'] == 'opponentChargeResolved':
            if not current[sample['active']]['seenMoves']:
                raise ValueError('resolved banner did not settle a known charged move')
            banners += 1
        previous, previous_active = current, sample['active']
    return dict(samples=len(samples), resolvedOpponentCharges=banners, benchChecks=bench_checks)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--restore-check', action='store_true',
                        help='verify serialized tracker continuation after every public event')
    args = parser.parse_args()
    source = args.source.resolve()
    original = json.loads((source / 'probes.json').read_text())
    if original['status'] != 'complete':
        raise ValueError('completed diagnostics required')
    if any(digest(source / 'inputs' / name) != sha for name, sha in original['inputSHA256'].items()):
        raise ValueError('source inputs changed')
    for index in range(1, len(original['probes']) + 1):
        for name in ['teams.json', 'baseline.json']:
            if not (source / f'probe-{index:03d}' / name).is_file():
                raise ValueError('missing archived probe artifacts')
    commands = [json.loads(line) for line in (source / 'commands.jsonl').read_text().splitlines()]
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    shutil.copy2(source / 'all_seen_teams.json', output / 'all_seen_teams.json')
    engine = output / 'engine'
    engine.mkdir()
    shutil.copy2(args.generator, engine / 'generate')
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', engine / 'PokePartyCore_BattleCore.bundle')
    snapshot = output / 'source'
    snapshot.mkdir()
    paths = ['rl/audit_public_tracker.py', 'rl/main.swift', 'rl/BeliefSwitchLab.swift',
             'rl/PublicChampionPilot.swift', 'rl/PublicTrackerAudit.swift', 'rl/build.sh',
             'Core/Sources/BattleCore/PublicBattleObservation.swift', 'Core/Sources/BattleCore/Battle.swift',
             'Core/Sources/BattleCore/ThreeVThreeBattle.swift', 'PokeParty/Engine/OpponentTracker.swift',
             'PokeParty/Engine/OpponentCatalog.swift', 'PokeParty/Engine/FormPrintGallery.swift',
             'PokeParty/Services/OpponentNameMatcher.swift', 'PokeParty/Services/OpponentTypeReader.swift']
    for path in paths:
        shutil.copy2(ROOT / path, snapshot / Path(path).name)
    manifest = dict(status='running', sourceSHA256=digest(source / 'probes.json'),
                    generatorSHA256=digest(engine / 'generate'),
                    inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
                    sourceFiles={p.name: digest(p) for p in snapshot.iterdir()}, cases=[],
                    interpretation='Passive integration checks on consumed cases; no policy improvement claim.')
    def save():
        temporary = output / 'audit.tmp'
        temporary.write_text(json.dumps(manifest, indent=2) + '\n')
        temporary.replace(output / 'audit.json')
    save()
    try:
        for index, probe in enumerate(original['probes']):
            directory = output / f'case-{index:03d}'
            directory.mkdir()
            prior_directory = source / f'probe-{index + 1:03d}'
            shutil.copy2(prior_directory / 'teams.json', directory / 'teams.json')
            command = next(c['argv'] for c in commands if str(prior_directory / 'baseline.json') in c['argv'])
            argv = [str(engine / 'generate'), str(output / 'inputs'), command[2], str(output / 'inputs')]
            argv += command[4:]
            argv[argv.index('--teams') + 1] = str(directory / 'teams.json')
            argv[argv.index('--out') + 1] = str(directory / 'episode.json')
            argv += ['--belief-tracker-log', str(directory / 'tracker.json')]
            if args.restore_check:
                argv += ['--belief-tracker-restore-check']
            with (output / 'commands.jsonl').open('a') as log:
                log.write(json.dumps(dict(argv=argv)) + '\n')
            with (directory / 'native.log').open('w') as log:
                subprocess.run(argv, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
            episode = json.loads((directory / 'episode.json').read_text())
            archived = json.loads((prior_directory / 'baseline.json').read_text())
            if episode['score'] != archived['score'] or episode['labels'] != archived['labels']:
                raise ValueError('passive tracker changed archived outcome or public decision trajectory')
            samples = json.loads((directory / 'tracker.json').read_text())
            checks = {}
            if args.restore_check:
                checks = json.loads((directory / 'tracker.json.continuation.json').read_text())
                if checks['continuationChecks'] < len(samples):
                    raise ValueError('missing public tracker continuation checks')
            manifest['cases'].append(dict(case=probe['case'], replayVerified=True, **check_samples(samples), **checks))
            save()
            print(f'Public tracker replay {index + 1}/{len(original["probes"])} passed', flush=True)
        manifest['status'] = 'complete'
        save()
    except Exception as exc:
        manifest['status'] = 'failed'
        manifest['failure'] = str(exc)
        save()
        raise


if __name__ == '__main__':
    main()
