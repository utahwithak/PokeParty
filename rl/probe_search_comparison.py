#!/usr/bin/env python3
"""Isolate a candidate's first differing action versus the unchanged search reference.

Outcomes select diagnostic examples only. No simulator outcome or private state
is supplied to either planner, and these cases are not confirmation data.
"""

import argparse
import copy
import json
import os
from pathlib import Path
import random
import shutil
import subprocess

from train_battler import ROOT, digest


def comparison_source(source, variant_name):
    """Normalize consumed development and confirmation cases for exact replay."""
    manifest_path = source / 'sweep.json'
    if manifest_path.exists():
        original = json.loads(manifest_path.read_text())
        variant = next(v for v in original['variants'] if v['name'] == variant_name)
        rows = json.loads((source / 'paired-outcomes.json').read_text())
        directories = [source / f'case-{i:03d}' for i in range(len(rows))]
        reference_name = 'reference'
    else:
        manifest_path = source / 'evaluation.json'
        original = json.loads(manifest_path.read_text())
        config = original['configuration']
        if not config.get('reference_search') or variant_name != 'search':
            raise ValueError('confirmation probes require search versus unrestricted search')
        variant = dict(name='search', maximum=config['max_changes'], margin=config['margin_bps'],
                       prior=config['prior'], continuation=config['continuation'])
        rows = json.loads((source / 'paired-outcomes.json').read_text())
        directories = [source / f"field-{r['seed']}" /
                       f"{r['pairing']:03d}-{r['seat']}-{r['style']}-actor{r['actor']}" for r in rows]
        rows = [dict(r, reference=r['baseline']) for r in rows]
        reference_name = 'baseline'
    return manifest_path, original, variant, rows, directories, reference_name


def relocate_command(command, generator, inputs, folder, name, style_model=None):
    """Redirect every writable artifact and model dependency into the new run."""
    argv = list(map(str, command))
    argv[0], argv[1], argv[3] = str(generator), str(inputs), str(inputs)
    for flag, value in [('--teams', folder / 'teams.json'), ('--out', folder / f'{name}.json'),
                        ('--belief-style-trace', folder / f'{name}-style.json')]:
        if flag in argv:
            argv[argv.index(flag) + 1] = str(value)
    if '--belief-style-model' in argv:
        if style_model is None:
            raise ValueError('frozen style model required for replay')
        argv[argv.index('--belief-style-model') + 1] = str(style_model)
    return argv


def public_state(label):
    observation = copy.deepcopy(label['observation'])
    observation.pop('trackerMemory', None)
    observation.pop('styleMemory', None)
    return observation


def first_difference(reference, candidate):
    for original, changed in zip(reference['labels'], candidate['labels']):
        if original['index'] != changed['index'] or public_state(original) != public_state(changed):
            raise ValueError('policies diverged in public state before a changed action')
        if original.get('x') != changed.get('x') or original.get('c') != changed.get('c'):
            raise ValueError('fixed reference features or projection changed')
        if original['chosen'] != changed['chosen']:
            if original['chosen'] not in changed['legal'] or changed['chosen'] not in original['legal']:
                raise ValueError('first differing action is not legal for both planners')
            return original, changed
    raise ValueError('different outcomes without a first differing switch')


