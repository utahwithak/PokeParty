import unittest

from audit_policy_actions import action_counts


def transition(kind, action, *, mandatory=False, energy=100, shields=2):
    return dict(a=action, input=dict(kind=kind, legal=[0, 1, 2] if kind != 'shield' else [0, 1],
                                    observation=dict(own=[dict(charged=['cheap', 'expensive'], energy=energy)],
                                                     active=0, mandatory=mandatory, opponentShields=shields)))


class PolicyActionTests(unittest.TestCase):
    def test_separates_holds_cheap_throws_shield_choices_and_forced_switches(self):
        rows = [transition('throw', 0), transition('throw', 1), transition('throw', 2),
                transition('shield', 0), transition('shield', 1), transition('switch', 0),
                transition('switch', 1), transition('switch', 2, mandatory=True)]
        report = action_counts([dict(transitions=rows)], dict(moves=[dict(moveId='cheap', energy=35),
                                                                  dict(moveId='expensive', energy=65)]))
        self.assertEqual(report['throwDecisions'], 3)
        self.assertEqual(report['holdsWhileChargedReady'], 1)
        self.assertEqual(report['chargedMoves'], 2)
        self.assertEqual(report['cheaperMoveWithExpensiveReadyAndShields'], 1)
        self.assertEqual(report['shieldDecisions'], 2)
        self.assertEqual(report['shields'], 1)
        self.assertEqual(report['voluntarySwitchDecisions'], 2)
        self.assertEqual(report['voluntarySwitches'], 1)
        self.assertEqual(report['forcedReplacementChoices'], 1)
        self.assertEqual(report['forcedReplacements'], 1)

    def test_cheap_moves_without_energy_for_expensive_or_without_shields_are_not_bait_candidates(self):
        rows = [transition('throw', 1, energy=35), transition('throw', 1, shields=0)]
        report = action_counts([dict(transitions=rows)], dict(moves=[dict(moveId='cheap', energy=35),
                                                                  dict(moveId='expensive', energy=65)]))
        self.assertEqual(report['cheaperMoveWithExpensiveReadyAndShields'], 0)

    def test_rejects_illegal_recorded_actions(self):
        with self.assertRaisesRegex(ValueError, 'illegal action'):
            action_counts([dict(transitions=[transition('shield', 2)])], dict(moves=[]))


if __name__ == '__main__':
    unittest.main()
