import copy
import unittest

from audit_stochastic_cases import equivalent, targets


class StochasticCaseAuditTests(unittest.TestCase):
    def test_parity_checks_values_inputs_and_actions_with_float_tolerance(self):
        a = dict(score=1, transitions=[dict(a=1, x=[.123456789], input=dict(legal=[0, 1]))])
        b = copy.deepcopy(a)
        b['transitions'][0]['x'][0] += 1e-12
        self.assertTrue(equivalent(a, b))
        b['transitions'][0]['a'] = 0
        self.assertFalse(equivalent(a, b))
        self.assertFalse(equivalent(a, dict(a, score=0)))

    def test_probe_targets_include_early_deviations_and_later_decision_kinds(self):
        rows = [dict(a=1, input=dict(coach=0, kind=kind)) for kind in
                ['throw', 'throw', 'throw', 'throw', 'shield', 'switch']]
        self.assertEqual(targets(dict(transitions=rows)), [0, 1, 2, 4, 5])
        self.assertEqual(targets(dict(transitions=[dict(a=0, input=dict(coach=0, kind='throw'))])), [])


if __name__ == '__main__':
    unittest.main()
