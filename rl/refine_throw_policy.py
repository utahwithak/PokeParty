#!/usr/bin/env python3
"""Compare experimental throw learning with an archived candidate on identical fresh battles."""

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

from battle_training_loop import assess, confirm
from compare_curriculum import compare_reports
from team_player_loop import verify_training_artifacts
from train_battler import ROOT, digest, integers, roster_key, summarize


def refinement_reference(source, folder, eval_seeds):
    """Verify a prior refinement before using its candidate as the paired control."""
    folder = folder.resolve()
    path = folder / 'refinement.json'
    reference = json.loads(path.read_text())
    expected = {'sourceManifestSHA256': digest(source / 'manifest.json'),
                'datasetSHA256': digest(source / 'throw_dataset.jsonl'),
                'originalCandidateSHA256': digest(source / 'throw_candidate.json'),
                'generatorSHA256': digest(source / 'engine/generate')}
    if reference['status'] != 'complete' or any(reference[k] != v for k, v in expected.items()):
        raise ValueError('reference refinement is incomplete or uses a different training source')
    candidate, exclusions = folder / 'refined.json', folder / 'all_seen_teams.json'
    if (digest(candidate) != reference['refinedCandidateSHA256']
            or digest(exclusions) != reference['allSeenTeamsSHA256']):
        raise ValueError('reference candidate or exclusions changed')
    if json.loads(candidate.read_text())['featureNames'] != json.loads((source / 'throw_meta.json').read_text())['featureNames']:
        raise ValueError('reference feature schema differs from source')
    consumed_seeds = {r['seed'] for r in reference['conditions']}
    consumed_seeds.update(r['seed'] for r in reference.get('confirmation', {}).get('conditions', []))
    if consumed_seeds & set(eval_seeds):
        raise ValueError('use fresh seeds after reference refinement')
    return candidate, json.loads(exclusions.read_text()), {
        'path': str(folder), 'manifestSHA256': digest(path),
        'candidateSHA256': digest(candidate), 'allSeenTeamsSHA256': digest(exclusions),
        'experiment': reference['experiment']}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source_run', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--exclude-teams', type=Path, nargs='+', required=True)
    parser.add_argument('--eval-seeds', type=integers, default=[910001, 910002])
    parser.add_argument('--eval-teams', type=int, default=40)
    parser.add_argument('--confirm-teams', type=int, default=60)
    parser.add_argument('--workers', type=int, default=4)
    parser.add_argument('--objective', choices=['centered', 'base-advantage'], default='base-advantage')
    parser.add_argument('--mask-team-context', action='store_true', help='same-width own-bench input ablation')
    parser.add_argument('--validation-split', choices=['pair', 'roster'], default='pair')
    parser.add_argument('--reference-refinement', type=Path,
                        help='compare against a verified prior refinement of the same source')
    args = parser.parse_args()
    if min(args.eval_teams, args.confirm_teams) < 4 or args.workers < 1 or min(args.eval_seeds) < 0:
        parser.error('invalid evaluation parameters')
    source = args.source_run.resolve()
    captured = verify_training_artifacts(source)
    if digest(source / 'throw_dataset.jsonl') != captured['datasetSHA256']:
        parser.error('source labels changed')
    config = captured['configuration']
    if config['train_seed'] in args.eval_seeds or set(config['eval_seeds']) & set(args.eval_seeds):
        parser.error('use fresh evaluation seeds')
    reference = refinement_reference(source, args.reference_refinement, args.eval_seeds) if args.reference_refinement else None
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    for name in ('inputs', 'engine'):
        shutil.copytree(source / name, output / name)
    for name in ('throw_dataset.jsonl', 'throw_meta.json', 'throw_candidate.json', 'manifest.json'):
        shutil.copy2(source / name, output / name)
    if digest(output / 'throw_dataset.jsonl') != captured['datasetSHA256'] or digest(output / 'throw_candidate.json') != captured['candidateSHA256']:
        raise ValueError('source labels or candidate changed during capture')
    names = json.loads((output / 'throw_meta.json').read_text())['featureNames']
    if names != json.loads((output / 'throw_candidate.json').read_text())['featureNames']:
        parser.error('source feature schema changed')
    if reference:
        shutil.copy2(reference[0], output / 'throw_candidate.json')
        if digest(output / 'throw_candidate.json') != reference[2]['candidateSHA256']:
            raise ValueError('reference candidate changed during capture')
    trainer = output / 'trainer'
    trainer.mkdir()
    for name in ('train_throw.py', 'throw_training_metrics.py'):
        shutil.copy2(ROOT / 'rl' / name, trainer / name)
    shutil.copy2(Path(__file__), output / 'refine-source.py')
    excluded = json.loads((source / 'excluded_teams.json').read_text())
    if reference:
        excluded.extend(reference[1])
    extra_hashes = {}
    for path in args.exclude_teams:
        excluded.extend(json.loads(path.read_text()))
        extra_hashes[str(path.resolve())] = digest(path)
    # Source screening is also consumed evidence, never a fresh refinement benchmark.
    for path in source.glob('eval-*.json'):
        excluded.extend(json.loads(path.read_text())['teams'])
    exclusions = output / 'exclude-teams.json'
    exclusions.write_text(json.dumps(list({roster_key(t): t for t in excluded}.values())) + '\n')
    seen = {roster_key(t) for t in excluded}
    consumed = list(excluded)
    base = [output / 'inputs' / f'throw_base_{i}.json' for i in range(len(config['base_chain']))]
    original = output / 'throw_candidate.json'
    refined = output / 'refined.json'
    generator = output / 'engine/generate'
    environment = dict(os.environ, RL_WORKERS=str(args.workers), OPENBLAS_NUM_THREADS=str(args.workers),
                       VECLIB_MAXIMUM_THREADS=str(args.workers), OMP_NUM_THREADS=str(args.workers))
    import numpy
    manifest = {'schemaVersion': 1, 'status': 'running', 'deployment': 'unchanged', 'sourceRun': str(source),
                'sourceManifestSHA256': digest(source / 'manifest.json'), 'datasetSHA256': digest(output / 'throw_dataset.jsonl'),
                'originalCandidateSHA256': digest(original), 'generatorSHA256': digest(generator),
                'experiment': {'objective': args.objective, 'maskTeamContext': args.mask_team_context,
                               'validationSplit': args.validation_split},
                'trainerSHA256': {p.name: digest(p) for p in trainer.iterdir()}, 'extraExclusionsSHA256': extra_hashes,
                'pythonVersion': sys.version, 'numpyVersion': numpy.__version__, 'conditions': [],
                'limitations': ['Same archived labels and architecture; selected objective and optional context masking are recorded.',
                                'Local override metrics are rollout-label diagnostics, not live or independent outcome evidence.',
                                'The fresh screening comparison is one training seed; acceptance still requires separate confirmation.']}
    if reference:
        manifest['referenceRefinement'] = reference[2]

    def save():
        all_seen = output / 'all_seen_teams.json'
        all_seen.write_text(json.dumps(list({roster_key(t): t for t in consumed}.values())) + '\n')
        manifest['allSeenTeamsSHA256'] = digest(all_seen)
        pending = output / 'refinement.json.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(output / 'refinement.json')

    def execute(command, log):
        if digest(generator) != manifest['generatorSHA256'] or digest(original) != manifest['originalCandidateSHA256']:
            raise ValueError('captured engine or original candidate changed')
        if 'refinedCandidateSHA256' in manifest and digest(refined) != manifest['refinedCandidateSHA256']:
            raise ValueError('refined candidate changed during evaluation')
        argv = list(map(str, command))
        with (output / 'commands.jsonl').open('a') as history:
            history.write(json.dumps({'argv': argv, 'cwd': str(ROOT)}) + '\n')
        print(f'Running {log}', flush=True)
        with (output / log).open('w') as stream:
            subprocess.run(argv, cwd=ROOT, env=environment, stdout=stream, stderr=subprocess.STDOUT, check=True)

    def league(candidate, seed, bias, path, teams=None):
        command = [generator, output / 'inputs', config['pool_size'], output / 'inputs',
                   '--blind-league', args.eval_teams, '--seed', seed, '--bias', bias,
                   '--offmeta', 0 if teams else 30, '--margin', config['margin'],
                   '--throw-chain', ','.join(map(str, base)), '--throw-chain2', ','.join(map(str, [*base, candidate])),
                   '--players', 'chain,chain2,rules-blind,engine-blind,nuke,spam', '--league-report', path]
        command.extend(['--teams', teams] if teams else ['--exclude-teams', exclusions])
        execute(command, path.stem + '.log')
        report = json.loads(path.read_text())
        if (report['seed'] != seed or report['energyBias'] != bias or len(report['teams']) != args.eval_teams
                or seen & {roster_key(t) for t in report['teams']}):
            raise ValueError('evaluation reused a consumed roster or changed its condition')
        consumed.extend(report['teams'])
        return report

    try:
        save()
        train_command = [sys.executable, trainer / 'train_throw.py', output / 'throw_dataset.jsonl', refined,
                         '--selection-margin', config['margin'], '--objective', args.objective,
                         '--validation-split', args.validation_split]
        if args.mask_team_context:
            train_command.append('--mask-team-context')
        execute(train_command, 'train.log')
        manifest['refinedCandidateSHA256'] = digest(refined)
        manifest['localOverrideValidation'] = json.loads(refined.read_text())['overrideValidation']
        reports, controls, screen_rosters = [], [], []
        for seed in args.eval_seeds:
            teams = None
            for bias in config['biases']:
                name = f'eval-{seed}-bias-{bias}'
                new_path, old_path = output / f'{name}-refined.json', output / f'{name}-original.json'
                new = league(refined, seed, bias, new_path, teams)
                if teams is None:
                    teams = output / f'teams-{seed}.json'
                    teams.write_text(json.dumps(new['teams']) + '\n')
                old = league(original, seed, bias, old_path, teams)
                row = compare_reports(new, old)
                row['meanRefinedMinusOriginal'] = row.pop('meanMixedMinusBroad')
                for style in row['field'].values():
                    style['refinedMinusOriginal'] = style.pop('mixedMinusBroad')
                row.update(refinedReportSHA256=digest(new_path), originalReportSHA256=digest(old_path))
                manifest['conditions'].append(row)
                reports.append(new)
                controls.append(old)
                screen_rosters.extend(new['teams'])
                save()
        summary = summarize(reports)
        manifest.update(screening=summary, originalScreening=summarize(controls),
                        meanRefinedMinusOriginal=sum(r['meanRefinedMinusOriginal'] for r in manifest['conditions']) / len(reports))
        reasons = assess(summary)
        if not reasons:
            confirmation_exclusions = output / 'confirmation-exclusions.json'
            confirmation_exclusions.write_text(json.dumps([*excluded, *screen_rosters]) + '\n')
            confirmation_seeds = [max(args.eval_seeds) + 10000, max(args.eval_seeds) + 10001]
            if set(confirmation_seeds) & {config['train_seed'], *config['eval_seeds']}:
                raise ValueError('confirmation seed reused from source')
            if digest(refined) != manifest['refinedCandidateSHA256']:
                raise ValueError('refined candidate changed before confirmation')
            confirmation = confirm(generator, output / 'inputs', base, refined, confirmation_exclusions,
                                   output / 'confirmation', confirmation_seeds, config['biases'],
                                   args.confirm_teams, config['pool_size'], config['margin'], environment)
            for path in (output / 'confirmation').glob('eval-*.json'):
                consumed.extend(json.loads(path.read_text())['teams'])
            if digest(refined) != manifest['refinedCandidateSHA256']:
                raise ValueError('refined candidate changed during confirmation')
            manifest['confirmation'] = confirmation
            reasons = assess(confirmation)
        manifest.update(status='complete', acceptedOffline=not reasons, reasons=reasons)
        print(f'Complete. Refined minus original: {manifest["meanRefinedMinusOriginal"]:+.2%}; gate failures: {reasons}', flush=True)
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
