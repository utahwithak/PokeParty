import json
from pathlib import Path
import tempfile
import unittest

from background_battle_training import active_lease, digest, extend_budget_source, prepare, trainer_command


class BackgroundBattleTrainingTests(unittest.TestCase):
    def test_budget_extension_changes_only_round_limit_and_message(self):
        text = "unchanged reward\nif not 1 <= args.rounds <= 100 or failure:\n    error('one to 100 rounds and 16...8192 games')\n"
        changed = extend_budget_source(text)
        self.assertEqual(changed.replace('10000', '100'), text)
        with self.assertRaises(ValueError):
            extend_budget_source(changed)
        with self.assertRaises(ValueError):
            extend_budget_source(text + text)

    def test_only_one_supervisor_can_own_a_league(self):
        with tempfile.TemporaryDirectory() as folder:
            first = active_lease(Path(folder))
            self.assertIsNotNone(first)
            self.assertIsNone(active_lease(Path(folder)))
            first.close()
            second = active_lease(Path(folder))
            self.assertIsNotNone(second)
            second.close()

    def test_captured_trainer_receives_original_configuration_and_budget(self):
        config = dict(source='/old/source', exclude_teams='/old/exclusions', generator='/old/generate',
                      games=512, train_teams=16, screen_teams=4, confirm_teams=6, seed=123)
        command = trainer_command(Path('/league'), dict(configuration=config), 2040, 2, '/venv/python')
        self.assertEqual(command[:3], ['/venv/python', '/league/source/autonomous_battle_training.py', '/old/source'])
        self.assertEqual(command[command.index('--rounds') + 1], '2040')
        self.assertEqual(command[command.index('--generator') + 1], '/old/generate')
        self.assertEqual(command[-1], '--resume')

    def test_migration_preserves_original_source_checkpoint_and_provenance(self):
        wanted = Path(__file__).with_name('autonomous_battle_training.py').read_text()
        old = wanted.replace('1 <= args.rounds <= 10000 or', '1 <= args.rounds <= 100 or').replace(
            'one to 10000 rounds and', 'one to 100 rounds and')
        with tempfile.TemporaryDirectory() as directory:
            league = Path(directory)
            (league / 'source').mkdir()
            trainer = league / 'source/autonomous_battle_training.py'
            trainer.write_text(old)
            (league / 'engine').mkdir()
            (league / 'engine/generate').write_text('frozen-engine')
            (league / 'inputs').mkdir()
            (league / 'inputs/data.json').write_text('{}')
            manifest = dict(status='complete', rounds=[{}] * 40, sourceSHA256={trainer.name: digest(trainer)},
                            inputSHA256={'data.json': digest(league / 'inputs/data.json')},
                            generatorSHA256=digest(league / 'engine/generate'))
            for key in ['current', 'champion', 'optimizer']:
                target = league / (key + '.json')
                target.write_text('{"unchanged": true}')
                manifest[key] = target.name
                manifest[key + 'SHA256'] = digest(target)
            path = league / 'league.json'
            path.write_text(json.dumps(manifest))
            updated = prepare(league)
            self.assertEqual(trainer.read_text(), wanted)
            self.assertEqual(len(updated['trainerMigrations']), 1)
            migration = updated['trainerMigrations'][0]
            self.assertEqual((league / migration['originalSnapshot'] / trainer.name).read_text(), old)
            self.assertEqual(migration['atRound'], 40)
            self.assertEqual(updated['currentSHA256'], manifest['currentSHA256'])
            self.assertEqual(prepare(league), updated)

    def test_migration_rejects_unrecorded_algorithm_changes(self):
        with self.assertRaisesRegex(ValueError, 'unexpected trainer version'):
            extend_budget_source('different algorithm')


if __name__ == '__main__':
    unittest.main()
