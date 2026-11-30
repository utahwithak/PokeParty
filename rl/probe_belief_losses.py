#!/usr/bin/env python3
"""Replay first changed switches with baseline continuation to audit search estimates.

These are outcome-selected diagnostics on already-consumed rosters, not a fresh
quality estimate. Actual simulator outcomes never become planner inputs.
"""

import argparse
import json
import os
from pathlib import Path
import random
import shutil
import subprocess

from train_battler import ROOT, digest


def choose_cases(rows, count, seed):
    rng = random.Random(seed)
    groups = [[r for r in rows if r['search'] < r['baseline']],
              [r for r in rows if r['search'] > r['baseline']]]
    for group in groups:
        rng.shuffle(group)
    selected = []
    while len(selected) < count and any(groups):
        for group in groups:
            if group and len(selected) < count:
                selected.append(group.pop())
    return selected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--cases', type=int, default=12)
    parser.add_argument('--seed', type=int, default=1840001)
    args = parser.parse_args()
    if not 1 <= args.cases <= 64:
        parser.error('cases must be in 1...64')
    source = args.source.resolve()
    original = json.loads((source / 'evaluation.json').read_text())
    configuration = original['configuration']
    if configuration.get('reference_search') or configuration.get('max_changes',10000)!=10000 or configuration.get('margin_bps',500)!=500:
        raise ValueError('probes currently require unrestricted search against its original baseline')
    if original['status'] != 'complete' or any(digest(source / 'inputs' / n) != s for n, s in original['inputSHA256'].items()):
        raise ValueError('completed experiment with intact frozen inputs required')
    selected = choose_cases(json.loads((source / 'paired-outcomes.json').read_text()), args.cases, args.seed)
    if not selected:
        raise ValueError('no changed-outcome cases to probe')
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    shutil.copy2(source / 'all_seen_teams.json', output / 'all_seen_teams.json')
    engine = output / 'engine'
    engine.mkdir()
    generator = engine / 'generate'
    shutil.copy2(args.generator, generator)
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', engine / 'PokePartyCore_BattleCore.bundle')
    snapshot = output / 'source'
    snapshot.mkdir()
    for name in ['probe_belief_losses.py', 'BeliefSwitchLab.swift', 'PublicChampionPilot.swift', 'PublicTrackerAudit.swift', 'main.swift']:
        shutil.copy2(ROOT / 'rl' / name, snapshot / name)
    for path in ['Core/Sources/BattleCore/PublicBattleObservation.swift', 'PokeParty/Engine/OpponentTracker.swift',
                 'PokeParty/Engine/OpponentCatalog.swift', 'PokeParty/Engine/FormPrintGallery.swift',
                 'PokeParty/Services/OpponentNameMatcher.swift', 'PokeParty/Services/OpponentTypeReader.swift']:
        shutil.copy2(ROOT / path, snapshot / Path(path).name)
    commands = [json.loads(line) for line in (source / 'commands.jsonl').read_text().splitlines()]
    pool_size = next(c['argv'][2] for c in commands if '--belief-lab' in c['argv'])
    common = [generator, output / 'inputs', pool_size, output / 'inputs']
    config = original['configuration']
    manifest = dict(status='running', sourceManifestSHA256=digest(source / 'evaluation.json'),
        generatorSHA256=digest(generator), sourceSHA256={p.name: digest(p) for p in snapshot.iterdir()},
        inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
        selection=dict(requested=args.cases, selected=len(selected), seed=args.seed), probes=[],
        interpretation='Outcome-selected counterfactual diagnostics; not held-out policy performance or promotion.')

    def save():
        temporary = output / 'probes.json.tmp'
        temporary.write_text(json.dumps(manifest, indent=2) + '\n')
        temporary.replace(output / 'probes.json')

    def episode(case, directory, name, search=False, force=None):
        path = directory / f'{name}.json'
        argv = [*common, '--belief-lab', '--teams', directory / 'teams.json', '--seat', case['seat'],
                '--belief-actor', case['actor'], '--belief-opponent', case['style'], '--worlds', config['worlds'],
                '--belief-seed', 7001, '--collect', '--out', path]
        argv.extend(['--belief-prior', config.get('prior','ranked')])
        if config.get('champion'):
            argv.append('--belief-champion')
        if search:
            argv.append('--belief-search-player')
        if force is not None:
            script = directory / f'{name}-script.json'
            script.write_text(json.dumps([force]) + '\n')
            argv.extend(['--belief-forced-switches', script])
        argv = list(map(str, argv))
        with (output / 'commands.jsonl').open('a') as stream:
            stream.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with path.with_suffix('.log').open('w') as stream:
            subprocess.run(argv, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True,
                env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))
        result = json.loads(path.read_text())
        if 'forcedApplied' not in result or any('index' not in label for label in result['labels']):
            raise ValueError('generator lacks forced-switch diagnostic schema')
        return result

    try:
        save()
        for i, case in enumerate(selected, 1):
            directory = output / f'probe-{i:03d}'
            directory.mkdir()
            old = source / f"field-{case['seed']}" / f"{case['pairing']:03d}-{case['seat']}-{case['style']}-actor{case['actor']}"
            shutil.copy2(old / 'teams.json', directory / 'teams.json')
            baseline = episode(case, directory, 'baseline')
            searched = episode(case, directory, 'search', search=True)
            if baseline['score'] != case['baseline'] or searched['score'] != case['search']:
                raise ValueError('diagnostic engine did not reproduce archived policy outcomes')
            changed = next((r for r in searched['labels'] if r['chosen'] != r['c']), None)
            if changed is None:
                raise ValueError('different outcomes without a changed switch')
            original_label = next((r for r in baseline['labels'] if r['index'] == changed['index']), None)
            if original_label is None or original_label['observation'] != changed['observation'] or original_label['v'] != changed['v']:
                raise ValueError('first intervention did not start from the identical public state and values')
            noop = episode(case, directory, 'force-original', force=dict(index=changed['index'], action=changed['c']))
            if noop['score'] != baseline['score'] or noop['labels'] != baseline['labels'] or noop['forcedApplied'] != [changed['index']]:
                raise ValueError('forced-original replay changed the baseline trajectory')
            forced = episode(case, directory, 'force-first-change', force=dict(index=changed['index'], action=changed['chosen']))
            applied_label = next(r for r in forced['labels'] if r['index'] == changed['index'])
            if forced['forcedApplied'] != [changed['index']] or applied_label['chosen'] != changed['chosen']:
                raise ValueError('requested first changed action was not applied')
            gain = changed['v'][changed['chosen']] - changed['v'][changed['c']]
            entry = dict(case=case, decisionIndex=changed['index'], baselineAction=changed['c'], searchedAction=changed['chosen'],
                predictedGain=gain, singleChangeScore=forced['score'], singleChangeDifference=forced['score']-baseline['score'],
                fullSearchDifference=searched['score']-baseline['score'], originalReplayVerified=True)
            manifest['probes'].append(entry)
            save()
            print(f"Probe {i}: predicted +{gain:.3f}; first-change actual {entry['singleChangeDifference']:+.1f}; full search {entry['fullSearchDifference']:+.1f}", flush=True)
        if digest(generator) != manifest['generatorSHA256'] or any(digest(output / 'inputs' / n) != s for n, s in manifest['inputSHA256'].items()):
            raise ValueError('frozen diagnostic context changed')
        manifest['status'] = 'complete'
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
