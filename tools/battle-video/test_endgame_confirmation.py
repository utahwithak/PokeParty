import copy
import unittest

import numpy as np

from confirm_endgame_candidate import frozen_action, public_input, score_fixed_actions


class FixedNet:
    def forward(self, x):
        self.last_input = x.copy()
        return None, None, np.asarray([[.1, .9, 100, 0]])

    def fit(self, *args, **kwargs):
        raise AssertionError('confirmation must never fit')


class ConfirmationTests(unittest.TestCase):
    def example(self):
        rows = []
        for energy in [25, 65]:
            fast_score = 1 if energy == 25 else 0
            leaves = [dict(path=[0], score=fast_score, rating=int(fast_score*1000), end='fast-end'),
                      dict(path=[1], score=1, rating=800, end='charge-end')]
            rows.append(dict(pair=0, ownHP=.22, publicOwnHP=.22, opponentHP=.27, publicOpponentHPBar=.3,
                             ownEnergy=40, opponentEnergy=energy, legal=[0, 1], coachAction=0,
                             coachScore=fast_score, coachedRootScores=[fast_score, 1, None],
                             nodes=[dict(path=[], legal=[0, 1], state=f'root-{energy}')], leaves=leaves,
                             bestReplay=copy.deepcopy(leaves[1]), replays=8, prefixChecks=4))
        config = dict(pairs=[{}], ownHP=[.22], opponentHP=[.27], ownEnergy=[40], opponentEnergy=[25, 65],
                      maximumReplaysPerState=20000)
        protocol = dict(config, qualification=dict(minimumPairedGainExclusive=0, maximumNewLosses=0), modelSHA256='fixed')
        decisions = [dict(index=i, input=public_input(row), action=1) for i, row in enumerate(rows)]
        return dict(rules='gbl-2026-turns-v2', config=config, rows=rows), protocol, decisions

    def test_projection_and_action_are_isolated_from_hidden_energy_and_outcomes(self):
        packet, _, _ = self.example()
        row = packet['rows'][0]
        first = public_input(row)
        row['opponentEnergy'] = 99
        row['coachedRootScores'] = [0, 0, 1]
        row['coachScore'] = 0
        self.assertEqual(first, public_input(row))
        net = FixedNet()
        action = frozen_action(net, first, 1, dict(tieTolerance=1e-12, networkOverrideMargin=.05))
        self.assertEqual(action, 1)  # The illegal high-valued action is ignored.
        np.testing.assert_array_equal(net.last_input, [[1, .22, .4, .3]])

    def test_selector_rejects_privileged_fields(self):
        packet, _, _ = self.example()
        for name in ['opponentEnergy', 'coachScore', 'coachedRootScores']:
            observation = dict(public_input(packet['rows'][0]), **{name: 1})
            with self.subTest(name=name), self.assertRaises(ValueError):
                frozen_action(FixedNet(), observation, 1, dict(tieTolerance=1e-12, networkOverrideMargin=.05))

    def test_paired_confirmation_uses_frozen_actions(self):
        packet, protocol, decisions = self.example()
        result, overrides, _ = score_fixed_actions(packet, protocol, decisions)
        self.assertEqual(result['pairedGain'], .5)
        self.assertTrue(result['passedConfirmation'])
        self.assertEqual(result['worsenedStates'], 0)
        self.assertEqual(len(overrides), 2)

    def test_positive_average_cannot_hide_a_new_loss(self):
        packet, protocol, decisions = self.example()
        row = packet['rows'][0]
        row['coachedRootScores'][1] = .5
        row['leaves'][1]['score'] = .5
        row['bestReplay'] = copy.deepcopy(row['leaves'][0])
        result, _, _ = score_fixed_actions(packet, protocol, decisions)
        self.assertEqual(result['pairedGain'], .25)
        self.assertEqual(result['worsenedStates'], 1)
        self.assertFalse(result['passedConfirmation'])

    def test_mismatched_incomplete_and_hidden_dependent_decisions_rejected(self):
        for mode in ['count', 'input', 'energy-dependent']:
            packet, protocol, decisions = self.example()
            if mode == 'count': decisions.pop()
            elif mode == 'input': decisions[0]['input']['ownEnergy'] = 80
            else: decisions[0]['action'] = 0
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                score_fixed_actions(packet, protocol, decisions)


if __name__ == '__main__':
    unittest.main()
