import copy
import unittest

from audit_public_tracker import check_samples


def opponent(name, energy=20, seen=None):
    return dict(name=name, seenMoves=seen or [], hypotheses=[
        dict(fastMove='Tackle', probability=1, lowEnergy=energy, highEnergy=energy + 5)])


class PublicTrackerAuditTests(unittest.TestCase):
    def setUp(self):
        self.samples = [
            dict(clock=0, event='field', active='A', opponents=[opponent('A')]),
            dict(clock=1000, event='field', active='B', opponents=[opponent('A'), opponent('B')]),
            dict(clock=2000, event='opponentChargeResolved', active='B',
                 opponents=[opponent('A'), opponent('B', 0, ['Body Slam'])]),
        ]

    def test_valid_public_history_preserves_bench(self):
        self.assertEqual(check_samples(self.samples)['benchChecks'], 1)
        self.assertEqual(check_samples(self.samples)['resolvedOpponentCharges'], 1)

    def test_rejects_benched_energy_drift(self):
        self.samples[-1]['opponents'][0] = opponent('A', 30)
        with self.assertRaisesRegex(ValueError, 'benched'):
            check_samples(self.samples)

    def test_rejects_impossible_energy_bounds(self):
        self.samples[-1]['opponents'][1]['hypotheses'][0]['highEnergy'] = 101
        with self.assertRaisesRegex(ValueError, 'bounds'):
            check_samples(self.samples)

    def test_rejects_unnormalized_hypotheses(self):
        self.samples[0]['opponents'][0]['hypotheses'][0]['probability'] = .4
        with self.assertRaisesRegex(ValueError, 'unnormalized'):
            check_samples(self.samples)

    def test_rejects_missing_banner_settlement(self):
        samples = copy.deepcopy(self.samples)
        samples[-1]['opponents'][1]['seenMoves'] = []
        with self.assertRaisesRegex(ValueError, 'banner'):
            check_samples(samples)


if __name__ == '__main__':
    unittest.main()
