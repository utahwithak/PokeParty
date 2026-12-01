import json
from pathlib import Path
import tempfile
import unittest

import numpy as np

from coach_iteration import Net
from selective_coach_training import bootstrap_weights, ensemble, paired_interval, splits


class SelectiveTrainingTests(unittest.TestCase):
    def test_exported_ensemble_preserves_mean_predictions_after_native_format_roundtrip(self):
        nets = [Net(['one', 'two'], hidden=h, seed=h) for h in [3, 5, 7]]
        x = np.random.default_rng(1).normal(size=(40, 2))
        expected = np.mean([net.forward(x)[2] for net in nets], axis=0)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'model.json'
            ensemble(nets).save(path, 'ensemble')
            np.testing.assert_allclose(Net.load(path).forward(x)[2], expected, atol=1e-12)

    def test_ensemble_rejects_incompatible_schemas(self):
        with self.assertRaisesRegex(ValueError, 'schemas differ'):
            ensemble([Net(['a']), Net(['b'])])

    def test_all_decisions_from_one_game_stay_in_one_stable_partition(self):
        groups = np.repeat(np.arange(1000), 4)
        parts = splits(groups, 17)
        membership = np.stack(parts).astype(int)
        np.testing.assert_array_equal(membership.sum(axis=0), np.ones(len(groups)))
        for part in parts:
            self.assertTrue(part.any())
            for group in np.unique(groups):
                self.assertEqual(len(set(part[groups == group])), 1)
        extended = splits(np.concatenate([groups, np.arange(1000, 1500)]), 17)
        for before, after in zip(parts, extended):
            np.testing.assert_array_equal(before, after[:len(groups)])

    def test_bootstrap_resamples_games_instead_of_individual_decisions(self):
        groups = np.repeat(np.arange(100), 5)
        weights = bootstrap_weights(groups, 12).reshape(100, 5)
        self.assertEqual(weights[:, 0].sum(), 100)
        self.assertTrue((weights == weights[:, :1]).all())
        self.assertTrue((weights == 0).any())
        self.assertTrue((weights > 1).any())

    def test_paired_intervals_preserve_matchups_and_reject_different_inputs(self):
        with tempfile.TemporaryDirectory() as directory:
            a, b = [Path(directory) / n for n in ['candidate.json', 'coach.json']]
            games = [dict(teams=[i, 100+i], seed=i+1, actor=actor, style=style, score=.5)
                     for i in range(20) for actor in [0, 1] for style in ['a', 'b', 'c', 'd']]
            b.write_text(json.dumps(dict(games=games)))
            changed = [dict(g, score=1) for g in games]
            a.write_text(json.dumps(dict(games=changed)))
            interval = paired_interval(a, b, 1)
            self.assertEqual(interval['matchups'], 20)
            self.assertEqual(interval['mean'], .5)
            self.assertEqual(interval['lower95'], .5)
            changed[0]['seed'] = 999
            a.write_text(json.dumps(dict(games=changed)))
            with self.assertRaisesRegex(ValueError, 'not paired'):
                paired_interval(a, b, 1)


if __name__ == '__main__':
    unittest.main()
