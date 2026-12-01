import copy
import unittest

from audit_phase_switches import behavior, check_later_prefix, check_reconstruction, summarize


class PhaseSwitchAuditTests(unittest.TestCase):
    def packet(self):
        return dict(score=1, labels=[
            dict(index=0, observation=dict(clock=0), chosen=1, c=0, legal=[0, 1], x=[1], v=[0, 1]),
            dict(index=40, observation=dict(clock=60000), chosen=1, c=0, legal=[0, 1], x=[2], v=[0, 1])],
            featureNames=['public'], searchQueryTrace=[dict(clock=0), dict(clock=60000)],
            querySchedule='spaced', forcedApplied=[0, 40])

    def test_requires_same_opening_and_later_public_state(self):
        candidate = self.packet()
        baseline = copy.deepcopy(candidate)
        baseline['labels'][1]['chosen'] = 0
        check_later_prefix(candidate, baseline, [], [])
        baseline['labels'][0]['chosen'] = 0
        with self.assertRaisesRegex(ValueError, 'opening'):
            check_later_prefix(candidate, baseline, [], [])
        baseline = copy.deepcopy(candidate)
        baseline['labels'][1]['observation']['clock'] = 60500
        with self.assertRaisesRegex(ValueError, 'later decision state'):
            check_later_prefix(candidate, baseline, [], [])

    def test_rejects_private_prefix_mismatch_and_wrong_coach_action(self):
        candidate = self.packet()
        baseline = copy.deepcopy(candidate)
        baseline['labels'][1]['chosen'] = 0
        with self.assertRaisesRegex(ValueError, 'event prefix'):
            check_later_prefix(candidate, baseline, [dict(clock=500, event='field')], [])
        baseline['labels'][1]['chosen'] = 1
        with self.assertRaisesRegex(ValueError, 'coach action'):
            check_later_prefix(candidate, baseline, [], [])

    def test_noop_and_reconstruction_require_score_events_and_forced_indices(self):
        packet = self.packet()
        check_reconstruction(packet, packet, [], [], [0, 40])
        changed = copy.deepcopy(packet)
        changed['forcedApplied'] = [0]
        with self.assertRaisesRegex(ValueError, 'not applied'):
            check_reconstruction(changed, packet, [], [], [0, 40])
        changed = copy.deepcopy(packet)
        changed['score'] = 0
        with self.assertRaisesRegex(ValueError, 'behavior'):
            check_reconstruction(changed, packet, [], [], [0, 40])
        with self.assertRaisesRegex(ValueError, 'behavior'):
            check_reconstruction(packet, packet, [dict(clock=65000)], [], [0, 40])
        changed = dict(packet, searchDecisionMilliseconds=[123])
        self.assertEqual(behavior(packet), behavior(changed))

    def test_summary_counts_actual_later_substitutions_not_opening_wins(self):
        entries = [dict(case=i, style='balanced', laterChanged=True, decisionType='stay-to-switch', isolatedGain=g)
                   for i, g in enumerate([1, -.5, 0])]
        entries.append(dict(case=3, style='patient', laterChanged=False))
        report = summarize(entries)
        self.assertEqual((report['games'], report['changed'], report['helped'], report['hurt'], report['unchangedOutcome']),
                         (4, 3, 1, 1, 1))
        self.assertEqual(report['summedScoreDifference'], .5)


if __name__ == '__main__':
    unittest.main()
