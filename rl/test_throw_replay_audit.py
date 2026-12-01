import copy
import unittest

import numpy as np

from audit_throw_replay import check_controls, compare_labels, summarize


class FixedNet:
    names = ['feature']

    def forward(self, x):
        return None, None, np.tile([.2, .5, 100., 0.], (len(x), 1))


def paired():
    row = dict(x=[1.], kind='throw', legal=[0, 1], base=0, clock=2000, q=[1., 0., None])
    exact = dict(prefixMismatches=0, score=1., featureNames=['feature'], labels=[row])
    worlds = copy.deepcopy(exact)
    worlds['labels'][0]['q'] = [.4, .7, None]
    return exact, worlds


class ThrowReplayAuditTests(unittest.TestCase):
    def test_world_improvement_can_be_an_exact_loss_and_illegal_actions_are_ignored(self):
        exact, worlds = paired()
        rows = compare_labels(exact, worlds, FixedNet(), .04)
        self.assertEqual(rows[0]['candidate'], 1)
        self.assertTrue(rows[0]['override'])
        self.assertAlmostEqual(rows[0]['worldGain'], .3)
        self.assertEqual(rows[0]['exactGain'], -1.)

    def test_below_margin_is_not_counted_as_a_policy_override(self):
        exact, worlds = paired()
        self.assertFalse(compare_labels(exact, worlds, FixedNet(), .4)[0]['override'])

    def test_mismatched_prefix_baseline_schema_decisions_or_outcomes_are_rejected(self):
        for mutation in ['prefix', 'score', 'schema', 'count', 'features', 'kind', 'missing', 'nonfinite']:
            exact, worlds = paired()
            if mutation == 'prefix':
                exact['prefixMismatches'] = 1
            elif mutation == 'score':
                worlds['score'] = 0
            elif mutation == 'schema':
                worlds['featureNames'] = ['other']
            elif mutation == 'count':
                worlds['labels'] = []
            elif mutation == 'features':
                worlds['labels'][0]['x'] = [2.]
            elif mutation == 'kind':
                exact['labels'][0]['kind'] = worlds['labels'][0]['kind'] = 'shield'
            elif mutation == 'missing':
                exact['labels'][0]['q'][1] = None
            else:
                worlds['labels'][0]['q'][1] = float('nan')
            with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                compare_labels(exact, worlds, FixedNet(), .04)

    def test_zero_and_single_override_controls_are_enforced(self):
        check_controls(.5, dict(score=.5, policyOverrides=0), dict(policyOverrides=1))
        with self.assertRaisesRegex(ValueError, 'baseline'):
            check_controls(.5, dict(score=0, policyOverrides=0), dict(policyOverrides=1))
        with self.assertRaisesRegex(ValueError, 'budget'):
            check_controls(.5, dict(score=.5, policyOverrides=0), dict(policyOverrides=2))

    def test_summary_separates_label_gains_from_complete_battle_scores(self):
        exact, worlds = paired()
        comparisons = compare_labels(exact, worlds, FixedNet(), .04)
        cases = [dict(game=dict(style='pressure'), baseline=1., zero=1., single=0., repeated=0.,
                      singleOverrides=1, repeatedOverrides=5, comparisons=comparisons),
                 dict(game=dict(style='patient'), baseline=0., zero=0., single=1., repeated=0.,
                      singleOverrides=1, repeatedOverrides=3, comparisons=[])]
        result = summarize(cases)
        self.assertEqual(result['sampledDecisions'], 1)
        self.assertEqual(result['sampledOverrides'], 1)
        self.assertEqual(result['negativeExactOverrides'], 1)
        self.assertAlmostEqual(result['worldGain'], .3)
        self.assertEqual(result['exactGain'], -1.)
        self.assertEqual(result['policies']['single']['delta'], 0)
        self.assertEqual(result['policies']['repeated']['delta'], -.5)
        self.assertEqual(result['repeatedOverrides'], 8)

    def test_no_sampled_overrides_has_no_estimated_gain(self):
        case = dict(game=dict(style='pressure'), baseline=1., zero=1., single=1., repeated=1.,
                    singleOverrides=0, repeatedOverrides=0, comparisons=[])
        result = summarize([case])
        self.assertIsNone(result['exactGain'])
        self.assertEqual(result['sampledOverrides'], 0)


if __name__ == '__main__':
    unittest.main()
