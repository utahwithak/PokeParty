"""Lossless, verified compression of completed rounds; checkpoints stay accessible."""
import hashlib
import json
from pathlib import Path
import shutil
import tarfile


BULK_DIRECTORIES = ('training', 'screen', 'confirmation', 'new-training', 'public-audit')


def compact_round(folder):
    folder = Path(folder)
    archive = folder / 'battle-artifacts.tar.gz'
    index = folder / 'battle-artifacts.index.json'
    directories = [folder / name for name in BULK_DIRECTORIES if (folder / name).is_dir()]
    if not directories:
        return 0
    if archive.exists() or index.exists():
        # An interrupted cleanup can be retried, but never overwrite its archive.
        if not archive.exists() or not index.exists():
            raise ValueError(f'incomplete archive metadata: {folder}')
        expected = json.loads(index.read_text())
    else:
        expected = {}
        temporary = archive.with_suffix('.tmp')
        with tarfile.open(temporary, 'w:gz', compresslevel=1) as output:
            for directory in directories:
                for path in sorted(directory.rglob('*')):
                    if path.is_symlink():
                        raise ValueError(f'symlink in battle artifacts: {path}')
                    if path.is_file():
                        name = path.relative_to(folder).as_posix()
                        with path.open('rb') as stream:
                            expected[name] = hashlib.file_digest(stream, 'sha256').hexdigest()
                        output.add(path, arcname=name, recursive=False)
        temporary.replace(archive)
        temporary_index = index.with_suffix('.tmp')
        temporary_index.write_text(json.dumps(expected, sort_keys=True) + '\n')
        temporary_index.replace(index)
    verified = set()
    with tarfile.open(archive, 'r:gz') as source:
        for member in source:
            if not member.isfile() or member.name not in expected or member.name in verified:
                raise ValueError(f'unexpected archive member: {member.name}')
            with source.extractfile(member) as stream:
                if hashlib.file_digest(stream, 'sha256').hexdigest() != expected[member.name]:
                    raise ValueError(f'archive integrity mismatch: {member.name}')
            verified.add(member.name)
    if verified != set(expected):
        raise ValueError('archive members missing')
    removed = 0
    for directory in directories:
        # Verify live files too, including when recovering interrupted cleanup.
        for path in directory.rglob('*'):
            if path.is_symlink():
                raise ValueError(f'symlink in battle artifacts: {path}')
            if path.is_file():
                name = path.relative_to(folder).as_posix()
                with path.open('rb') as stream:
                    if hashlib.file_digest(stream, 'sha256').hexdigest() != expected.get(name):
                        raise ValueError(f'artifacts changed before cleanup: {path}')
                removed += path.stat().st_size
        shutil.rmtree(directory)
    return removed - archive.stat().st_size
