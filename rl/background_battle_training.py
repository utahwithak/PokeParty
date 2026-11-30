#!/usr/bin/env python3
"""Detached, checkpointed supervisor for the frozen public battle learner.

start --additional-rounds N; status; stop (after the current round); resume.
Only one background supervisor may own a league. No weights are deployed.
"""

import argparse
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time
import uuid
from battle_storage import compact_round


def now():
    return datetime.now(timezone.utc).isoformat()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def read(path):
    return json.loads(path.read_text())


def write(path, data):
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(data, indent=2, allow_nan=False) + '\n')
    temporary.replace(path)


def extend_budget_source(text):
    old = '1 <= args.rounds <= 100 or'
    message = 'one to 100 rounds and 16...8192 games'
    if text.count(old) != 1 or text.count(message) != 1:
        raise ValueError('unexpected trainer version: cannot apply budget-only extension')
    return text.replace(old, '1 <= args.rounds <= 10000 or').replace(message, 'one to 10000 rounds and 16...8192 games')


def prepare(league):
    """Record a budget-only source migration, preserving the original snapshot."""
    manifest_path = league / 'league.json'
    manifest = read(manifest_path)
    if manifest['status'] == 'running':
        raise ValueError('finish or stop the existing foreground trainer before preparing background work')
    for key in ['current', 'champion', 'optimizer']:
        if digest(league / manifest[key]) != manifest[key + 'SHA256']:
            raise ValueError('committed learner, champion or optimizer changed')
    if digest(league / 'engine/generate') != manifest['generatorSHA256']:
        raise ValueError('captured engine changed')
    for name, sha in manifest['inputSHA256'].items():
        if digest(league / 'inputs' / name) != sha:
            raise ValueError('captured battle inputs changed')
    target = league / 'source/autonomous_battle_training.py'
    wanted = Path(__file__).with_name('autonomous_battle_training.py').read_text()
    expected = manifest['sourceSHA256']['autonomous_battle_training.py']
    archive = league / 'source-versions' / ('before-budget-extension-' + expected[:12])
    original = target.read_text()
    # Recover safely if a previous migration stopped between source and manifest.
    if digest(target) != expected:
        previous = archive / target.name
        if not previous.exists() or digest(previous) != expected or original != extend_budget_source(previous.read_text()):
            raise ValueError('captured trainer changed outside the recorded budget migration')
        original = previous.read_text()
    if original != wanted:
        if extend_budget_source(original) != wanted:
            raise ValueError('background setup permits only a round-budget change, not algorithm changes')
        if not archive.exists():
            shutil.copytree(league / 'source', archive)
            (archive / target.name).write_text(original)
            shutil.copy2(manifest_path, archive / 'league-before-migration.json')
        for name, sha in manifest['sourceSHA256'].items():
            if name != target.name and digest(league / 'source' / name) != sha:
                raise ValueError('another captured source changed')
        temporary = target.with_suffix('.py.tmp')
        temporary.write_text(wanted)
        temporary.replace(target)
        replacement = digest(target)
        manifest.setdefault('trainerMigrations', []).append(dict(atRound=len(manifest['rounds']), time=now(),
            reason='Increase configurable round budget from 100 to 10000; learning and evaluation unchanged',
            originalSHA256=expected, replacementSHA256=replacement, originalSnapshot=str(archive.relative_to(league))))
        manifest['sourceSHA256'][target.name] = replacement
        write(manifest_path, manifest)
    for name, sha in manifest['sourceSHA256'].items():
        if digest(league / 'source' / name) != sha:
            raise ValueError('frozen source snapshot changed')
    return manifest


def trainer_command(league, manifest, until_round, workers, python):
    config = manifest['configuration']
    return [python, str(league / 'source/autonomous_battle_training.py'), config['source'],
            '--output', str(league), '--exclude-teams', config['exclude_teams'], '--generator', config['generator'],
            '--rounds', str(until_round), '--games', str(config['games']), '--train-teams', str(config['train_teams']),
            '--screen-teams', str(config['screen_teams']), '--confirm-teams', str(config['confirm_teams']),
            '--workers', str(workers), '--seed', str(config['seed']), '--resume']


def active_lease(control):
    control.mkdir(exist_ok=True)
    lease = (control / 'supervisor.lock').open('a')
    try:
        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lease.close()
        return None
    return lease


