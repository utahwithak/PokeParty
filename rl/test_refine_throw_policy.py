import json
import tempfile
import unittest
from pathlib import Path

from refine_throw_policy import refinement_reference
from train_battler import digest


class RefinementReferenceTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        self.source, self.reference = root / 'source', root / 'reference'
        (self.source / 'engine').mkdir(parents=True)
        self.reference.mkdir()
        for name in ['manifest.json', 'throw_dataset.jsonl', 'throw_candidate.json', 'engine/generate']:
            (self.source / name).write_text(name)
        (self.source / 'throw_meta.json').write_text(json.dumps({'featureNames': ['energy']}))
        (self.reference / 'refined.json').write_text(json.dumps({'featureNames': ['energy'], 'W1': [[1]]}))
        (self.reference / 'all_seen_teams.json').write_text('[["preserved-roster"]]')
        self.manifest = {
            'status': 'complete', 'sourceManifestSHA256': digest(self.source / 'manifest.json'),
            'datasetSHA256': digest(self.source / 'throw_dataset.jsonl'),
            'originalCandidateSHA256': digest(self.source / 'throw_candidate.json'),
            'generatorSHA256': digest(self.source / 'engine/generate'),
            'refinedCandidateSHA256': digest(self.reference / 'refined.json'),
            'allSeenTeamsSHA256': digest(self.reference / 'all_seen_teams.json'),
            'conditions': [{'seed': 100}], 'confirmation': {'conditions': [{'seed': 200}]},
            'experiment': {'validationSplit': 'roster', 'maskTeamContext': False}}
        self.save()

    def save(self):
        (self.reference / 'refinement.json').write_text(json.dumps(self.manifest))

    def test_verified_candidate_carries_provenance_and_consumed_rosters(self):
        candidate, excluded, provenance = refinement_reference(self.source, self.reference, [300])
        self.assertEqual(candidate, self.reference / 'refined.json')
        self.assertEqual(excluded, [['preserved-roster']])
        self.assertEqual(provenance['candidateSHA256'], digest(candidate))
        self.assertEqual(provenance['experiment'], self.manifest['experiment'])
        self.assertEqual(provenance['manifestSHA256'], digest(self.reference / 'refinement.json'))

    def test_consumed_screening_and_confirmation_seeds_rejected(self):
        for seed in [100, 200]:
            with self.assertRaisesRegex(ValueError, 'fresh seeds'):
                refinement_reference(self.source, self.reference, [seed])

    def test_changed_candidate_and_exclusions_rejected(self):
        for name in ['refined.json', 'all_seen_teams.json']:
            path = self.reference / name
            original = path.read_text()
            path.write_text(original + ' ')
            with self.assertRaisesRegex(ValueError, 'changed'):
                refinement_reference(self.source, self.reference, [300])
            path.write_text(original)

    def test_incomplete_or_different_training_context_rejected(self):
        for key in ['status', 'sourceManifestSHA256', 'datasetSHA256', 'originalCandidateSHA256', 'generatorSHA256']:
            original = self.manifest[key]
            self.manifest[key] = 'different'
            self.save()
            with self.assertRaisesRegex(ValueError, 'different training source'):
                refinement_reference(self.source, self.reference, [300])
            self.manifest[key] = original
        self.save()

    def test_incompatible_reference_features_rejected_even_with_matching_hash(self):
        path = self.reference / 'refined.json'
        path.write_text(json.dumps({'featureNames': ['other']}))
        self.manifest['refinedCandidateSHA256'] = digest(path)
        self.save()
        with self.assertRaisesRegex(ValueError, 'feature schema'):
            refinement_reference(self.source, self.reference, [300])
