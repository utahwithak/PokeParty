import copy
import unittest

from evaluate_search_teacher import (summarize, validate_episode, validate_games, audit_prior_queries,
                                     validate_confirmation, check_confirmation_actions,
                                     check_scoped_confirmation, check_opening_inputs)


class SearchTeacherTests(unittest.TestCase):
    def packet(self, depth=1):
        return dict(rulesVersion='gbl-2026-turns-v2', score=.5, searchDepth=depth,
                    followupWorlds=4, maximumQueries=2, searchQueries=2,
                    searchOverrides=1, followupSearches=12 if depth else 0,
                    searchDecisionMilliseconds=[10., 20.])

    def check(self, packet, depth=1, search=True):
        validate_episode(packet, depth=depth, queries=2, worlds=8, followup_worlds=4, search=search)

    def test_rejects_budget_overrun_and_unbounded_recursion(self):
        packet = self.packet()
        self.check(packet)
        for key, bad in [('searchQueries', 3), ('followupSearches', 49), ('searchOverrides', 3)]:
            changed = copy.deepcopy(packet)
            changed[key] = bad
            with self.assertRaises(ValueError):
                self.check(changed)

    def test_rejects_changed_baseline_and_nested_latency_double_counting(self):
        with self.assertRaisesRegex(ValueError, 'baseline'):
            self.check(self.packet(0), depth=0, search=False)
        packet = self.packet()
        packet['searchDecisionMilliseconds'].append(5)
        with self.assertRaisesRegex(ValueError, 'latency'):
            self.check(packet)
        packet = self.packet(0)
        packet['followupSearches'] = 1
        with self.assertRaisesRegex(ValueError, 'nested'):
            self.check(packet, depth=0)

    def test_summary_pairs_identical_matchups_and_exposes_adapter_drift(self):
        rows = []
        for style in ['balanced', 'pressure', 'patient', 'champion'] * 2:
            rows.append(dict(game=dict(style=style), coach=dict(score=.5), adapter=dict(score=0),
                             root=self.packet(0), nested=dict(self.packet(), score=1)))
        report = summarize(rows, 1)
        self.assertEqual(report['root']['gainVsCoach'], 0)
        self.assertEqual(report['nested']['gainVsCoach'], .5)
        self.assertEqual(report['nested']['descriptivePairedInterval95'], [.5, .5])
        self.assertEqual(report['adapterCoachOutcomeMismatches'], 8)
        self.assertEqual(report['nestedMinusRoot'], .5)

    def test_rejects_mislabeled_prior_and_resource_stream(self):
        packet = dict(self.packet(0), backlinePrior='uniform', independentPriorStreams=True)
        with self.assertRaisesRegex(ValueError, 'prior mismatch'):
            validate_episode(packet, depth=0, queries=2, worlds=8, followup_worlds=4,
                             search=True, backline_prior='rank')
        with self.assertRaisesRegex(ValueError, 'stream mismatch'):
            validate_episode(packet, depth=0, queries=2, worlds=8, followup_worlds=4,
                             search=True, independent_streams=False)

    def test_phase_validation_rejects_early_second_query_and_excess_overrides(self):
        packet = dict(self.packet(0), querySchedule='spaced', searchQueryTrace=[
            dict(clock=0, living=6), dict(clock=500, living=6)])
        kwargs = dict(depth=0, queries=2, worlds=8, followup_worlds=4, search=True, schedule='spaced')
        with self.assertRaisesRegex(ValueError, 'phase change'):
            validate_episode(packet, **kwargs)
        packet['searchQueryTrace'][1] = dict(clock=5000, living=5)
        validate_episode(packet, **kwargs)
        packet['searchQueryTrace'] = [dict(clock=80000, living=5), dict(clock=80500, living=5)]
        with self.assertRaisesRegex(ValueError, 'phase change'):
            validate_episode(packet, **kwargs)
        packet['searchQueryTrace'][1]['clock'] = 110000
        validate_episode(packet, **kwargs)
        packet['searchOverrides'] = 2
        with self.assertRaisesRegex(ValueError, 'override budget'):
            validate_episode(packet, **kwargs, max_overrides=1)

    def test_rejects_unpaired_or_duplicate_games_before_clustered_analysis(self):
        games = [dict(actor=a, style=s, teams=['a', 'b'], seed=1)
                 for a in [0, 1] for s in ['balanced', 'pressure', 'patient', 'champion']]
        validate_games(games)
        changed = copy.deepcopy(games)
        changed[0]['teams'] = ['c', 'd']
        with self.assertRaisesRegex(ValueError, 'roster'):
            validate_games(changed)
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            validate_games([games[0]] * 8)
        with self.assertRaisesRegex(ValueError, 'complete'):
            validate_games(games[:-1])

    def test_native_query_audit_rejects_confounded_or_illegal_draws(self):
        packets = {p: dict(backlinePrior=p, independentPriorStreams=True, sampledActiveEnergy=[40]*64,
                    sampledRosters=[['lead', 'top' if p != 'uniform' else 'other',
                                     'cover' if p == 'rank-coverage' else 'bench'] for _ in range(64)])
                   for p in ['uniform', 'rank', 'rank-coverage']}
        obs = dict(opponent=dict(species='lead'), opponentOthers=2)
        self.assertTrue(audit_prior_queries(packets, obs, {'top'})['matchedActiveEnergy'])
        changed = copy.deepcopy(packets)
        changed['rank']['sampledActiveEnergy'][0] = 80
        with self.assertRaisesRegex(ValueError, 'energy'):
            audit_prior_queries(changed, obs, {'top'})
        changed = copy.deepcopy(packets)
        changed['rank']['sampledRosters'][0][1] = 'lead_shadow'
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            audit_prior_queries(changed, obs, {'top'})

    def test_confirmation_requires_independent_raw_evidence_and_correct_statistics(self):
        event = dict(query=2, clock=60000, coach=0, proposed=1, legal=[0, 1], seeds=[11, 12],
                     scores=[[[0, .5]] * 32] * 2, batchMeans=[.5, .5], mean=.5, lower95=.5, accepted=True)
        packet = dict(confirmLater=True, laterConfirmations=[event],
                      searchQueryTrace=[dict(clock=0), dict(clock=60000)])
        validate_confirmation(packet, True, 10)
        for mutation in ['seed', 'statistics', 'opening', 'outcome']:
            changed = copy.deepcopy(packet)
            e = changed['laterConfirmations'][0]
            if mutation == 'seed':
                e['seeds'] = [10, 12]
            elif mutation == 'statistics':
                e['lower95'] = .6
            elif mutation == 'opening':
                e['query'] = 1
            else:
                e['scores'][0][0][1] = .7
            with self.assertRaises(ValueError):
                validate_confirmation(changed, True, 10)

    def test_gate_only_vetoes_the_fixed_later_proposal(self):
        label = dict(index=0, observation=dict(clock=0), chosen=0, y=0, c=0, legal=[0, 1], v=[0, 1])
        later = dict(label, index=10, chosen=1, y=1)
        control = dict(labels=[label, later], searchQueryTrace=[dict(clock=0), dict(clock=60000)], score=1)
        filtered = copy.deepcopy(control)
        filtered['laterConfirmations'] = [dict(proposed=1, coach=0, accepted=False)]
        filtered['labels'][1].update(chosen=0, y=0)
        filtered['score'] = 0
        check_confirmation_actions(control, filtered)
        changed = copy.deepcopy(filtered)
        changed['labels'][0]['chosen'] = 1
        with self.assertRaisesRegex(ValueError, 'opening'):
            check_confirmation_actions(control, changed)
        changed = copy.deepcopy(filtered)
        changed['laterConfirmations'][0]['proposed'] = 2
        with self.assertRaisesRegex(ValueError, 'new proposal'):
            check_confirmation_actions(control, changed)
        changed = copy.deepcopy(filtered)
        changed['labels'][1]['v'] = [.5, 1]
        with self.assertRaisesRegex(ValueError, 'proposal input'):
            check_confirmation_actions(control, changed)

    def test_no_later_query_requires_no_later_gate_and_same_outcome(self):
        label = dict(index=0, chosen=0, y=0, c=0)
        control = dict(labels=[label], searchQueryTrace=[dict(clock=0)], score=1)
        filtered = dict(copy.deepcopy(control), laterConfirmations=[])
        check_confirmation_actions(control, filtered)
        filtered['score'] = 0
        with self.assertRaisesRegex(ValueError, 'unreached'):
            check_confirmation_actions(control, filtered)
        filtered['score'] = 1
        filtered['laterConfirmations'] = [dict(query=2)]
        with self.assertRaisesRegex(ValueError, 'unreached'):
            check_confirmation_actions(control, filtered)

    def scoped_packet(self):
        label = dict(index=0, observation=dict(clock=0), chosen=0, y=0, c=0, legal=[0, 1], v=[0, .5])
        return dict(confirmOpening=True, confirmLater=False, searchQueries=2, searchProposals=[1, 1],
                    labels=[label, dict(copy.deepcopy(label), index=10, chosen=1, y=1)],
                    searchQueryTrace=[dict(clock=0), dict(clock=60000)],
                    laterConfirmations=[dict(query=1, proposed=1, coach=0, legal=[0, 1], accepted=False)])

    def test_opening_veto_preserves_frozen_proposal_and_later_ungated_action(self):
        packet = self.scoped_packet()
        check_scoped_confirmation(packet)
        for mutation in ['proposal', 'missing', 'reselect', 'later']:
            changed = copy.deepcopy(packet)
            if mutation == 'proposal':
                changed['searchProposals'][0] = 0
            elif mutation == 'missing':
                changed['laterConfirmations'] = []
            elif mutation == 'reselect':
                changed['laterConfirmations'][0]['proposed'] = 0
            else:
                changed['labels'][1]['chosen'] = 0
            with self.assertRaises(ValueError):
                check_scoped_confirmation(changed)
        packet['confirmLater'] = True
        packet['laterConfirmations'].append(dict(query=2, proposed=1, coach=0, legal=[0, 1], accepted=False))
        packet['labels'][1].update(chosen=0, y=0)
        check_scoped_confirmation(packet)

    def test_opening_veto_allows_later_state_divergence_only_after_changed_action(self):
        filtered = self.scoped_packet()
        control = copy.deepcopy(filtered)
        control['labels'][0].update(chosen=1, y=1)
        filtered['labels'][1]['observation']['clock'] = 61000
        filtered['searchQueryTrace'][1]['clock'] = 61000
        check_opening_inputs(control, filtered)
        control['labels'][0].update(chosen=0, y=0)
        with self.assertRaisesRegex(ValueError, 'schedule'):
            check_opening_inputs(control, filtered)
        filtered['labels'][0]['v'] = [0, 1]
        with self.assertRaisesRegex(ValueError, 'input'):
            check_opening_inputs(control, filtered)

    def test_confirmation_scopes_reject_duplicate_and_disabled_events(self):
        event = dict(query=1, clock=0, coach=0, proposed=1, legal=[0, 1], seeds=[11, 12],
                     scores=[[[0, .5]] * 32] * 2, batchMeans=[.5, .5], mean=.5, lower95=.5, accepted=True)
        packet = dict(confirmLater=False, confirmOpening=True, laterConfirmations=[event],
                      searchQueryTrace=[dict(clock=0), dict(clock=60000)])
        validate_confirmation(packet, False, 10, opening=True)
        packet['laterConfirmations'].append(copy.deepcopy(event))
        with self.assertRaisesRegex(ValueError, 'budget'):
            validate_confirmation(packet, False, 10, opening=True)
        packet['laterConfirmations'] = [dict(event, query=2, clock=60000)]
        with self.assertRaisesRegex(ValueError, 'scope'):
            validate_confirmation(packet, False, 10, opening=True)


if __name__ == '__main__':
    unittest.main()
