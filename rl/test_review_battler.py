import unittest

from review_battler import condition_summary, paired_games, select_regressions, verify_replay


def report():
    return {"players": ["chain", "chain2", "spam"], "teams": [[], []], "seed": 1, "energyBias": 10,
            "games": [
                {"playerA": "spam", "playerB": "chain", "teamA": 0, "teamB": 1, "scoreA": 0, "ratingA": 0},
                {"playerA": "spam", "playerB": "chain2", "teamA": 0, "teamB": 1, "scoreA": 1, "ratingA": 1000},
            ]}


class PairedReviewTests(unittest.TestCase):
    def test_opponent_seat_is_inverted_before_comparison(self):
        pairs = paired_games(report())
        self.assertEqual(pairs[0]["baselineScore"], 1)
        self.assertEqual(pairs[0]["candidateScore"], 0)
        self.assertEqual(pairs[0]["delta"], -1)
        self.assertEqual(condition_summary(report(), pairs)["field"]["spam"]["winsToLosses"], 1)

    def test_draws_are_half_credit_and_rating_is_not_used_as_outcome(self):
        data = report()
        data["games"][1].update(scoreA=0.5, ratingA=10)
        self.assertEqual(paired_games(data)[0]["delta"], -0.5)

    def test_missing_or_duplicate_scenarios_fail_instead_of_changing_the_average(self):
        data = report()
        data["games"].pop()
        with self.assertRaisesRegex(ValueError, "not paired"):
            paired_games(data)
        data = report()
        data["games"].append(data["games"][0].copy())
        with self.assertRaisesRegex(ValueError, "duplicate"):
            paired_games(data)

    def test_replay_checks_ratings_as_well_as_winner(self):
        case = paired_games(report())[0]
        verify_replay(case, report())
        data = report()
        data["games"][1]["ratingA"] = 999
        with self.assertRaisesRegex(ValueError, "did not reproduce"):
            verify_replay(case, data)

    def test_selection_prefers_losses_and_avoids_repeated_matchups(self):
        case = {**paired_games(report())[0], "seed": 1, "energyBias": 0, "teams": [[{"speciesId": "a"}], []]}
        duplicate = {**case, "energyBias": 10}
        different = {**case, "teams": [[{"speciesId": "b"}], []], "delta": -0.5}
        self.assertEqual(select_regressions([case, duplicate, different], 2), [case, different])
        self.assertEqual(select_regressions([case], 0), [])


if __name__ == "__main__":
    unittest.main()
