"""Verified review inputs for training rounds and experimental refinements."""

import json

from train_battler import digest


def review_inputs(run):
    source_path = run / 'manifest.json'
    source = json.loads(source_path.read_text())
    if source['status'] != 'complete':
        raise ValueError('source training incomplete')
    refinement_path = run / 'refinement.json'
    if refinement_path.exists():
        refinement = json.loads(refinement_path.read_text())
        if (refinement['status'] != 'complete'
                or refinement['sourceManifestSHA256'] != digest(source_path)
                or refinement['datasetSHA256'] != digest(run / 'throw_dataset.jsonl')
                or refinement['originalCandidateSHA256'] != digest(run / 'throw_candidate.json')):
            raise ValueError('refinement source or control changed')
        manifest_path = refinement_path
        candidate = run / 'refined.json'
        candidate_hash = refinement['refinedCandidateSHA256']
        generator_hash = refinement['generatorSHA256']
        reports = [run / f'eval-{c["seed"]}-bias-{c["energyBias"]}-refined.json'
                   for c in refinement['conditions']]
        if len(reports) != len(set(reports)) or not reports:
            raise ValueError('missing or duplicate refinement conditions')
        if any(digest(p) != c['refinedReportSHA256'] for p, c in zip(reports, refinement['conditions'])):
            raise ValueError('refinement evaluation changed')
    else:
        manifest_path = source_path
        candidate = run / 'throw_candidate.json'
        candidate_hash = source['candidateSHA256']
        generator_hash = source['generatorSHA256']
        config = source['configuration']
        reports = [run / f'eval-{seed}-bias-{bias}.json'
                   for seed in config['eval_seeds'] for bias in config['biases']]
    if digest(candidate) != candidate_hash or digest(run / 'engine/generate') != generator_hash:
        raise ValueError('captured candidate or generator changed')
    for name, entry in source['inputs'].items():
        if digest(run / 'inputs' / name) != entry['sha256']:
            raise ValueError('captured input changed: ' + name)
    return dict(manifest=source, manifestPath=manifest_path, candidate=candidate,
                generator=run / 'engine/generate', generatorSHA256=generator_hash, reports=reports)
