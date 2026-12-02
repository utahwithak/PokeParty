import json
from pathlib import Path
import unittest

from mechanics_endgames import FEATURE_NAMES, features, gated_choice, groups, verify_mechanics_against_trees

SIDE = dict(maxHP=140, fastDamage=4, fastEnergy=8, fastTurns=2, chargedDamage=[40, 80], chargedEnergy=[35, 55],
            chargedSelfAttackBuff=[0, 0], chargedOpponentDefenseBuff=[0, 0])
MECHANICS = [dict(own=SIDE, opponent=dict(SIDE, maxHP=150))]
SELECTION = dict(tieTolerance=1e-12, meanAdvantageMargin=.05, worstCaseDeltaFloor=-.25)


def row(energy, scores, coach=0):
    return dict(pair=0, ownHP=.3, publicOwnHP=.3, opponentHP=.3, publicOpponentHPBar=.3, ownEnergy=40,
                opponentEnergy=energy, legal=[0, 1], coachAction=coach, coachScore=scores[coach],
                coachedRootScores=scores, nodes=[], leaves=[])


class MechanicsTests(unittest.TestCase):
    def observation(self):
        return dict(pair=0, ownHP=.3, opponentHP=.3, ownEnergy=40, legal=[0, 1], coachAction=0)

    def test_features_match_schema_and_reject_privileged_fields(self):
        self.assertEqual(len(features(self.observation(), MECHANICS[0])), len(FEATURE_NAMES))
        for name in ['opponentEnergy', 'coachScore', 'coachedRootScores']:
            with self.subTest(name=name), self.assertRaises(ValueError):
                features(dict(self.observation(), **{name: 1}), MECHANICS[0])

    def test_ko_bounds_follow_the_hp_bar_interval(self):
        x = dict(zip(FEATURE_NAMES, features(self.observation(), MECHANICS[0])))
        # Bar 0.3 of 150 HP → true HP in [37.5, 52.5]: 40 may KO, 80 surely does.
        self.assertEqual((x['slot0_possible_ko'], x['slot0_certain_ko']), (1, 0))
        self.assertEqual((x['slot1_possible_ko'], x['slot1_certain_ko']), (1, 1))
        self.assertEqual(x['slot1_fast_to_afford'], .2)

    def test_worst_case_target_is_paired_against_the_coach(self):
        [g] = groups([row(10, [1, 1, None]), row(30, [1, 0, None]), row(50, [0, 0, None])], MECHANICS, 'test')
        self.assertEqual(g['worst'], [0, -1, None])
        self.assertAlmostEqual(g['mean'][1], 1/3)

    def test_hidden_dependent_public_input_rejected(self):
        with self.assertRaises(ValueError):
            groups([row(10, [1, 1, None]), row(30, [1, 0, None], coach=1)], MECHANICS, 'test')

    def test_gate_requires_mean_margin_and_worst_case_floor(self):
        o = self.observation()
        self.assertEqual(gated_choice(dict(mean=[.4, .5, 9], worst=[0, 0, 0]), o, SELECTION), 1)
        self.assertEqual(gated_choice(dict(mean=[.4, .5, 9], worst=[0, -.3, 0]), o, SELECTION), 0)
        self.assertEqual(gated_choice(dict(mean=[.4, .44, 9], worst=[0, 0, 0]), o, SELECTION), 0)

    def test_frozen_regression_fixtures_are_unsafe_overrides(self):
        fixture_path = Path(__file__).with_name('reviews').joinpath('endgame-regression-fixtures-003.json')
        if not fixture_path.exists():
            self.skipTest('Local review artifacts are not included in the repository')
        fixtures = json.loads(fixture_path.read_text())
        self.assertEqual(len(fixtures['fixtures']), 3)
        for fixture in fixtures['fixtures']:
            coach, frozen = fixture['observation']['coachAction'], fixture['frozenAction']
            deltas = [o['coachedRootScores'][frozen]-o['coachedRootScores'][coach] for o in fixture['outcomes']]
            self.assertLessEqual(max(deltas), 0)
            self.assertLess(min(deltas), 0)

    def test_mechanics_check_flags_unexplained_damage(self):
        packet = dict(rows=[dict(pair=0, nodes=[dict(path=[], state='1:0:50,0,0,[0, 0];50,0,0,[0, 0]:[]'),
                                                dict(path=[0], state='2:500:46,8,0,[0, 0];45,8,0,[0, 0]:[]')])])
        self.assertEqual(verify_mechanics_against_trees(packet, MECHANICS), 1)  # 5 is not a multiple of 4.


if __name__ == '__main__':
    unittest.main()
