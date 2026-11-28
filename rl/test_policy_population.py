import json
import tempfile
import unittest
from pathlib import Path

from policy_population import CONTEXT_FILES, load_population
from train_battler import digest


class PopulationArchiveTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.path = self.root / 'population.json'
        self.members = []
        for index in range(2):
            weight = self.root / f'weight-{index}.json'
            weight.write_text(json.dumps({'featureNames': ['energy'], 'value': index}))
            self.members.append({'name': f'player-{index}', 'chain': [{'path': weight.name, 'sha256': digest(weight)}]})
        exclusions = self.root / 'exclude.json'
        exclusions.write_text('[]\n')
        self.manifest = dict(schemaVersion=1, status='complete', members=self.members, featureNames=['energy'],
                             contextSHA256={name: 'captured' for name in CONTEXT_FILES}, margin=40,
                             exclusions=dict(path=exclusions.name, sha256=digest(exclusions)))

    def write(self):
        self.path.write_text(json.dumps(self.manifest))

    def test_valid_archive_reloads_without_original_weight_files(self):
        self.write()
        self.assertEqual(len(load_population(self.path)['members']), 2)

    def test_changed_weights_and_exclusions_fail(self):
        for name in ('weight-0.json', 'exclude.json'):
            original = (self.root / name).read_bytes()
            self.write()
            (self.root / name).write_text('{}')
            with self.assertRaises(ValueError):
                load_population(self.path)
            (self.root / name).write_bytes(original)

    def test_duplicate_policies_cannot_inflate_sampling_weight(self):
        self.members[1]['chain'] = self.members[0]['chain']
        self.write()
        with self.assertRaisesRegex(ValueError, 'duplicate policy'):
            load_population(self.path)

    def test_incompatible_feature_schema_fails_even_with_valid_hash(self):
        weight = self.root / 'weight-0.json'
        weight.write_text(json.dumps({'featureNames': ['different']}))
        self.members[0]['chain'][0]['sha256'] = digest(weight)
        self.write()
        with self.assertRaisesRegex(ValueError, 'schemas differ'):
            load_population(self.path)

    def test_paths_must_stay_inside_the_archive(self):
        self.members[0]['chain'][0]['path'] = '../outside.json'
        self.write()
        with self.assertRaises(ValueError):
            load_population(self.path)

    def test_incomplete_archive_cannot_train(self):
        self.manifest['status'] = 'building'
        self.write()
        with self.assertRaises(ValueError):
            load_population(self.path)

    def test_missing_simulator_context_is_rejected(self):
        self.manifest['contextSHA256'].pop('switch_policy.json')
        self.write()
        with self.assertRaisesRegex(ValueError, 'context'):
            load_population(self.path)
