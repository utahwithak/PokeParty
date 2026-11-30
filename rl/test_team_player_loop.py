import copy
import json
import shutil
import tempfile
import unittest
from pathlib import Path

from policy_population import CONTEXT_FILES, load_population
from search_population_teams import team_key
from team_player_loop import (archive_player, copy_population, mixed_training_teams,
                              retain_training_rosters, update_population_exclusions, verify_training_artifacts)
from train_battler import digest, roster_key


def member(name):
    return dict(speciesId=name, fastMoveId='F', chargedMoveIds=['C', 'D'], shadow=name.endswith('_shadow'))


class TeamPlayerCurriculumTests(unittest.TestCase):
    def test_searched_teams_unchanged_broad_rosters_fresh_and_seeded(self):
        selected = [[member(n) for n in ('a', 'b', 'c')]]
        catalog = [[member(n) for n in names] for names in [('a', 'a_shadow', 'b'), ('c', 'd', 'e')]]
        excluded = {tuple('abd')}
        combined = mixed_training_teams(selected, catalog, 4, excluded, 42)
        self.assertEqual(combined[:1], selected)
        self.assertEqual(combined, mixed_training_teams(selected, catalog, 4, excluded, 42))
        keys = [roster_key(t) for t in combined]
        self.assertEqual(len(set(keys)), 5)
        self.assertTrue(all(len(set(k)) == 3 for k in keys))
        self.assertFalse(set(keys[1:]) & excluded)
        self.assertNotIn(keys[0], keys[1:])

    def test_insufficient_catalog_fails_instead_of_repeating_rosters(self):
        teams = [[member(n) for n in ('a', 'b', 'c')]]
        with self.assertRaises(ValueError):
            mixed_training_teams(teams, teams, 1, set(), 42)

    def test_bank_retains_weak_scores_selections_anchors_and_revisit_cursor(self):
        team = [member(n) for n in ('a', 'b', 'c')]
        bank = dict(teams=[dict(team=team, evaluations={'old': {'meanScore': 0}})],
                    selectedKeys=['selected'], anchors=[team], revisitCursor=17)
        original = copy.deepcopy(bank)
        new = retain_training_rosters(bank, [team, [member(n) for n in ('d', 'e', 'f')]])
        self.assertEqual(bank, original)
        self.assertEqual(len(new['teams']), 2)
        for key in ('selectedKeys', 'anchors', 'revisitCursor'):
            self.assertEqual(new[key], bank[key])
        self.assertEqual(new['teams'][0], bank['teams'][0])


class PopulationAdvanceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.members = []
        for i in range(2):
            path = self.root / f'weight-{i}.json'
            path.write_text(json.dumps(dict(featureNames=['energy'], value=i)))
            self.members.append(dict(name=f'old-{i}', chain=[dict(path=path.name, sha256=digest(path))]))
        (self.root / 'exclude.json').write_text('[]')
        self.path = self.root / 'population.json'
        self.path.write_text(json.dumps(dict(schemaVersion=1, status='complete', margin=40,
            contextSHA256={name: 'captured' for name in CONTEXT_FILES}, featureNames=['energy'], members=self.members,
            exclusions=dict(path='exclude.json', sha256=digest(self.root / 'exclude.json')))))

    def test_accepted_player_appended_without_replacing_fixed_opponents(self):
        archive = copy_population(self.path, self.root / 'copy')
        new = self.root / 'new.json'
        new.write_text(json.dumps(dict(featureNames=['energy'], value=3)))
        archive_player(archive, 'next', [self.root / 'weight-0.json', new])
        population = load_population(archive)
        self.assertEqual(population['members'][:2], self.members)
        self.assertEqual(population['members'][-1]['name'], 'next')
        # Prior archive remains usable, and carried exclusions ignore shadow/order variants.
        self.assertEqual(len(load_population(self.path)['members']), 2)
        teams = [[member(n) for n in names] for names in [('a', 'b', 'c'), ('c', 'a_shadow', 'b')]]
        update_population_exclusions(archive, teams)
        self.assertEqual(load_population(archive)['exclusions']['rosters'], 1)

    def test_duplicate_and_incompatible_players_fail_before_advance(self):
        with self.assertRaises(ValueError):
            archive_player(self.path, 'duplicate', [self.root / 'weight-0.json'])
        invalid = self.root / 'invalid.json'
        invalid.write_text(json.dumps(dict(featureNames=['other'])))
        with self.assertRaises(ValueError):
            archive_player(self.path, 'invalid', [invalid])
        self.assertEqual(len(load_population(self.path)['members']), 2)

    def test_changed_candidate_cannot_pass_artifact_verification(self):
        (self.root / 'engine').mkdir()
        engine = self.root / 'engine/generate'
        engine.write_text('engine')
        candidate = self.root / 'throw_candidate.json'
        candidate.write_text('candidate')
        (self.root / 'manifest.json').write_text(json.dumps(dict(status='complete', inputs={},
            generatorSHA256=digest(engine), candidateSHA256=digest(candidate))))
        verify_training_artifacts(self.root)
        candidate.write_text('changed')
        with self.assertRaises(ValueError):
            verify_training_artifacts(self.root)


