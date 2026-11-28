import json
import tempfile
import unittest
from pathlib import Path

from train_battler import digest
from training_artifacts import review_inputs


class ReviewInputsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / 'inputs').mkdir()
        (self.root / 'engine').mkdir()
        for name in ['engine/generate', 'inputs/base.json', 'throw_candidate.json', 'throw_dataset.jsonl', 'refined.json']:
            (self.root / name).write_text(name)
        self.source = dict(status='complete', generatorSHA256=digest(self.root / 'engine/generate'),
            candidateSHA256=digest(self.root / 'throw_candidate.json'),
            inputs={'base.json': dict(sha256=digest(self.root / 'inputs/base.json'))},
            configuration=dict(eval_seeds=[1], biases=[0], base_chain=['base']))
        (self.root / 'manifest.json').write_text(json.dumps(self.source))

    def refine(self):
        report = self.root / 'eval-2-bias-0-refined.json'
        report.write_text('{}')
        manifest = dict(status='complete', sourceManifestSHA256=digest(self.root / 'manifest.json'),
            datasetSHA256=digest(self.root / 'throw_dataset.jsonl'),
            originalCandidateSHA256=digest(self.root / 'throw_candidate.json'),
            refinedCandidateSHA256=digest(self.root / 'refined.json'),
            generatorSHA256=digest(self.root / 'engine/generate'),
            conditions=[dict(seed=2, energyBias=0, refinedReportSHA256=digest(report))])
        (self.root / 'refinement.json').write_text(json.dumps(manifest))

    def test_legacy_round_selects_original_candidate_and_conditions(self):
        result = review_inputs(self.root)
        self.assertEqual(result['candidate'].name, 'throw_candidate.json')
        self.assertEqual([p.name for p in result['reports']], ['eval-1-bias-0.json'])

    def test_refinement_selects_refined_candidate_and_its_actual_conditions(self):
        self.refine()
        result = review_inputs(self.root)
        self.assertEqual(result['candidate'].name, 'refined.json')
        self.assertEqual(result['manifestPath'].name, 'refinement.json')
        self.assertEqual([p.name for p in result['reports']], ['eval-2-bias-0-refined.json'])

    def test_mutated_refinement_artifacts_rejected(self):
        self.refine()
        for name in ['refined.json', 'throw_candidate.json', 'throw_dataset.jsonl', 'engine/generate',
                     'inputs/base.json', 'eval-2-bias-0-refined.json', 'manifest.json']:
            path = self.root / name
            original = path.read_text()
            path.write_text(original + ' ')
            with self.assertRaises(ValueError):
                review_inputs(self.root)
            path.write_text(original)
