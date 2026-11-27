import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from battle_training_loop import assess, confirm


def summary(gain=0.02, head_to_head=0.55, style_delta=0.02):
    return {"meanFieldDelta": gain, "conditions": [
        {"meanFieldDelta": gain, "candidateVsBaseline": head_to_head,
         "fieldDelta": {"spam": style_delta}},
    ]}


class LoopGateTests(unittest.TestCase):
    def test_clear_improvement_passes_the_experiment_gate(self):
        self.assertEqual(assess(summary()), [])

    def test_weak_gain_and_losing_head_to_head_are_rejected(self):
        self.assertIn("mean field gain below threshold", assess(summary(gain=0.001)))
        self.assertIn("head-to-head score below threshold in an evaluation condition",
                      assess(summary(head_to_head=0.49)))

    def test_one_bad_condition_cannot_hide_in_a_positive_average(self):
        report = summary()
        report["conditions"].append(summary(gain=-0.01)["conditions"][0])
        self.assertIn("field regression in an evaluation condition", assess(report))

    def test_opponent_style_regression_and_empty_results_are_rejected(self):
        self.assertIn("regression against an opponent style exceeds threshold",
                      assess(summary(style_delta=-0.03)))
        self.assertEqual(assess({"conditions": []}), ["no evaluation conditions"])

    def test_confirmation_checks_both_seats_and_never_includes_excluded_rosters(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            excluded = [[{"speciesId": name} for name in ["a", "b", "c"]]]
            exclusion_path = root / "excluded.json"
            exclusion_path.write_text(json.dumps(excluded))
            teams = [[{"speciesId": name} for name in ["d", "e", "f"]]]

            def generate(command, **kwargs):
                output = Path(command[command.index("--league-report") + 1])
                output.write_text(json.dumps({"seed": 10, "energyBias": 0, "teams": teams, "games": [
                    {"playerA": "spam", "playerB": "chain", "scoreA": 0.5},
                    {"playerA": "spam", "playerB": "chain2", "scoreA": 0},
                    {"playerA": "chain2", "playerB": "chain", "scoreA": 1},
                ]}))

            with patch("battle_training_loop.subprocess.run", side_effect=generate):
                result = confirm(root / "generate", root, [root / "base.json"], root / "candidate.json",
                                 exclusion_path, root / "confirmation", [10], [0], 4, 20, 40, {})
                self.assertEqual(result["meanFieldDelta"], 0.5)
                self.assertEqual(result["conditions"][0]["candidateVsBaseline"], 1)
                teams[:] = excluded
                with self.assertRaisesRegex(ValueError, "overlaps training rosters"):
                    confirm(root / "generate", root, [root / "base.json"], root / "candidate.json",
                            exclusion_path, root / "overlap", [11], [0], 4, 20, 40, {})


if __name__ == "__main__":
    unittest.main()
