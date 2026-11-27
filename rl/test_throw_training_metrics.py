import unittest

import numpy as np

from throw_training_metrics import conservative_actions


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