def trainer_alive(job):
    pid = job.get('trainerPid')
    if not pid:
        return False
    result = subprocess.run(['/bin/ps', '-ww', '-p', str(pid), '-o', 'command='], capture_output=True, text=True)
    return result.returncode == 0 and job['trainer'] in result.stdout and job['league'] in result.stdout


def work(league, token, lease_fd):
    control = league / 'background'
    job_path = control / 'job.json'
    job = read(job_path)
    if job['id'] != token:
        raise ValueError('background job identity changed')
    os.fstat(lease_fd)  # Keep the inherited single-writer lease open until exit.
    stop_path = control / 'stop.request'
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    def stop_after_round(_signum, _frame):
        stop_path.write_text('Stop requested by process signal at ' + now() + '\n')
    signal.signal(signal.SIGTERM, stop_after_round)
    signal.signal(signal.SIGINT, stop_after_round)
    try:
        os.nice(5)
    except OSError:
        pass
    inhibitor = None
    if sys.platform == 'darwin' and Path('/usr/bin/caffeinate').exists():
        inhibitor = subprocess.Popen(['/usr/bin/caffeinate', '-i', '-w', str(os.getpid())],
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    job.update(state='running', supervisorPid=os.getpid(), startedAt=now(), keepAwake=inhibitor is not None)
    child = None
    def update(**fields):
        job.update(fields, updatedAt=now())
        write(job_path, job)
    try:
        update()
        while True:
            manifest = read(league / 'league.json')
            completed = len(manifest['rounds'])
            if completed:
                reclaimed = compact_round(league / f'round-{completed:03d}')
                if reclaimed:
                    print(f'{now()}: compressed completed round {completed}; reclaimed {reclaimed / 2**20:.1f} MiB', flush=True)
            free = shutil.disk_usage(league).free / 2**30
            update(completedRounds=completed, current=manifest['current'], champion=manifest['champion'],
                   phase=manifest.get('inProgress', {}).get('stage'), freeGiB=round(free, 2))
            if completed >= job['targetRound']:
                update(state='complete', finishedAt=now())
                return
            if stop_path.exists() or free < job['minFreeGiB']:
                update(state='stopped', reason='requested' if stop_path.exists() else 'disk reserve reached', finishedAt=now())
                return
            command = trainer_command(league, manifest, completed + 1, job['workers'], job['python'])
            with (control / 'commands.jsonl').open('a') as stream:
                stream.write(json.dumps(dict(time=now(), argv=command, cwd=job['project'])) + '\n')
            print(f'{now()}: starting round {completed + 1}/{job["targetRound"]}', flush=True)
            child = subprocess.Popen(command, cwd=job['project'], stdin=subprocess.DEVNULL,
                                     env=dict(os.environ, OPENBLAS_NUM_THREADS='1', VECLIB_MAXIMUM_THREADS='1', OMP_NUM_THREADS='1'))
            update(trainerPid=child.pid, activeRound=completed + 1)
            while child.poll() is None:
                manifest = read(league / 'league.json')
                free = shutil.disk_usage(league).free / 2**30
                if free < job['minFreeGiB']:
                    stop_path.write_text('Disk reserve reached at ' + now() + '\n')
                update(state='stopping_after_round' if stop_path.exists() else 'running',
                       phase=manifest.get('inProgress', {}).get('stage'), freeGiB=round(free, 2))
                time.sleep(5)
            code = child.returncode
            child = None
            update(trainerPid=None)
            if code:
                manifest = read(league / 'league.json')
                update(state='failed', exitCode=code, reason=manifest.get('error', 'trainer failed; see log'), finishedAt=now())
                return
    except BaseException as error:
        update(state='failed', reason=str(error), trainerPid=child.pid if child else None, finishedAt=now())
        raise
    finally:
        if inhibitor is not None:
            inhibitor.terminate()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['start', 'resume', 'status', 'stop', 'prepare', '_work'])
    parser.add_argument('--league', type=Path, required=True)
    duration = parser.add_mutually_exclusive_group()
    duration.add_argument('--additional-rounds', type=int)
    duration.add_argument('--additional-games', type=int)
    parser.add_argument('--workers', type=int, default=2)
    parser.add_argument('--min-free-gib', type=float, default=20)
    parser.add_argument('--job-id')
    parser.add_argument('--lease-fd', type=int)
    args = parser.parse_args()
    league = args.league.resolve()
    control = league / 'background'
    job_path = control / 'job.json'
    if args.action == '_work':
        work(league, args.job_id, args.lease_fd)
        return
    if args.action == 'status':
        manifest = read(league / 'league.json')
        job = read(job_path) if job_path.exists() else dict(state='not_started')
        lease = active_lease(control)
        job['supervisorAlive'] = lease is None
        if lease is not None:
            lease.close()
        job.update(completedRounds=len(manifest['rounds']), current=manifest['current'], champion=manifest['champion'],
                   phase=manifest.get('inProgress', {}).get('stage'))
        print(json.dumps(job, indent=2))
        return
    if args.action == 'stop':
        control.mkdir(exist_ok=True)
        (control / 'stop.request').write_text('Stop requested at ' + now() + '\n')
        print('Stop requested; the active round will finish and checkpoint.')
        return
    if not 1 <= args.workers <= 4 or not math.isfinite(args.min_free_gib) or args.min_free_gib < 5:
        parser.error('one to four workers and at least 5 GiB disk reserve required')
    lease = active_lease(control)
    if lease is None:
        parser.error('a background supervisor already owns this league')
    try:
        previous = read(job_path) if job_path.exists() else {}
        if trainer_alive(previous):
            parser.error('the previous trainer is still finishing; wait before starting another supervisor')
        stale = read(league / 'league.json')
        if stale['status'] == 'running' and previous.get('state') == 'failed':
            # A terminated child cannot update its manifest. Require both recorded
            # processes to be absent before marking that partial round retryable.
            for pid in [previous.get('supervisorPid'), previous.get('trainerPid')]:
                if pid:
                    try:
                        os.kill(pid, 0)
                    except ProcessLookupError:
                        continue
                    parser.error('previous process may still be alive; cannot recover stale manifest')
            shutil.copy2(league / 'league.json', control / ('interrupted-' + previous['id'] + '.json'))
            stale.update(status='interrupted', recovery=dict(time=now(), reason='terminated background trainer', job=previous['id']))
            write(league / 'league.json', stale)
        manifest = prepare(league)
        if args.action == 'prepare':
            print('Frozen trainer prepared; the round-budget extension is recorded and original source is preserved.')
            return
        completed = len(manifest['rounds'])
        if args.action == 'resume':
            if not previous:
                parser.error('no background job to resume')
            target = previous['targetRound']
        else:
            additional = args.additional_rounds
            if args.additional_games is not None:
                additional = math.ceil(args.additional_games / manifest['configuration']['games'])
            if additional is None or additional < 1:
                parser.error('start requires a positive --additional-rounds or --additional-games budget')
            target = completed + additional
        if not completed < target <= 10000:
            parser.error('target must exceed completed rounds and be at most 10000')
        token = uuid.uuid4().hex
        folder = control / 'jobs' / token
        folder.mkdir(parents=True)
        worker = folder / 'supervisor.py'
        shutil.copy2(Path(__file__), worker)
        shutil.copy2(Path(__file__).with_name('battle_storage.py'), folder / 'battle_storage.py')
        log_path = folder / 'training.log'
        (control / 'stop.request').unlink(missing_ok=True)
        job = dict(id=token, state='starting', league=str(league), project=str(Path(__file__).resolve().parents[1]),
                   python=sys.executable, trainer=str(league / 'source/autonomous_battle_training.py'),
                   targetRound=target, startRound=completed, workers=args.workers, minFreeGiB=args.min_free_gib,
                   additionalTrainingGames=(target - completed) * manifest['configuration']['games'],
                   log=str(log_path), supervisorSourceSHA256=digest(worker),
                   storageSourceSHA256=digest(folder / 'battle_storage.py'), createdAt=now(), trainerPid=None)
        if previous:
            write(control / 'jobs' / previous['id'] / 'final-status.json', previous)
        write(job_path, job)
        with log_path.open('a') as stream:
            process = subprocess.Popen([sys.executable, str(worker), '_work', '--league', str(league),
                                        '--job-id', token, '--lease-fd', str(lease.fileno())],
                                       stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT,
                                       cwd=job['project'], start_new_session=True, pass_fds=(lease.fileno(),))
        print(json.dumps(dict(started=True, supervisorPid=process.pid, targetRound=target,
                              additionalTrainingGames=job['additionalTrainingGames'], log=str(log_path)), indent=2))
    finally:
        lease.close()  # The detached supervisor retains its inherited copy.


if __name__ == '__main__':
    main()