def select_cases(rows, variant, style, count, seed):
    regressions = [r for r in rows if r['style'] == style and r[variant] < r['reference']]
    random.Random(seed).shuffle(regressions)
    selected, used = [], set()
    # Avoid reporting both mirrored actor/assignment versions of one matchup.
    for row in regressions:
        pairing = row['seed'], row['pairing']
        if pairing not in used:
            selected.append(row)
            used.add(pairing)
        if len(selected) == count:
            break
    return selected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--variant', required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--style', choices=['balanced', 'pressure', 'patient', 'champion'], default='patient')
    parser.add_argument('--cases', type=int, default=8)
    parser.add_argument('--seed', type=int, default=1930001)
    args = parser.parse_args()
    if not 1 <= args.cases <= 32:
        parser.error('one to 32 diagnostic cases required')
    source = args.source.resolve()
    manifest_path, original, variant, rows, directories, reference_name = comparison_source(source, args.variant)
    if original['status'] != 'complete' or digest(source / 'engine/generate') != original['generatorSHA256']:
        raise ValueError('completed development run and original captured engine required')
    if any(digest(source / 'inputs' / n) != sha for n, sha in original['inputSHA256'].items()):
        raise ValueError('captured model/data input changed')
    selected = select_cases(rows, args.variant, args.style, args.cases, args.seed)
    if not selected:
        raise ValueError('no distinct regression matchups for this style')
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    shutil.copytree(source / 'engine', output / 'engine')
    shutil.copytree(source / 'source', output / 'source')
    shutil.copy2(ROOT / 'rl/probe_search_comparison.py', output / 'source/probe_search_comparison.py')
    shutil.copy2(source / 'all_seen_teams.json', output / 'all_seen_teams.json')
    style_model = None
    if original.get('styleModelSHA256'):
        style_model = output / 'style_model.json'
        if digest(source / 'style_model.json') != original['styleModelSHA256']:
            raise ValueError('captured style model changed')
        shutil.copy2(source / 'style_model.json', style_model)
    generator = output / 'engine/generate'
    commands = [json.loads(line)['argv'] for line in (source / 'commands.jsonl').read_text().splitlines()]
    manifest = dict(status='running', sourceManifestSHA256=digest(manifest_path), variant=variant, style=args.style,
        generatorSHA256=digest(generator), inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
        sourceSHA256={p.name: digest(p) for p in (output / 'source').iterdir()},
        styleModelSHA256=digest(style_model) if style_model else None,
        selection=dict(requested=args.cases, selected=len(selected), seed=args.seed, uniqueRosterPairings=True),
        probes=[], interpretation='Outcome-selected consumed regressions; single-action diagnostics, not calibration or confirmation.')

    def save():
        temporary = output / 'probes.json.tmp'
        temporary.write_text(json.dumps(manifest, indent=2) + '\n')
        temporary.replace(output / 'probes.json')

    def episode(command, folder, name, force=None):
        argv = relocate_command(command, generator, output / 'inputs', folder, name, style_model)
        path = folder / f'{name}.json'
        if '--collect' not in argv:
            argv.append('--collect')
        if force is not None:
            script = folder / f'{name}-actions.json'
            script.write_text(json.dumps([force]) + '\n')
            argv += ['--belief-forced-switches', script]
        argv = list(map(str, argv))
        with (output / 'commands.jsonl').open('a') as stream:
            stream.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with path.with_suffix('.log').open('w') as stream:
            subprocess.run(argv, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True,
                env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))
        return json.loads(path.read_text())

    try:
        save()
        for index, case in enumerate(selected, 1):
            case_index = rows.index(case)
            prior = directories[case_index]
            folder = output / f'probe-{index:03d}'
            folder.mkdir()
            shutil.copy2(prior / 'teams.json', folder / 'teams.json')
            ref_command = next(c for c in commands if str(prior / f'{reference_name}.json') in c)
            candidate_command = next(c for c in commands if str(prior / f'{args.variant}.json') in c)
            reference = episode(ref_command, folder, 'reference')
            candidate = episode(candidate_command, folder, 'candidate')
            if reference['score'] != case['reference'] or candidate['score'] != case[args.variant]:
                raise ValueError('captured engine did not reproduce paired outcomes')
            ref_label, label = first_difference(reference, candidate)
            noop = episode(ref_command, folder, 'force-reference', dict(index=label['index'], action=ref_label['chosen']))
            if noop['score'] != reference['score'] or noop['labels'] != reference['labels'] or noop['forcedApplied'] != [label['index']]:
                raise ValueError('forced-reference action changed the public trajectory')
            changed = episode(ref_command, folder, 'force-candidate', dict(index=label['index'], action=label['chosen']))
            applied = next(r for r in changed['labels'] if r['index'] == label['index'])
            if changed['forcedApplied'] != [label['index']] or applied['chosen'] != label['chosen']:
                raise ValueError('first candidate action was not applied to reference continuation')
            entry = dict(case=case, decisionIndex=label['index'], clock=label['observation']['clock'],
                referenceAction=ref_label['chosen'], candidateAction=label['chosen'],
                candidatePredictedDifference=label['v'][label['chosen']] - label['v'][ref_label['chosen']],
                referencePredictedDifference=ref_label['v'][label['chosen']] - ref_label['v'][ref_label['chosen']],
                singleChangeScore=changed['score'], singleChangeDifference=changed['score'] - reference['score'],
                fullCandidateDifference=candidate['score'] - reference['score'], referenceReplayVerified=True,
                publicObservation=label['observation'])
            manifest['probes'].append(entry)
            save()
            print(f'Comparison probe {index}/{len(selected)}: first action {entry["singleChangeDifference"]:+.1f}; full candidate {entry["fullCandidateDifference"]:+.1f}', flush=True)
        if digest(generator) != manifest['generatorSHA256'] or any(digest(output / 'inputs' / n) != sha for n, sha in manifest['inputSHA256'].items()):
            raise ValueError('frozen diagnostic context changed')
        if style_model and digest(style_model) != manifest['styleModelSHA256']:
            raise ValueError('frozen diagnostic style model changed')
        manifest['status'] = 'complete'
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
