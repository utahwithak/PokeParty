import copy
import tempfile
import unittest

import numpy as np

from evaluate_endgames import (conservative_choice, fit_network, policy_scores, public_key,
                               training_groups, verify_fresh_states, verify_tree)


class EndgameTests(unittest.TestCase):
    def row(self):
        leaves = [dict(path=[0], score=0, rating=0, end='lose'), dict(path=[1], score=1, rating=800, end='win')]
        return dict(nodes=[dict(path=[], legal=[0, 1], state='root')], leaves=leaves,
                    legal=[0, 1], coachAction=0, coachScore=0, coachedRootScores=[0, 1, None],
                    bestReplay=leaves[1], replays=8, prefixChecks=5)

    def test_tree_reference_and_legal_values(self):
        self.assertEqual(verify_tree(self.row()), (1, [0, 1, None]))

    def test_partial_duplicate_orphan_and_bad_replay_rejected(self):
        for mode in ['partial', 'duplicate', 'orphan', 'replay', 'control', 'count']:
            row = copy.deepcopy(self.row())
            if mode == 'partial': row['leaves'].pop()
            elif mode == 'duplicate': row['leaves'].append(row['leaves'][0])
            elif mode == 'orphan': row['leaves'].append(dict(path=[2], score=0, rating=0, end='extra'))
            elif mode == 'replay': row['bestReplay']['score'] = .5
            elif mode == 'control': row['coachScore'] = 1
            else: row['replays'] = 100
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                verify_tree(row)

    def test_nested_exhaustive_values(self):
        row = self.row()
        row['nodes'].append(dict(path=[0], legal=[0, 1], state='next'))
        row['leaves'][0:1] = [dict(path=[0, 0], score=0, rating=0, end='lose'),
                              dict(path=[0, 1], score=.5, rating=500, end='tie')]
        row['replays'] = 10
        self.assertEqual(verify_tree(row), (1, [.5, 1, None]))

    def examples(self):
        return [dict(pair=0, ownHP=hp, opponentHP=.25, publicOwnHP=hp, publicOpponentHPBar=.3,
                     ownEnergy=55, opponentEnergy=energy, legal=[0, 1, 2],
                     coachedRootScores=[0, 1 if energy == 0 else .5, 0], coachScore=0)
                for hp in [.15, .25, .35] for energy in [0, 20, 40, 60]]

    def test_hidden_energy_is_not_a_public_feature(self):
        rows = self.examples()
        self.assertEqual(public_key(rows[0]), public_key(rows[1]))
        self.assertEqual(training_groups(rows, [.15])[0][2], [0, .75, 0])

    def test_holdout_outcomes_do_not_change_fitted_weights(self):
        protocol = dict(pairs=[{}], network=dict(hidden=4, seed=4, epochs=3, batch=4, learningRate=.003))
        rows = self.examples()
        a, groups = fit_network(rows, protocol)
        for row in rows:
            if row['ownHP'] == .25 or row['opponentEnergy'] in [20, 60]:
                row['coachedRootScores'] = [1, 0, 1]
        b, other_groups = fit_network(rows, protocol)
        self.assertEqual(groups, other_groups)
        for left, right in zip(a.p, b.p):
            np.testing.assert_array_equal(left, right)

    def test_policy_report_uses_matched_coach_outcomes(self):
        rows = self.examples()
        result = policy_scores(rows, lambda _: 1)
        self.assertEqual(result['pairedGain'], .625)
        self.assertEqual(result['worsenedStates'], 0)

    def test_ties_retain_coach_instead_of_first_legal_action(self):
        self.assertEqual(conservative_choice([1, 1, 1], [0, 1, 2], 2), 2)
        self.assertEqual(conservative_choice([1, 1+1e-13, None], [0, 1], 0), 0)
        self.assertEqual(conservative_choice([0, .5, .5], [0, 1, 2], 2), 2)
        self.assertEqual(conservative_choice([0, .5, .5], [0, 1, 2], 0), 1)

    def test_strict_margin_and_legality(self):
        self.assertEqual(conservative_choice([0, .05, 100], [0, 1], 0, margin=.05), 0)
        self.assertEqual(conservative_choice([0, .051, 100], [0, 1], 0, margin=.05), 1)
        self.assertEqual(conservative_choice([.7, .6, None], [0, 1], 1), 0)
        for values, legal, coach, margin in [([0, float('nan'), None], [0, 1], 0, 0),
                                             ([0, None, None], [0, 1], 0, 0),
                                             ([0, 1, None], [0, 1], 2, 0),
                                             ([0, 1, None], [0, 1], 0, float('nan'))]:
            with self.subTest(values=values), self.assertRaises(ValueError):
                conservative_choice(values, legal, coach, margin=margin)

    def test_corrected_split_excludes_reserved_hp_and_energy(self):
        rows = self.examples()
        hp_map, energy_map = {.15: .12, .25: .22, .35: .32}, {0: 5, 20: 25, 40: 45, 60: 65}
        for row in rows:
            row['ownHP'] = row['publicOwnHP'] = hp_map[row['ownHP']]
            row['opponentEnergy'] = energy_map[row['opponentEnergy']]
        protocol = dict(pairs=[{}], network=dict(hidden=4, seed=4, epochs=3, batch=4, learningRate=.003),
                        split=dict(trainHP=[.12, .32], testHP=[.22], trainOpponentEnergy=[5, 45], testOpponentEnergy=[25, 65]))
        a, groups = fit_network(rows, protocol)
        for row in rows:
            if row['ownHP'] == .22 or row['opponentEnergy'] in [25, 65]:
                row['coachedRootScores'] = [1, 0, 1]
                row['coachScore'] = 1
        b, other_groups = fit_network(rows, protocol)
        self.assertEqual(groups, other_groups)
        self.assertEqual(len(groups), 2)
        for left, right in zip(a.p, b.p):
            np.testing.assert_array_equal(left, right)

    def test_freshness_rejects_either_public_or_simulator_overlap(self):
        old = dict(pair=0, ownHP=.15, opponentHP=.25, ownEnergy=35,
                   nodes=[dict(path=[], state='previous-root')])
        new = dict(pair=0, ownHP=.12, opponentHP=.27, ownEnergy=40,
                   nodes=[dict(path=[], state='new-root')])
        previous = dict(config=dict(pairs=[{}]), rows=[old])
        protocol = dict(pairs=[{}])
        self.assertEqual(verify_fresh_states([new], previous, protocol)['overlappingPublicRoots'], 0)
        with self.assertRaises(ValueError):
            verify_fresh_states([dict(old, nodes=new['nodes'])], previous, protocol)
        with self.assertRaises(ValueError):
            verify_fresh_states([dict(new, nodes=old['nodes'])], previous, protocol)


if __name__ == '__main__':
    unittest.main()
