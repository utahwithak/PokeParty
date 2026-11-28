import unittest
import zlib

import numpy as np

from throw_training_metrics import conservative_actions, validation_split


class ValidationSplitTests(unittest.TestCase):
    def test_pair_default_preserves_existing_partition(self):
        keys = [str(i) for i in range(100)]
        train, validation = validation_split(keys)
        expected = np.array([zlib.crc32(k.encode()) % 10 == 0 for k in keys])
        np.testing.assert_array_equal(validation, expected)
        np.testing.assert_array_equal(train, ~expected)

    def test_rosters_cannot_cross_training_and_validation_even_with_reordered_members(self):
        rosters = [f'a{i}+b{i}+c{i}' for i in range(100)]
        held = [r for r in rosters if zlib.crc32(r.encode()) % 10 == 0]
        seen = [r for r in rosters if zlib.crc32(r.encode()) % 10 != 0]
        reverse = lambda roster: '+'.join(reversed(roster.split('+')))
        keys = [f'{seen[0]} vs {seen[1]}', f'{held[0]} vs {held[1]}',
                f'{reverse(held[0])} vs {seen[0]}', f'{seen[0]} vs {reverse(held[1])}',
                f'{reverse(held[1])} vs {reverse(held[0])}']
        train, validation = validation_split(keys, 'roster')
        np.testing.assert_array_equal(train, [True, False, False, False, False])
        np.testing.assert_array_equal(validation, [False, True, False, False, True])
        training_rosters = {tuple(sorted(r.split('+'))) for k, use in zip(keys, train) if use for r in k.split(' vs ')}
        validation_rosters = {tuple(sorted(r.split('+'))) for k, use in zip(keys, validation) if use for r in k.split(' vs ')}
        self.assertFalse(training_rosters & validation_rosters)

    def test_unknown_provenance_and_invalid_modes_fail(self):
        for key in ['reviewed-matchup', 'a+b vs c+d+e', 'a+a+b vs c+d+e', 'a+b+ vs c+d+e']:
            with self.assertRaises(ValueError):
                validation_split([key], 'roster')
        with self.assertRaises(ValueError):
            validation_split(['anything'], 'invalid')


class ConservativeSelectionTests(unittest.TestCase):
    def test_small_improvements_keep_the_base_choice(self):
        q = np.array([[0.1, 0.3, 0.2], [0.1, 0.7, 0.2]])
        result = conservative_actions(q, np.ones_like(q), np.array([0, 0]), 40)
        np.testing.assert_array_equal(result, [0, 1])

    def test_exact_margin_does_not_override_matching_swift_strict_comparison(self):
        q = np.array([[0.0, 0.5, 0.0]])
        np.testing.assert_array_equal(conservative_actions(q, np.ones_like(q), np.array([0]), 50), [0])

    def test_illegal_high_value_action_cannot_win(self):
        q = np.array([[0.0, 100.0, 1.0]])
        np.testing.assert_array_equal(conservative_actions(q, np.array([[1, 0, 1]]), np.array([0]), 40), [2])

    def test_base_need_not_be_the_hold_action(self):
        q = np.array([[0.7, 0.0, 0.5]])
        np.testing.assert_array_equal(conservative_actions(q, np.ones_like(q), np.array([2]), 40), [2])

    def test_nonfinite_values_and_illegal_base_fail_closed(self):
        with self.assertRaises(ValueError):
            conservative_actions(np.array([[0.0, np.nan, 0.0]]), np.ones((1, 3)), np.array([0]), 40)
        with self.assertRaises(ValueError):
            conservative_actions(np.zeros((1, 3)), np.array([[0, 1, 1]]), np.array([0]), 40)


if __name__ == "__main__":
    unittest.main()


class BaseAdvantageTests(unittest.TestCase):
    def test_gradient_matches_finite_differences_and_ignores_illegal_actions(self):
        from throw_training_metrics import base_advantage_loss
        q = np.array([[.3, -.2, .8], [.1, .6, .4]])
        target = np.array([[1., 0., 2.], [1., 2., 0.]])
        mask = np.array([[1, 0, 1], [1, 1, 1]])
        base = np.array([0, 1])
        _, gradient = base_advantage_loss(q, target, mask, base)
        numerical = np.zeros_like(q)
        for index in np.ndindex(q.shape):
            left, right = q.copy(), q.copy()
            left[index] -= 1e-6
            right[index] += 1e-6
            numerical[index] = (base_advantage_loss(right, target, mask, base)[0] -
                                base_advantage_loss(left, target, mask, base)[0]) / 2e-6
        np.testing.assert_allclose(gradient, numerical, atol=1e-8)
        self.assertEqual(gradient[0, 1], 0)
        np.testing.assert_allclose(gradient.sum(axis=1), 0, atol=1e-10)

    def test_only_relative_values_matter(self):
        from throw_training_metrics import base_advantage_loss
        q, target = np.array([[.1, .5, .8]]), np.array([[1., 2., 3.]])
        original = base_advantage_loss(q, target, np.ones_like(q), np.array([1]))
        shifted = base_advantage_loss(q + 100, target - 20, np.ones_like(q), np.array([1]))
        self.assertAlmostEqual(original[0], shifted[0])
        np.testing.assert_allclose(original[1], shifted[1])

    def test_override_audit_counts_beneficial_harmful_and_abstention(self):
        from throw_training_metrics import override_metrics
        q = np.array([[0., 1., 0.], [0., 1., 0.], [0., .1, 0.]])
        result = override_metrics(q, np.ones_like(q), np.zeros(3, dtype=int),
                                  np.array([[100, 200, 0], [200, 0, 0], [100, 200, 0]]), 40)
        self.assertEqual(result['overrides'], 2)
        self.assertEqual(result['helpfulOverrides'], 1)
        self.assertEqual(result['harmfulOverrides'], 1)
        self.assertAlmostEqual(result['meanGainRating'], -100 / 3)

    def test_illegal_base_and_no_alternatives_fail(self):
        from throw_training_metrics import base_advantage_loss
        for mask in [np.array([[0, 1, 1]]), np.array([[1, 0, 0]])]:
            with self.assertRaises(ValueError):
                base_advantage_loss(np.zeros((1, 3)), np.zeros((1, 3)), mask, np.array([0]))

    def test_zero_output_checkpoint_preserves_every_legal_base_action(self):
        q = np.zeros((3, 3))
        mask = np.array([[1, 1, 0], [1, 1, 1], [1, 0, 1]])
        base = np.array([0, 1, 2])
        np.testing.assert_array_equal(conservative_actions(q, mask, base, 40), base)
