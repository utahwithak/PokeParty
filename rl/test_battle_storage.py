import json
from pathlib import Path
import tarfile
import tempfile
import unittest

from battle_storage import compact_round


class BattleStorageTests(unittest.TestCase):
    def test_roundtrip_preserves_bytes_and_checkpoints(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            (folder / 'training').mkdir()
            content = b'{"transitions": []}\n' * 1000
            (folder / 'training/episode.json').write_bytes(content)
            (folder / 'policy.json').write_text('checkpoint')
            self.assertGreater(compact_round(folder), 0)
            self.assertFalse((folder / 'training').exists())
            self.assertEqual((folder / 'policy.json').read_text(), 'checkpoint')
            with tarfile.open(folder / 'battle-artifacts.tar.gz') as archive:
                self.assertEqual(archive.extractfile('training/episode.json').read(), content)
            self.assertEqual(compact_round(folder), 0)

    def test_changed_files_are_preserved_on_cleanup_retry(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            (folder / 'training').mkdir()
            (folder / 'training/episode.json').write_text('original')
            compact_round(folder)
            (folder / 'training').mkdir()
            path = folder / 'training/episode.json'
            path.write_text('changed')
            with self.assertRaisesRegex(ValueError, 'changed before cleanup'):
                compact_round(folder)
            self.assertEqual(path.read_text(), 'changed')
