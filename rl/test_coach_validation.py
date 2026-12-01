import argparse
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

import coach_iteration as ci
from coach_validation import assess_gate, evaluation_banks, grouped_holdout, replay_throw_labels, roster_key, value_diagnostics


def team(a, b, c):
    return [dict(speciesId=s, fastMoveId='fast') for s in (a, b, c)]


def scores(value=.5, **changes):
    return dict.fromkeys(ci.STYLES + ['all', 'scripted'], value) | changes


class CoachValidationTests(unittest.TestCase):
    def test_exact_gate_boundaries_pass_despite_float_subtraction_but_real_regressions_fail(self):
        champion = scores(.79)
        candidate = scores(.80, pressure=.78, champion=.78, all=.795)
        result = assess_gate(candidate, champion, .005, .01, .01)
        self.assertTrue(result['passed'])
        self.assertTrue(result['checks']['noStyleRegression'])
        self.assertTrue(result['checks']['coachRegression'])
        candidate['pressure'] = .779999
        self.assertFalse(assess_gate(candidate, champion, .005, .01, .01)['passed'])

    def test_training_rejects_legacy_or_mismatched_rules(self):
        for metadata in [{}, dict(rulesVersion='legacy'), dict(rulesVersion=None)]:
            with self.assertRaisesRegex(ValueError, 'fresh run'):
                ci.require_rules(metadata)
        ci.require_rules(dict(rulesVersion=ci.RULES_VERSION))

    def test_model_exports_rules_and_preserves_unknown_legacy_provenance(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'net.json'
            ci.Net(['x'], hidden=4).save(path, 'fresh')
            model = json.loads(path.read_text())
            self.assertEqual(model['rulesVersion'], ci.RULES_VERSION)
            self.assertEqual(model['switchCooldownMilliseconds'], 45000)
            model.pop('rulesVersion')
            path.write_text(json.dumps(model))
            ci.Net.load(path).save(path, 'legacy control')
            self.assertIsNone(json.loads(path.read_text())['rulesVersion'])

    def test_group_membership_is_stable_across_appends_reordering_and_duplicate_decisions(self):
        groups = np.repeat(np.arange(100), 3)
        first = grouped_holdout(groups, 42)
        extended = grouped_holdout(np.concatenate([groups, np.arange(100, 300)]), 42)
        np.testing.assert_array_equal(first, extended[:len(groups)])
        np.testing.assert_array_equal(first[::-1], grouped_holdout(groups[::-1], 42))
        for group in np.unique(groups):
            self.assertEqual(len(set(first[groups == group])), 1)
        self.assertFalse(set(groups[first]) & set(groups[~first]))

    def test_empty_or_single_group_split_fails_instead_of_leaking_rows(self):
        for groups in ([], [1] * 10):
            with self.assertRaisesRegex(ValueError, 'independent games'):
                grouped_holdout(groups, 42)

    def test_banks_exclude_reordered_shadow_and_moveset_variants(self):
        training = team('a', 'b', 'c')
        variant = team('c_shadow', 'b', 'a')
        variant[0]['fastMoveId'] = 'different'
        held = [team(str(i), 'x', 'y') for i in range(8)]
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory)
            (source / 'league.json').write_text(json.dumps(dict(
                trainingTeams=[training, team('d', 'e', 'f')], seenTeams=[variant, *held, *held])))
            train, actual = ci.load_banks(source)
        self.assertEqual(len(actual), 8)
        self.assertFalse({roster_key(t) for t in train} & {roster_key(t) for t in actual})
        screen, confirm = evaluation_banks(actual, 19)
        reverse_screen, reverse_confirm = evaluation_banks(actual[::-1], 19)
        self.assertEqual(screen, reverse_screen)
        self.assertEqual(confirm, reverse_confirm)
        self.assertFalse({roster_key(t) for t in screen} & {roster_key(t) for t in confirm})

    def test_confirmation_requires_enough_distinct_rosters(self):
        with self.assertRaisesRegex(ValueError, 'four held-out rosters'):
            evaluation_banks([team('a', 'b', 'c')] * 10, 1)

    def test_frozen_banks_ignore_growing_source_and_detect_tampering_or_missing_snapshot(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, run = root / 'source', root / 'run'
            source.mkdir()
            run.mkdir()
            league = source / 'league.json'
            league.write_text(json.dumps(dict(trainingTeams=[team('a', 'b', 'c'), team('d', 'e', 'f')],
                                              seenTeams=[team(str(i), 'x', 'y') for i in range(8)])))
            state = dict(source=str(source))
            original = ci.run_banks(run, state)
            league.write_text('{}')
            self.assertEqual(original, ci.run_banks(run, state))
            snapshot = run / 'team_banks.json'
            snapshot.write_text('{}')
            with self.assertRaisesRegex(ValueError, 'changed'):
                ci.run_banks(run, state)
            snapshot.unlink()
            with self.assertRaisesRegex(ValueError, 'missing'):
                ci.run_banks(run, state)

    def test_gate_rejects_style_regression_despite_overall_gain(self):
        result = assess_gate(scores(.6, patient=.45), scores(), .005, .01, .01)
        self.assertTrue(result['checks']['meanGain'])
        self.assertFalse(result['passed'])

    def test_gate_rejects_coach_regression_with_separate_tolerance(self):
        result = assess_gate(scores(.6, champion=.48), scores(), .005, .05, .01)
        self.assertTrue(result['checks']['noStyleRegression'])
        self.assertFalse(result['checks']['coachRegression'])

    def test_gate_rejects_nonfinite_or_out_of_range_scores(self):
        for bad in [float('nan'), float('inf'), 1.1, -.1]:
            with self.assertRaises(ValueError):
                assess_gate(scores(all=bad), scores(), .005, .01, .01)

    def test_replay_throw_labels_preserve_public_features_and_world_targets_for_other_kinds(self):
        labels = [dict(kind=kind, x=[float(i)], legal=[0, 1], base=0, clock=i, q=[.3, .7, None])
                  for i, kind in enumerate(['throw', 'shield', 'switch'])]
        worlds = dict(score=.5, featureNames=['public'], prefixMismatches=0, labels=labels)
        exact = dict(worlds, labels=[dict(row, q=[1., 0., None]) for row in labels])
        combined = replay_throw_labels(worlds, exact)
        self.assertEqual(combined['labels'][0]['q'], [1., 0., None])
        self.assertEqual(combined['labels'][0]['source'], 'exact-replay')
        for i in [1, 2]:
            self.assertEqual(combined['labels'][i]['q'], [.3, .7, None])
            self.assertEqual(combined['labels'][i]['source'], 'public-worlds')
        self.assertEqual([row['x'] for row in combined['labels']], [row['x'] for row in labels])
        self.assertNotIn('source', worlds['labels'][0])
        exact['labels'][0]['x'] = [99.]
        with self.assertRaisesRegex(ValueError, 'different decisions'):
            replay_throw_labels(worlds, exact)

    def test_replay_throw_labels_reject_mismatched_replays_and_missing_targets(self):
        row = dict(kind='throw', x=[1.], legal=[0, 1], base=0, clock=0, q=[1., 0., None])
        episode = dict(score=1., featureNames=['public'], prefixMismatches=0, labels=[row])
        with self.assertRaisesRegex(ValueError, 'prefix mismatch'):
            replay_throw_labels(episode, dict(episode, prefixMismatches=1))
        with self.assertRaisesRegex(ValueError, 'baselines or samples'):
            replay_throw_labels(episode, dict(episode, score=0))
        with self.assertRaisesRegex(ValueError, 'missing legal action outcomes'):
            replay_throw_labels(episode, dict(episode, labels=[dict(row, q=[1., None, None])]))

    def test_diagnostics_exclude_training_rows_and_illegal_actions(self):
        predictions = np.array([[.3, .6, 100], [.2, .8, .1], [.3, .6, .1]])
        legal = np.array([[1, 1, 0], [1, 1, 1], [1, 1, 0]], bool)
        q = np.array([[.7, .5, np.nan], [0, 1, .5], [.3, np.nan, np.nan]])
        report = value_diagnostics(predictions, legal, q, [0, 0, 0],
                                   ['shield', 'throw', 'shield'], [True, False, True], .04)
        self.assertEqual(report['all']['decisions'], 2)
        self.assertEqual(report['all']['overrides'], 2)
        self.assertEqual(report['all']['labelledOverrides'], 1)
        self.assertAlmostEqual(report['shield']['labelGain'], -.2)
        self.assertEqual(report['throw']['decisions'], 0)
        self.assertIsNone(report['throw']['labelGain'])
        json.dumps(report, allow_nan=False)

    def test_gate_never_confirms_a_failed_screen(self):
        self.run_gate([scores(.49), scores()], expected=False, stages=1)

    def test_gate_requires_confirmation_and_preserves_paired_rows(self):
        report, calls = self.run_gate([scores(.55), scores(), scores(.49), scores()], expected=False, stages=2)
        self.assertEqual(calls[0][0], calls[1][0])
        self.assertEqual(calls[2][0], calls[3][0])
        screen_rosters = {roster_key(t) for g in calls[0][0] for t in g['teams']}
        confirm_rosters = {roster_key(t) for g in calls[2][0] for t in g['teams']}
        self.assertFalse(screen_rosters & confirm_rosters)
        self.assertTrue(report['historicalExposure'])

    def test_gate_accepts_only_when_both_stages_pass(self):
        self.run_gate([scores(.55), scores(), scores(.56), scores()], expected=True, stages=2)

    def run_gate(self, results, expected, stages):
        calls = []
        with tempfile.TemporaryDirectory() as directory:
            run = Path(directory)

            class Runner:
                def evaluate(self, games, policy, scores_path):
                    calls.append((games, scores_path))
                    return results[len(calls) - 1]

            runner = Runner()
            runner.run = run
            teams = [team(str(i), 'x', 'y') for i in range(8)]
            state = dict(seed=42)
            args = argparse.Namespace(field=4, min_gain=.005, style_slack=.01, coach_slack=.01)
            _, _, _, accepted = ci.gate_candidate(runner, teams, run / 'candidate.json', run / 'baseline.json',
                                                   state, args, 1, lambda _: None)
            report = json.loads((run / 'round-001-gate.json').read_text())
            self.assertEqual(accepted, expected)
            self.assertEqual(len(report['stages']), stages)
            self.assertEqual(len({path for _, path in calls}), stages * 2)
        return report, calls

    def test_audit_refits_in_separate_directory_without_changing_source(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            run = root / 'original'
            run.mkdir()
            (run / 'state.json').write_text(json.dumps(dict(seed=42, round=5)))
            (run / 'schema.json').write_text(json.dumps(dict(featureNames=[f'coach_action_{i}' for i in range(3)])))
            game = np.repeat(np.arange(100), 2)
            np.savez_compressed(run / 'labels_worlds.npz', x=np.tile([1., 0, 0], (200, 1)),
                                legal=np.ones((200, 3), bool), q=np.tile([.5, .6, .4], (200, 1)),
                                kinds=np.tile(['throw', 'shield'], 100), game=game)
            before = {p.name: p.read_bytes() for p in run.iterdir()}
            args = argparse.Namespace(run=run, output=root / 'audit', q_hidden=4, q_epochs=1,
                                      margin=.04, field=4, seed=71, evaluate=False)
            with patch('builtins.print'):
                ci.audit(args)
            after = {p.name: p.read_bytes() for p in run.iterdir()}
            self.assertEqual(before, after)
            report = json.loads((args.output / 'audit.json').read_text())
            self.assertEqual(report['trainingGames'] + report['validationGames'], 100)
            self.assertEqual(report['deployment'], 'unchanged')
            with self.assertRaises(FileExistsError):
                ci.audit(args)

            source = root / 'source'
            source.mkdir()
            (source / 'league.json').write_text(json.dumps(dict(
                trainingTeams=[team('a', 'b', 'c'), team('d', 'e', 'f')],
                seenTeams=[team(str(i), 'x', 'y') for i in range(8)])))
            (run / 'state.json').write_text(json.dumps(dict(seed=42, round=5, source=str(source),
                                                          champion='baseline.json')))
            (run / 'inputs').mkdir()
            (run / 'inputs' / 'data.json').write_text('{}')
            generator = root / 'generator'
            generator.write_bytes(b'frozen test executable')
            before = {str(p.relative_to(run)): p.read_bytes() for p in run.rglob('*') if p.is_file()}
            args.output = root / 'evaluation'
            args.evaluate = True
            args.workers = 1
            with patch('builtins.print'), patch.object(ci, 'GENERATOR', generator), \
                    patch.object(ci.Runner, 'evaluate', return_value=scores()) as evaluate:
                ci.audit(args)
            self.assertEqual(evaluate.call_count, 4)
            self.assertEqual(before, {str(p.relative_to(run)): p.read_bytes() for p in run.rglob('*') if p.is_file()})
            report = json.loads((args.output / 'audit.json').read_text())
            self.assertEqual(report['status'], 'complete')
            self.assertEqual(report['gamesPerPolicy'], 32)
            self.assertEqual(len(report['ablations']), 3)
            self.assertTrue(report['generatorSHA256'])
            self.assertTrue(report['inputSHA256']['data.json'])


if __name__ == '__main__':
    unittest.main()
