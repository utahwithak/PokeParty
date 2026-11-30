#!/usr/bin/env python3
"""Check public-only style inference, passive replay parity and adaptive sampling."""

import argparse
import copy
import json
import os
from pathlib import Path
import shutil
import subprocess

import numpy as np

from audit_tracked_search import trajectory
from train_battler import ROOT, digest
from train_opponent_style import probabilities, state_features


def passive_labels(episode):
    labels = copy.deepcopy(episode['labels'])
    for label in labels:
        label['observation'].pop('styleMemory', None)
    return labels


def guarded_values(adaptive, reference, margin=.05):
    """Independent check of the native reference-veto decision rule."""
    def action(query):
        best = max(query['legal'], key=lambda i: query['v'][i])
        return best if query['v'][best] - query['v'][query['c']] > margin else query['c']
    proposed, fallback = action(adaptive), action(reference)
    return reference['v'] if reference['v'][fallback] - reference['v'][proposed] > margin else adaptive['v']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('training', type=Path)
    parser.add_argument('--probes', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    args = parser.parse_args()
    training, probes = args.training.resolve(), args.probes.resolve()
    trained = json.loads((training / 'learning.json').read_text())
    original = json.loads((probes / 'probes.json').read_text())
    if trained['status'] != 'complete' or not trained['classificationGatePassed'] or digest(training / 'opponent-style.json') != trained['modelSHA256']:
        raise ValueError('completed, qualified classifier required')
    if original['status'] != 'complete' or any(digest(probes / 'inputs' / n) != sha for n,sha in original['inputSHA256'].items()):
        raise ValueError('completed, intact consumed probes required')
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(probes / 'inputs', output / 'inputs')
    shutil.copy2(training / 'opponent-style.json', output / 'style_model.json')
    shutil.copy2(training / 'all_seen_teams.json', output / 'all_seen_teams.json')
    (output / 'engine').mkdir()
    generator = output / 'engine/generate'
    shutil.copy2(args.generator, generator)
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', output / 'engine/PokePartyCore_BattleCore.bundle')
    (output / 'source').mkdir()
    for name in ['audit_opponent_style.py', 'train_opponent_style.py', 'BeliefSwitchLab.swift',
                 'PublicOpponentStyle.swift', 'PublicChampionPilot.swift', 'PublicTrackerAudit.swift', 'main.swift', 'build.sh']:
        shutil.copy2(ROOT / 'rl' / name, output / 'source' / name)
    commands = [json.loads(line)['argv'] for line in (probes / 'commands.jsonl').read_text().splitlines()]
    pool_size = next(c[2] for c in commands if '--belief-lab' in c)
    common = [generator, output / 'inputs', pool_size, output / 'inputs', '--belief-lab', '--belief-champion']
    model = json.loads((output / 'style_model.json').read_text())
    uniform = {k:model[k] for k in ['modelKind', 'featureNames', 'classes']}
    uniform.update(weights=[[0.] * len(model['featureNames']) for _ in model['classes']], bias=[0.] * 4,
                   temperature=1., classificationGatePassed=False, purpose='Synthetic uniform inference control only')
    (output / 'uniform_model.json').write_text(json.dumps(uniform) + '\n')
    manifest = dict(status='running', modelSHA256=digest(output / 'style_model.json'), generatorSHA256=digest(generator),
        inputSHA256={p.name:digest(p) for p in (output / 'inputs').iterdir()},
        sourceSHA256={p.name:digest(p) for p in (output / 'source').iterdir()}, cases=[],
        uniformModelSHA256=digest(output / 'uniform_model.json'),
        interpretation='Consumed replay and public-inference contract checks, not battle quality confirmation.')

    def save():
        temporary = output / 'audit.json.tmp'
        temporary.write_text(json.dumps(manifest, indent=2) + '\n')
        temporary.replace(output / 'audit.json')

    def execute(argv, path):
        argv = list(map(str, argv))
        with (output / 'commands.jsonl').open('a') as stream:
            stream.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with path.with_suffix('.log').open('w') as stream:
            subprocess.run(argv, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True,
                env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))
        return json.loads(path.read_text())

    def query(folder, name, observation, mode='adaptive', model_path=None):
        source = folder / f'{name}-observation.json'
        source.write_text(json.dumps(observation) + '\n')
        path = folder / f'{name}.json'
        return execute([*common, '--belief-query', source, '--belief-continuation', mode,
                        '--belief-style-model', model_path or output / 'style_model.json', '--worlds', 8, '--out', path], path)

    try:
        save()
        check = output / 'observer-contract.json'
        manifest['observerContract'] = execute([*common, '--belief-style-self-check', '--out', check], check)
        for index, probe in enumerate(original['probes'], 1):
            prior = probes / f'probe-{index:03d}'
            command = next(c for c in commands if str(prior / 'baseline.json') in c)
            folder = output / f'case-{index:03d}'
            folder.mkdir()
            shutil.copy2(prior / 'teams.json', folder / 'teams.json')
            argv = [generator, output / 'inputs', command[2], output / 'inputs', *command[4:]]
            argv[argv.index('--teams') + 1] = folder / 'teams.json'
            argv[argv.index('--out') + 1] = folder / 'passive.json'
            passive = execute([*argv, '--belief-style-trace', folder / 'style-trace.json'], folder / 'passive.json')
            archived = json.loads((prior / 'baseline.json').read_text())
            if passive['score'] != archived['score'] or passive_labels(passive) != archived['labels']:
                raise ValueError('passive style evidence changed archived reference trajectory or values')
            argv[argv.index('--out') + 1] = folder / 'adaptive-zero.json'
            zero = execute([*argv, '--belief-search-player', '--belief-max-changes', 0, '--belief-continuation', 'adaptive',
                            '--belief-style-model', output / 'style_model.json'], folder / 'adaptive-zero.json')
            if trajectory(passive) != trajectory(zero) or zero['searchOverrides'] != 0:
                raise ValueError('zero-change adaptive search changed executed behavior')
            argv[argv.index('--out') + 1] = folder / 'guarded-zero.json'
            guarded_zero = execute([*argv, '--belief-search-player', '--belief-max-changes', 0,
                                    '--belief-continuation', 'adaptive-guarded',
                                    '--belief-style-model', output / 'style_model.json'], folder / 'guarded-zero.json')
            if trajectory(passive) != trajectory(guarded_zero) or guarded_zero['searchOverrides'] != 0:
                raise ValueError('zero-change reference veto changed executed behavior')
            observed = max(zero['labels'], key=lambda r: r['observation']['styleMemory']['opponentCharges'])['observation']
            result = query(folder, 'observed', observed)
            memory = observed['styleMemory']
            expected = probabilities(np.array([state_features(memory)]), np.array(model['weights']).T,
                                     np.array(model['bias']), model['temperature'])[0]
            if not np.allclose(expected, result['styleProbabilities'], rtol=1e-12, atol=1e-12):
                raise ValueError('native style probabilities disagree with frozen Python model')
            poisoned = copy.deepcopy(observed)
            poisoned.update(actualOpponentStyle='patient', trueOpponentEnergy=99, actualOpponentTeam=['forbidden'])
            poisoned['styleMemory']['actualOpponentStyle'] = 'pressure'
            if query(folder, 'hidden-extras', poisoned) != result:
                raise ValueError('hidden labels or resources changed style inference')
            if query(folder, 'evidence-adaptive', observed, mode='adaptive-evidence') != result:
                raise ValueError('evidence gate changed adaptation after public evidence')
            if query(folder, 'evidence-hidden-extras', poisoned, mode='adaptive-evidence') != result:
                raise ValueError('hidden labels changed evidence-gated adaptation')
            reference_observed = query(folder, 'guard-reference', observed, mode='reference')
            guarded = query(folder, 'guarded', observed, mode='adaptive-guarded')
            if guarded['v'] != guarded_values(result, reference_observed):
                raise ValueError('native reference veto disagrees with independent decision rule')
            if guarded['sampledRosters'] != result['sampledRosters'] + reference_observed['sampledRosters']:
                raise ValueError('reference veto changed the common public roster draws')
            if guarded['sampledContinuations'] != result['sampledContinuations'] + reference_observed['sampledContinuations']:
                raise ValueError('reference veto changed either continuation sampler')
            if query(folder, 'guarded-hidden-extras', poisoned, mode='adaptive-guarded') != guarded:
                raise ValueError('hidden simulator information changed reference veto')
            uniform_adaptive = query(folder, 'zero-weight-adaptive', observed, model_path=output / 'uniform_model.json')
            uniform_control = query(folder, 'matched-uniform-control', observed, mode='adaptive-uniform')
            if uniform_adaptive != uniform_control:
                raise ValueError('uniform ablation changed adaptive resampling machinery')
            opening = copy.deepcopy(observed)
            opening.pop('styleMemory', None)
            adaptive = query(folder, 'no-evidence', opening)
            mixture = query(folder, 'uniform-mixture', opening, 'mixture')
            if adaptive != mixture or adaptive['styleProbabilities'] != [.25] * 4:
                raise ValueError('adaptive planner guessed a style without public evidence')
            reference = query(folder, 'no-evidence-reference', opening, mode='reference')
            guarded_opening = query(folder, 'no-evidence-guarded', opening, mode='adaptive-guarded')
            if guarded_opening['v'] != guarded_values(adaptive, reference):
                raise ValueError('reference veto bypassed checks without evidence')
            if query(folder, 'no-evidence-reference-fallback', opening, mode='adaptive-evidence') != reference:
                raise ValueError('missing evidence did not preserve complete reference query')
            initial = zero['labels'][0]['observation']
            if initial['styleMemory']['opponentCharges'] != 0 or initial['clock'] != 0:
                raise ValueError('expected explicit empty public memory at battle opening')
            explicit_reference = query(folder, 'empty-memory-reference', initial, mode='reference')
            if query(folder, 'empty-memory-fallback', initial, mode='adaptive-evidence') != explicit_reference:
                raise ValueError('empty evidence memory did not preserve complete reference query')
            changed = copy.deepcopy(observed)
            changed['styleMemory'].update(shieldsSpent=2, ownCharges=2, earlyShields=2, lateShields=0, shieldHP=2, shieldHPReadings=2)
            new = query(folder, 'public-evidence-changed', changed)
            if np.allclose(new['styleProbabilities'], result['styleProbabilities']):
                raise ValueError('style inference ignored changed public behavior')
            for field in ['x', 'c', 'legal', 'sampledRosters', 'championThrow', 'championShieldLogit']:
                if new.get(field) != result.get(field):
                    raise ValueError('style evidence altered the fixed projection or roster draws')
            manifest['cases'].append(dict(case=probe['case'], replayVerified=True, zeroBudgetVerified=True,
                nativePythonParity=True, hiddenExtrasVerified=True, noEvidenceUniform=True, publicSensitivityVerified=True,
                matchedUniformSamplerVerified=True))
            manifest['cases'][-1].update(noEvidenceReferenceFallbackVerified=True, afterEvidenceAdaptiveParity=True)
            manifest['cases'][-1].update(referenceVetoVerified=True, commonVetoWorldsVerified=True)
            save()
            print(f'Public style audit {index}/{len(original["probes"])} passed', flush=True)
        if digest(generator) != manifest['generatorSHA256'] or digest(output / 'style_model.json') != manifest['modelSHA256']:
            raise ValueError('frozen style audit context changed')
        manifest['status'] = 'complete'
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
