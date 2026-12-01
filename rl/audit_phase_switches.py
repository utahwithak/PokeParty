#!/usr/bin/env python3
"""Audit every later switch in a consumed phase-search field with matched replays."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

import coach_iteration as ci
from probe_search_comparison import relocate_command
from start_verified_training import digest


def behavior(packet):
    """Recorded decision states and terminal outcome; exclude timing/counters."""
    return {key: packet[key] for key in ['score', 'labels', 'featureNames', 'searchQueryTrace', 'querySchedule']}


def check_later_prefix(candidate, baseline, candidate_events, baseline_events):
    if len(candidate['labels']) != 2 or len(baseline['labels']) != 2:
        raise ValueError('two scheduled roots required')
    first, later = candidate['labels']
    if baseline['labels'][0] != first:
        raise ValueError('opening decision or public state changed')
    original = baseline['labels'][1]
    if {k: v for k, v in later.items() if k != 'chosen'} != {k: v for k, v in original.items() if k != 'chosen'}:
        raise ValueError('later decision state or value estimate changed')
    if original['chosen'] != later['c'] or later['chosen'] not in later['legal']:
        raise ValueError('wrong coach action or illegal alternative')
    if candidate['searchQueryTrace'] != baseline['searchQueryTrace']:
        raise ValueError('query schedule changed')
    clock = later['observation']['clock']
    if [e for e in candidate_events if e['clock'] < clock] != [e for e in baseline_events if e['clock'] < clock]:
        raise ValueError('public event prefix changed before the later decision')
    return first, later


def check_reconstruction(actual, expected, actual_events, expected_events, indices):
    if sorted(actual['forcedApplied']) != sorted(indices):
        raise ValueError('forced action was not applied')
    if behavior(actual) != behavior(expected) or actual_events != expected_events:
        raise ValueError('no-op or candidate reconstruction changed recorded behavior')


def summarize(entries):
    changed = [e for e in entries if e['laterChanged']]
    def group(rows):
        tested = [r for r in rows if r['laterChanged']]
        return dict(games=len(rows), changed=len(tested),
                    helped=sum(r['isolatedGain'] > 0 for r in tested),
                    hurt=sum(r['isolatedGain'] < 0 for r in tested),
                    unchangedOutcome=sum(r['isolatedGain'] == 0 for r in tested),
                    summedScoreDifference=sum(r['isolatedGain'] for r in tested))
    return dict(**group(entries), byStyle={s: group([e for e in entries if e['style'] == s]) for s in ci.STYLES},
                byDecision={kind: group([e for e in changed if e['decisionType'] == kind])
                            for kind in ['stay-to-switch', 'switch-to-stay', 'different-switch']},
                interpretation='Consumed-field causal action substitutions under fixed opening and coach continuation; not a new policy evaluation or independent confirmation.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--workers', type=int, default=2)
    args = parser.parse_args()
    if not 1 <= args.workers <= 4:
        parser.error('one through four workers required')
    source, output = args.source.resolve(), args.output.resolve()
    parent = json.loads((source / 'evaluation.json').read_text())
    if parent['status'] != 'complete' or not parent['configuration'].get('phase_ablation'):
        raise ValueError('completed frozen phase comparison required')
    for name, expected in parent['frozenSHA256'].items():
        if digest(source / name) != expected:
            raise ValueError(f'parent artifact changed: {name}')
    rows = json.loads((source / 'outcomes.json').read_text())
    output.mkdir(parents=True, exist_ok=False)
    for name in ['engine', 'inputs', 'source']:
        shutil.copytree(source / name, output / name)
    for name in ['audit_phase_switches.py', 'probe_search_comparison.py', 'coach_iteration.py',
                 'start_verified_training.py', 'coach_validation.py', 'train_battler.py']:
        shutil.copy2(Path(__file__).parent / name, output / 'source' / name)
    ci.write_json(output / 'parent-outcomes.json', rows)
    frozen = {str(p.relative_to(output)): digest(p) for name in ['engine', 'inputs', 'source']
              for p in (output / name).rglob('*') if p.is_file()}
    manifest = dict(status='running', stage='reproduce', completed=0, total=len(rows),
                    sourceRun=str(source), sourceManifestSHA256=digest(source / 'evaluation.json'),
                    parentOutcomesSHA256=digest(output / 'parent-outcomes.json'), frozenSHA256=frozen,
                    selection='Every game; then every second-query action differing from its coach action. No terminal-outcome selection.',
                    controls='Keep candidate opening fixed; disable search and force only the late action, then coach continuation.',
                    rulesVersion=ci.RULES_VERSION)
    ci.write_json(output / 'audit.json', manifest)

    def execute(command, folder, name, forces=None, search=True):
        argv = relocate_command(command, output / 'engine/generate', output / 'inputs', folder, name)
        if '--collect' not in argv:
            argv.append('--collect')
        if not search:
            argv.remove('--belief-search-player')
        if forces is not None:
            ci.write_json(folder / f'{name}-forces.json', forces)
            argv += ['--belief-forced-switches', str(folder / f'{name}-forces.json')]
        argv += ['--belief-tracker-log', str(folder / f'{name}-events.json')]
        ci.write_json(folder / f'{name}-command.json', argv)
        with (folder / f'{name}.log').open('w') as log:
            subprocess.run(argv, cwd=output, stdout=log, stderr=subprocess.STDOUT, check=True, timeout=180,
                           env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))
        packet = json.loads((folder / f'{name}.json').read_text())
        ci.require_rules(packet)
        events = json.loads((folder / f'{name}-events.json').read_text())
        return packet, events

    def reproduce(index):
        row = rows[index]
        folder = output / f'case-{index:04d}'
        folder.mkdir()
        ci.write_json(folder / 'teams.json', row['game']['teams'])
        command = json.loads((source / f'case-{index:04d}/spaced-command.json').read_text())
        candidate, _ = execute(command, folder, 'candidate')
        if (candidate['score'] != row['spaced']['score'] or
                candidate['searchQueryTrace'] != row['spaced']['searchQueryTrace'] or
                candidate['searchOverrides'] != row['spaced']['searchOverrides']):
            raise ValueError('candidate did not reproduce captured outcome and scheduled decisions')
        if len(candidate['labels']) != 2:
            raise ValueError('field did not exercise both scheduled decisions')
        later = candidate['labels'][1]
        return dict(case=index, style=row['game']['style'], actor=row['game']['actor'],
                    laterChanged=later['chosen'] != later['c'], clock=later['observation']['clock'],
                    coachAction=later['c'], candidateAction=later['chosen'],
                    decisionType='stay-to-switch' if later['c'] == 0 else
                                 'switch-to-stay' if later['chosen'] == 0 else 'different-switch',
                    mandatory=later['observation']['mandatory'])

    def isolate(entry):
        index = entry['case']
        folder = output / f'case-{index:04d}'
        candidate = json.loads((folder / 'candidate.json').read_text())
        candidate_events = json.loads((folder / 'candidate-events.json').read_text())
        first, later = candidate['labels']
        command = json.loads((source / f'case-{index:04d}/spaced-command.json').read_text())
        opening = dict(index=first['index'], action=first['chosen'])
        baseline, baseline_events = execute(command, folder, 'coach-continuation', [opening], search=False)
        check_later_prefix(candidate, baseline, candidate_events, baseline_events)
        noop, noop_events = execute(command, folder, 'coach-noop',
            [opening, dict(index=later['index'], action=later['c'])], search=False)
        check_reconstruction(noop, baseline, noop_events, baseline_events, [first['index'], later['index']])
        changed, changed_events = execute(command, folder, 'insert-later',
            [opening, dict(index=later['index'], action=later['chosen'])], search=False)
        check_reconstruction(changed, candidate, changed_events, candidate_events, [first['index'], later['index']])
        observation = later['observation']
        def target(action):
            backups = [i for i, member in enumerate(observation['own']) if member['alive'] and i != observation['active']]
            return observation['own'][observation['active'] if action == 0 else backups[action - 1]]['species']
        return dict(entry, isolatedGain=changed['score']-baseline['score'], coachContinuationScore=baseline['score'],
                    candidateScore=changed['score'], predictedGain=later['v'][later['chosen']]-later['v'][later['c']],
                    ownActive=observation['own'][observation['active']]['species'],
                    opponent=observation['opponent']['species'], coachTarget=target(later['c']),
                    candidateTarget=target(later['chosen']), observation=observation,
                    noopVerified=True, candidateReconstructed=True, publicPrefixMatched=True)

    entries = []
    try:
        started = time.monotonic()
        with ThreadPoolExecutor(args.workers) as pool:
            for entry in pool.map(reproduce, range(len(rows))):
                entries.append(entry)
                if len(entries) % 16 == 0 or len(entries) == len(rows):
                    manifest.update(completed=len(entries), elapsedSeconds=time.monotonic()-started)
                    ci.write_json(output / 'audit.json', manifest)
                    print(f'Reproduced {len(entries)}/{len(rows)}', flush=True)
        ci.write_json(output / 'decision-census.json', entries)
        changed = [e for e in entries if e['laterChanged']]
        manifest.update(stage='isolate', completed=0, total=len(changed))
        ci.write_json(output / 'audit.json', manifest)
        probes = []
        with ThreadPoolExecutor(args.workers) as pool:
            for probe in pool.map(isolate, changed):
                probes.append(probe)
                manifest.update(completed=len(probes), elapsedSeconds=time.monotonic()-started)
                ci.write_json(output / 'audit.json', manifest)
                ci.write_json(output / 'probes.json', probes)
                print(f'Isolated {len(probes)}/{len(changed)}', flush=True)
        indexed = {e['case']: e for e in probes}
        final = [indexed.get(e['case'], e) for e in entries]
        for name, expected in frozen.items():
            if digest(output / name) != expected:
                raise ValueError(f'frozen audit artifact changed: {name}')
        manifest.update(status='complete', summary=summarize(final), reproducedGames=len(rows),
                        interpretation='Exact substitutions in consumed simulator games; not real-game proof, new validation or training labels.')
        ci.write_json(output / 'audit.json', manifest)
        print(json.dumps(manifest['summary'], indent=2))
    except BaseException as error:
        manifest.update(status='failed', error=f'{type(error).__name__}: {error}')
        ci.write_json(output / 'audit.json', manifest)
        raise


if __name__ == '__main__':
    main()
