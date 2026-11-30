import copy
import unittest

from audit_tracked_search import check_alignment, check_continuations, check_draws, trajectory


class TrackedSearchAuditTests(unittest.TestCase):
    def setUp(self):
        self.game_master = dict(pokemon=[dict(speciesId='a', speciesName='Alpha', fastMoves=['SLOW'])],
                                moves=[dict(moveId='SLOW', name='Slow')])
        candidate = dict(move=dict(name='Slow', duration=2, energyGain=8), lowBase=10, highBase=18)
        self.observation = dict(clock=5500, trackerMemory=dict(state=dict(active=0, runningSince=1,
            pokemon=[dict(name='Alpha', candidates=[candidate])])) )
        self.draw = dict(species='a', fast='SLOW', energy=30, lowEnergy=26, highEnergy=42, probability=1)

    def test_active_draw_uses_original_running_clock(self):
        self.assertEqual(check_draws(self.observation, [self.draw], self.game_master), dict(draws=1, benchDraws=0))

    def test_public_observer_must_match_current_visible_opponent(self):
        self.observation['opponent'] = dict(species='a')
        check_alignment(self.observation, self.game_master)
        self.observation['trackerMemory']['state']['pokemon'][0]['name'] = 'Beta'
        with self.assertRaisesRegex(ValueError, 'lags'):
            check_alignment(self.observation, self.game_master)
        self.observation['trackerMemory']['state'].pop('active')
        with self.assertRaisesRegex(ValueError, 'lags'):
            check_alignment(self.observation, self.game_master)

    def test_hidden_buttons_stop_accrual_at_hide_not_query_time(self):
        self.observation['trackerMemory']['state']['hiddenAt'] = 2
        self.draw.update(energy=12, lowEnergy=10, highEnergy=26)
        self.assertEqual(check_draws(self.observation, [self.draw], self.game_master)['draws'], 1)

    def test_benched_draw_uses_banked_candidate_resources(self):
        self.observation['trackerMemory']['state']['active'] = 1
        self.draw.update(energy=12, lowEnergy=10, highEnergy=18)
        self.assertEqual(check_draws(self.observation, [self.draw], self.game_master)['benchDraws'], 1)

    def test_rejects_energy_range_from_different_fast_hypothesis(self):
        self.draw.update(energy=40, lowEnergy=20, highEnergy=50)
        with self.assertRaisesRegex(ValueError, 'coupling'):
            check_draws(self.observation, [self.draw], self.game_master)

    def test_rejects_energy_outside_correct_bounds(self):
        self.draw['energy'] = 99
        with self.assertRaisesRegex(ValueError, 'coupling'):
            check_draws(self.observation, [self.draw], self.game_master)

    def test_rejects_unknown_or_illegal_fast_move(self):
        self.game_master['pokemon'][0]['fastMoves'] = []
        with self.assertRaisesRegex(ValueError, 'legal'):
            check_draws(self.observation, [self.draw], self.game_master)

    def test_requires_sampling_coverage(self):
        with self.assertRaisesRegex(ValueError, 'exercise'):
            check_draws(self.observation, [], self.game_master)

    def test_continuation_controls_require_coverage_and_keep_reference_fixed(self):
        styles = ['balanced', 'pressure', 'patient', 'champion'] * 2
        check_continuations(styles, 8, 'mixture')
        check_continuations(['champion'] * 8, 8, 'reference')
        with self.assertRaisesRegex(ValueError, 'missing'):
            check_continuations(styles[:-1], 8, 'mixture')
        with self.assertRaisesRegex(ValueError, 'balanced'):
            check_continuations(['champion'] * 8, 8, 'mixture')
        with self.assertRaisesRegex(ValueError, 'default'):
            check_continuations(styles, 8, 'reference')

    def test_trajectory_ignores_targets_but_preserves_executed_behavior(self):
        original = dict(score=1, labels=[dict(index=0, observation=dict(clock=500), x=[1], legal=[0, 1],
                                            c=0, chosen=0, v=[0, 1], y=1)])
        tracked = copy.deepcopy(original)
        tracked['labels'][0].update(v=[1, 0], y=0)
        tracked['labels'][0]['observation']['trackerMemory'] = dict(public='memory')
        self.assertEqual(trajectory(original), trajectory(tracked))
        tracked['labels'][0]['chosen'] = 1
        self.assertNotEqual(trajectory(original), trajectory(tracked))
        self.assertIn('trackerMemory', tracked['labels'][0]['observation'])


if __name__ == '__main__':
    unittest.main()
