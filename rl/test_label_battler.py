import unittest
import json
import tempfile
import zlib
from pathlib import Path

from train_battler import mix_curriculum

from label_battler import summarize, validate_schema


class DecisionLabelTests(unittest.TestCase):
    def test_feature_schema_preserved_for_legacy_and_context_labels(self):
        for count in [39, 54]:
            names = [str(i) for i in range(count)]
            report = dict(featureNames=names, labels=[dict(sample=dict(x=[0] * count))])
            validate_schema(report, names)
            with self.assertRaises(ValueError):
                validate_schema(report, list(reversed(names)))
        with self.assertRaises(ValueError):
            validate_schema(dict(labels=[dict(sample=dict(x=[0] * 39))]), [str(i) for i in range(54)])

    def setUp(self):
        self.case = dict(candidateScore=0, candidateRating=0, baselineScore=1, baselineRating=900)
        self.report = dict(candidate=dict(score=0, rating=0), baseline=dict(score=1, rating=900), labels=[
            dict(sample=dict(decision=3, legal=[0, 1], c=0, v=[0, 800]), baselineAction=1,
                 outcomes=[dict(score=0, rating=0), dict(score=1, rating=800)], replayVerified=True)])

    def test_local_repair_and_divergence(self):
        result = summarize(self.case, self.report)
        self.assertEqual(result['outcomeRepairs'], 1)
        self.assertEqual(result['firstCostlyPolicyDivergence']['decision'], 3)

    def test_outcome_drift_rejected(self):
        self.report['candidate']['score'] = 0.5
        with self.assertRaises(ValueError):
            summarize(self.case, self.report)

    def test_original_action_replay_rejected(self):
        self.report['labels'][0]['outcomes'][0]['score'] = 1
        with self.assertRaises(ValueError):
            summarize(self.case, self.report)

    def test_unverified_branch_rejected(self):
        self.report['labels'][0]['replayVerified'] = False
        with self.assertRaises(ValueError):
            summarize(self.case, self.report)

    def test_improvement_without_policy_divergence(self):
        self.report['labels'][0]['baselineAction'] = 0
        result = summarize(self.case, self.report)
        self.assertIsNotNone(result['firstLocalOpportunity'])
        self.assertIsNone(result['firstCostlyPolicyDivergence'])

    def test_better_third_action_does_not_blame_baseline_divergence(self):
        row = self.report['labels'][0]
        row['sample'].update(legal=[0, 1, 2], v=[0, 0, 800])
        row['outcomes'] = [dict(score=0, rating=0), dict(score=0, rating=0), dict(score=1, rating=800)]
        result = summarize(self.case, self.report)
        self.assertIsNotNone(result['firstLocalOpportunity'])
        self.assertIsNone(result['firstCostlyPolicyDivergence'])


class CurriculumMixTests(unittest.TestCase):
    def test_mix_and_contamination_guards(self):
        with tempfile.TemporaryDirectory() as folder:
            broad = Path(folder) / 'broad.jsonl'
            repair = Path(folder) / 'repair.jsonl'
            train = next(str(i) for i in range(100) if zlib.crc32(str(i).encode()) % 10 != 0)
            validation = next(str(i) for i in range(100) if zlib.crc32(str(i).encode()) % 10 == 0)
            broad.write_text('{}\n' * 3)
            repair.write_text(json.dumps({'g': validation}) + '\n')
            with self.assertRaises(ValueError):
                mix_curriculum(broad, repair)
            self.assertEqual(len(broad.read_text().splitlines()), 3)
            repair.write_text((json.dumps({'g': train}) + '\n') * 2)
            with self.assertRaises(ValueError):
                mix_curriculum(broad, repair)
            repair.write_text(json.dumps({'g': train}) + '\n')
            self.assertEqual(mix_curriculum(broad, repair)['repairPositions'], 1)
            self.assertEqual(len(broad.read_text().splitlines()), 4)
