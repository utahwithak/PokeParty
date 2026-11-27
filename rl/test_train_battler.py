import argparse
import unittest

from train_battler import integers, rates, roster_key, summarize


class TrainingReportTests(unittest.TestCase):
    def test_scores_are_from_the_players_seat_and_include_ties(self):
        report = {"games": [
            {"playerA": "chain2", "playerB": "spam", "scoreA": 1},
            {"playerA": "spam", "playerB": "chain2", "scoreA": 0},
            {"playerA": "spam", "playerB": "chain2", "scoreA": 0.5},
        ]}
        self.assertAlmostEqual(rates(report, "chain2")["spam"], 5 / 6)

    def test_field_comparison_excludes_the_head_to_head_from_both_averages(self):
        report = {"seed": 9, "energyBias": 10, "games": [
            {"playerA": "chain", "playerB": "spam", "scoreA": 0.5},
            {"playerA": "spam", "playerB": "chain2", "scoreA": 0},
            {"playerA": "chain2", "playerB": "chain", "scoreA": 0},
        ]}
        result = summarize([report])
        self.assertEqual(result["meanFieldDelta"], 0.5)
        self.assertEqual(result["conditions"][0]["candidateVsBaseline"], 0)
        self.assertEqual(result["deployment"], "unchanged")
        self.assertEqual(result["recommendation"], "review_candidate_on_independent_tests")

    def test_missing_candidate_cannot_be_reported_as_a_successful_evaluation(self):
        with self.assertRaises(ValueError):
            summarize([{"seed": 9, "energyBias": 10, "games": [
                {"playerA": "chain", "playerB": "spam", "scoreA": 1},
            ]}])

    def test_field_regression_recommends_keeping_the_baseline(self):
        report = {"seed": 9, "energyBias": 10, "games": [
            {"playerA": "chain", "playerB": "spam", "scoreA": 1},
            {"playerA": "chain2", "playerB": "spam", "scoreA": 0},
            {"playerA": "chain2", "playerB": "chain", "scoreA": 1},
        ]}
        result = summarize([report])
        self.assertEqual(result["recommendation"], "keep_baseline")
        self.assertEqual(result["meanFieldDelta"], -1)

    def test_roster_exclusion_includes_reordered_leads(self):
        team = [{"speciesId": name} for name in ["a", "b", "c"]]
        self.assertEqual(roster_key(team), roster_key(list(reversed(team))))
        self.assertEqual(roster_key(team), roster_key([{"speciesId": "a_shadow"}, *team[1:]]))

    def test_conditions_reject_duplicate_values(self):
        self.assertEqual(integers("0,10,20"), [0, 10, 20])
        with self.assertRaises(argparse.ArgumentTypeError):
            integers("invalid")
        with self.assertRaises(argparse.ArgumentTypeError):
            integers("10,10")


if __name__ == "__main__":
    unittest.main()
