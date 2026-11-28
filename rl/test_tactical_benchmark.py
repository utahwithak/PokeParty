import copy
import unittest

from tactical_benchmark import select_cases, summarize, validate_result


class TacticalBenchmarkTests(unittest.TestCase):
    def setUp(self):
        self.case = dict(baseline=dict(score=0, rating=100))
        search = dict(best=dict(score=0, rating=100), script=[], decisions=[], rollouts=1,
                      completedDepth=1, budgetExhausted=False, replayVerified=True)
        self.report = dict(information='privileged diagnostic', baseline=dict(outcome=self.case['baseline'], decisions=[]),
                           originalChoiceChecks=0, depth=3, budgetPerCategory=10,
                           searches={k: copy.deepcopy(search) for k in ['throw', 'shield', 'switch', 'combined']})

    def test_saved_interventions_are_legal_and_category_specific(self):
        row = self.report['searches']['shield']
        row.update(best=dict(score=1, rating=800), script=[dict(index=0, kind='shield', action=1)],
                   decisions=[dict(index=0, kind='shield', legal=[0, 1], chosen=1)])
        validate_result(self.case, self.report)
        result = summarize([self.report])
        self.assertEqual(result['shield']['wins'], 1)
        self.assertEqual(result['shield']['meanRatingGain'], 700)
        row['script'][0]['kind'] = 'throw'
        with self.assertRaisesRegex(ValueError, 'category intervention'):
            validate_result(self.case, self.report)

    def test_replay_budget_baseline_and_trace_guards(self):
        for change in [lambda r: r['baseline']['outcome'].update(rating=99),
                       lambda r: r.update(originalChoiceChecks=1),
                       lambda r: r['searches']['throw'].update(rollouts=11),
                       lambda r: r['searches']['throw'].update(replayVerified=False),
                       lambda r: r['searches']['throw']['best'].update(rating=99),
                       lambda r: r['searches'].pop('switch')]:
            report = copy.deepcopy(self.report)
            change(report)
            with self.assertRaises(ValueError):
                validate_result(self.case, report)

    def test_changed_action_must_agree_with_replayed_trace(self):
        row = self.report['searches']['combined']
        row.update(script=[dict(index=0, kind='switch', action=2)],
                   decisions=[dict(index=0, kind='switch', legal=[0, 1], chosen=1)])
        with self.assertRaisesRegex(ValueError, 'disagrees'):
            validate_result(self.case, self.report)

    def test_loss_selection_balances_styles_seats_and_is_reproducible(self):
        teams = [[dict(speciesId=str(i))] for i in range(4)]
        games = []
        for style in ['rules', 'spam']:
            for i in range(3):
                games.extend([dict(playerA='chain', playerB=style, teamA=i, teamB=i+1, scoreA=0, ratingA=100),
                              dict(playerA=style, playerB='chain', teamA=i, teamB=i+1, scoreA=1, ratingA=900)])
        report = dict(players=['chain', 'chain2', 'rules', 'spam'], teams=teams, games=games, seed=1, energyBias=0)
        cases = select_cases([report], 4, 7)
        self.assertEqual(cases, select_cases([report], 4, 7))
        self.assertEqual({(c['opponent'], c['seat']) for c in cases}, {('rules', 0), ('rules', 1), ('spam', 0), ('spam', 1)})
        self.assertTrue(all(c['baseline']['score'] == 0 for c in cases))
        with self.assertRaises(ValueError):
            select_cases([report], 100, 7)