class ControllerGateTests(unittest.TestCase):
    def run_cycle(self, screening_passes, confirmation_passes, feedback=False, empty_review=False):
        import sys
        from unittest.mock import patch
        import team_player_loop as controller
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        (root / 'rl').mkdir()
        for name in ('team_player_loop.py', 'search_population_teams.py', 'policy_population.py',
                     'train_battler.py', 'train_throw.py', 'throw_training_metrics.py', 'battle_training_loop.py',
                     'review_battler.py', 'label_battler.py', 'training_artifacts.py', 'generate'):
            (root / 'rl' / name).write_text(name)
        context = root / 'source-run/inputs'
        context.mkdir(parents=True)
        resources = root / 'Core/Sources/BattleCore/Resources'
        resources.mkdir(parents=True)
        for name in CONTEXT_FILES:
            (context / name).write_text('{}')
            (resources / name).write_text('{}')
        population_dir = root / 'population'
        population_dir.mkdir()
        members = []
        for index in range(2):
            weight = population_dir / f'{index}.json'
            weight.write_text(json.dumps(dict(featureNames=['energy'], value=index)))
            members.append(dict(name=f'old-{index}', chain=[dict(path=weight.name, sha256=digest(weight))]))
        (population_dir / 'exclude.json').write_text('[]')
        population_path = population_dir / 'population.json'
        population_path.write_text(json.dumps(dict(schemaVersion=1, status='complete', margin=40,
            sourceRun=str(context.parent), featureNames=['energy'], members=members,
            contextSHA256={name: digest(context / name) for name in CONTEXT_FILES},
            exclusions=dict(path='exclude.json', sha256=digest(population_dir / 'exclude.json')))))
        teams = [[member(f'{i}-{j}') for j in range(3)] for i in range(6)]
        bank = dict(schemaVersion=1, status='complete', anchors=[teams[0]], revisitCursor=5, contexts={},
                    contextSHA256={name: digest(context / name) for name in CONTEXT_FILES},
                    selectedKeys=['preserved'], teams=[dict(team=t, evaluations={'old': dict(meanScore=0)}) for t in teams])
        bank_path = root / 'bank.json'
        bank_path.write_text(json.dumps(bank))
        exclusions = root / 'exclude.json'
        exclusions.write_text('[]')
        commands = []
        train_calls = []

        def summary(passes):
            return dict(meanFieldDelta=.02 if passes else -.02, conditions=[dict(meanFieldDelta=.02 if passes else -.02,
                candidateVsBaseline=.6 if passes else .4, fieldDelta={'rules-blind': .02 if passes else -.02})])

        def run(command, **kwargs):
            commands.append(command)
            if Path(command[1]).name == 'search_population_teams.py':
                folder = Path(command[command.index('--output') + 1])
                folder.mkdir()
                previous = Path(command[command.index('--seed-bank') + 1])
                shutil.copy2(previous, folder / 'roster_bank.json')
                (folder / 'training_teams.json').write_text(json.dumps(teams[:5]))
                (folder / 'bootstrap.json').write_text(json.dumps(dict(teams=teams)))
                (folder / 'exclude-teams.json').write_text(json.dumps(teams))
                (folder / 'search.json').write_text(json.dumps(dict(status='complete',
                    rosterBankSHA256=digest(folder / 'roster_bank.json'),
                    trainingTeamsSHA256=digest(folder / 'training_teams.json'))))
            elif Path(command[1]).name == 'review_battler.py':
                folder = Path(command[command.index('--output') + 1])
                folder.mkdir()
                (folder / 'review.json').write_text(json.dumps(dict(status='complete',
                    cases=[] if empty_review else [dict(replayVerified=True)])))
            elif Path(command[1]).name == 'label_battler.py':
                folder = Path(command[command.index('--output') + 1])
                folder.mkdir()
                (folder / 'throw_dataset.jsonl').write_text('verified samples')
                (folder / 'exclude-teams.json').write_text(json.dumps([teams[-1]]))
                (folder / 'labels.json').write_text(json.dumps(dict(status='complete', positions=3,
                    datasetSHA256=digest(folder / 'throw_dataset.jsonl'))))
            else:
                train_calls.append(command)
                folder = Path(command[command.index('--run-dir') + 1])
                (folder / 'inputs').mkdir(parents=True)
                (folder / 'engine').mkdir()
                (folder / 'engine/generate').write_text('captured engine')
                candidate = folder / 'throw_candidate.json'
                candidate.write_text(json.dumps(dict(featureNames=['energy'], value=2 + len(train_calls))))
                entries = {}
                for index, path in enumerate(command[command.index('--base-chain') + 1:]):
                    target = folder / 'inputs' / f'throw_base_{index}.json'
                    target.write_bytes(Path(path).read_bytes())
                    entries[target.name] = dict(sha256=digest(target))
                (folder / 'manifest.json').write_text(json.dumps(dict(status='complete', inputs=entries,
                    generatorSHA256=digest(folder / 'engine/generate'), candidateSHA256=digest(candidate))))
                (folder / 'summary.json').write_text(json.dumps(summary(screening_passes)))

        def confirmation(*args):
            args[5].mkdir()
            return summary(confirmation_passes)

        output = root / 'cycle'
        argv = ['team_player_loop.py', '--output', str(output), '--population', str(population_path),
                '--pilot', 'old-0', '--seed-bank', str(bank_path), '--exclude-teams', str(exclusions),
                '--generator', str(root / 'rl/generate'), '--iterations', '2', '--broad-teams', '4', '--keep', '4']
        if feedback:
            argv.extend(['--feedback-cases', '2'])
        with patch.object(controller, 'ROOT', root), patch.object(sys, 'argv', argv), \
                patch.object(controller.subprocess, 'run', side_effect=run), \
                patch.object(controller, 'confirm', side_effect=confirmation) as confirm_mock:
            controller.main()
        status = json.loads((output / 'cycle.json').read_text())
        return status, commands, confirm_mock.call_count, bank

    def test_screening_rejection_keeps_player_but_carries_bank_into_second_iteration(self):
        status, commands, confirmations, old_bank = self.run_cycle(False, True)
        self.assertEqual(status['status'], 'complete')
        self.assertEqual(status['pilot'], 'old-0')
        self.assertEqual(confirmations, 0)
        self.assertTrue(all(not i['accepted'] for i in status['iterations']))
        bank = json.loads(Path(status['bank']).read_text())
        self.assertEqual(bank['anchors'], old_bank['anchors'])
        self.assertEqual(bank['revisitCursor'], old_bank['revisitCursor'])
        self.assertTrue({team_key(e['team']) for e in old_bank['teams']} <= {team_key(e['team']) for e in bank['teams']})

    def test_failed_confirmation_cannot_advance_the_pilot(self):
        status, _, confirmations, _ = self.run_cycle(True, False)
        self.assertEqual(confirmations, 2)
        self.assertEqual(status['pilot'], 'old-0')
        self.assertTrue(all(not i['accepted'] for i in status['iterations']))

    def test_two_successful_gates_advance_pilot_without_changing_search_opponents(self):
        status, commands, confirmations, _ = self.run_cycle(True, True)
        self.assertEqual(confirmations, 2)
        self.assertTrue(all(i['accepted'] for i in status['iterations']))
        self.assertEqual(status['iterations'][1]['pilotBefore'], 'cycle-player-001')
        self.assertEqual(status['pilot'], 'cycle-player-002')
        searches = [c for c in commands if Path(c[1]).name == 'search_population_teams.py']
        for command in searches:
            self.assertEqual(command[command.index('--opponents') + 1:command.index('--output')], ['old-0', 'old-1'])
        self.assertEqual(len(load_population(Path(status['population']))['members']), 4)

    def test_rejected_player_supplies_verified_feedback_to_next_iteration(self):
        status, commands, _, _ = self.run_cycle(False, True, feedback=True)
        self.assertEqual(status['status'], 'complete')
        self.assertEqual(status['pilot'], 'old-0')
        trainers = [c for c in commands if Path(c[1]).name == 'train_battler.py']
        self.assertNotIn('--curriculum', trainers[0])
        self.assertEqual(trainers[1][trainers[1].index('--curriculum') + 1],
                         status['iterations'][0]['curriculumProduced'])
        labels = [c for c in commands if Path(c[1]).name == 'label_battler.py']
        self.assertEqual(len(labels), 2)
        self.assertEqual(len(labels[1][2:labels[1].index('--generator')]), 2)
        self.assertTrue(all(i['feedbackPositions'] == 3 for i in status['iterations']))

    def test_no_regressions_skip_repairs_and_continue_broad_training(self):
        status, commands, _, _ = self.run_cycle(False, True, feedback=True, empty_review=True)
        self.assertEqual(status['status'], 'complete')
        self.assertTrue(all(i['feedbackCases'] == 0 for i in status['iterations']))
        self.assertFalse(any(Path(c[1]).name == 'label_battler.py' for c in commands))
        self.assertFalse(any('--curriculum' in c for c in commands))
