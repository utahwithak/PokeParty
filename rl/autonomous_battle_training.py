#!/usr/bin/env python3
"""Bounded, resumable outcome-only public battle league. Never deploys weights.

The learner keeps improving after rejected checkpoints. Training-game losses
adapt the opponent curriculum; fresh evaluations only select a research champion.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import copy
import itertools
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import threading

import numpy as np

from public_battle_ppo import PPO, masked_probabilities
from train_battler import ROOT, digest, roster_key

STYLES = ['balanced', 'pressure', 'patient', 'champion']


def write_json(path, value):
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(value, indent=2, allow_nan=False) + '\n')
    temporary.replace(path)


def curriculum_weights(opponents, scores):
    # Half uniform coverage prevents forgetting; half targets training weaknesses.
    difficulty = np.array([(1 - scores.get(o['id'], .5)) ** 2 for o in opponents])
    focused = difficulty / difficulty.sum() if difficulty.sum() else np.full(len(opponents), 1 / len(opponents))
    return (.5 / len(opponents) + .5 * focused).tolist()


def update_scores(scores, outcomes):
    updated = dict(scores)
    for opponent in sorted({r['opponent'] for r in outcomes}):
        group = [r['score'] for r in outcomes if r['opponent'] == opponent]
        updated[opponent] = .5 * scores.get(opponent, .5) + .5 * sum(group) / len(group)
    return updated


def assess(rows, head_to_head):
    if not rows:
        raise ValueError('no held-out evaluation games')
    mean = sum(r['candidate'] - r['champion'] for r in rows) / len(rows)
    fields = {str(seed): sum(r['candidate'] - r['champion'] for r in rows if r['seed'] == seed) /
              sum(r['seed'] == seed for r in rows) for seed in sorted({r['seed'] for r in rows})}
    styles = {style: sum(r['candidate'] - r['champion'] for r in rows if r['style'] == style) /
              sum(r['style'] == style for r in rows) for style in STYLES}
    actors = {str(actor): sum(r['candidate'] - r['champion'] for r in rows if r['actor'] == actor) /
              sum(r['actor'] == actor for r in rows) for actor in [0, 1]}
    checks = dict(meanGainAtLeastTwoPoints=mean >= .02, everyFieldPositive=all(d > 0 for d in fields.values()),
                  noStyleLossOverTwoPoints=all(d >= -.02 for d in styles.values()),
                  bothSeatsPositive=all(d > 0 for d in actors.values()), headToHeadAtLeast51=head_to_head >= .51)
    return dict(games=len(rows), meanGain=mean, byField=fields, byStyle=styles, byActor=actors,
                headToHead=head_to_head, candidateScore=sum(r['candidate'] for r in rows) / len(rows),
                championScore=sum(r['champion'] for r in rows) / len(rows), checks=checks, passed=all(checks.values()),
                interpretation='Fresh descriptive simulator gates against the research champion; not app promotion or statistical proof.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path, help='completed public-belief run supplying frozen battle data/policies')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--exclude-teams', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--rounds', type=int, default=4)
    parser.add_argument('--games', type=int, default=256, help='training games per round, in mirrored blocks of four')
    parser.add_argument('--train-teams', type=int, default=16, help='new training rosters each round')
    parser.add_argument('--screen-teams', type=int, default=4)
    parser.add_argument('--confirm-teams', type=int, default=6)
    parser.add_argument('--workers', type=int, default=2)
    parser.add_argument('--seed', type=int, default=2000001)
    parser.add_argument('--resume', action='store_true', help='continue completed rounds or retry an interrupted round')
    args = parser.parse_args()
    if not 1 <= args.rounds <= 10000 or not 16 <= args.games <= 8192 or args.games % 4:
        parser.error('one to 10000 rounds and 16...8192 games in multiples of four required')
    if not 4 <= args.train_teams <= 64 or not 4 <= args.screen_teams <= 16 or not 4 <= args.confirm_teams <= 16:
        parser.error('invalid bounded roster counts')
    if not 1 <= args.workers <= 4 or args.seed < 0:
        parser.error('invalid workers or seed')
    source, output = args.source.resolve(), args.output.resolve()
    config = {k: str(v.resolve()) if isinstance(v, Path) else v for k, v in vars(args).items()
              if k not in ['resume', 'rounds', 'workers']}
    lock = threading.Lock()
    if args.resume:
        manifest = json.loads((output / 'league.json').read_text())
        if manifest['configuration'] != config:
            raise ValueError('resume must retain the original training configuration')
        if args.rounds < len(manifest['rounds']):
            raise ValueError('cannot reduce completed round count')
    else:
        original = json.loads((source / 'learning.json').read_text())
        if original['status'] != 'complete' or any(digest(source / 'inputs' / n) != sha for n, sha in original['inputSHA256'].items()):
            raise ValueError('completed source run with intact frozen inputs required')
        output.mkdir(parents=True, exist_ok=False)
        shutil.copytree(source / 'inputs', output / 'inputs')
        (output / 'engine').mkdir()
        shutil.copy2(args.generator, output / 'engine/generate')
        shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', output / 'engine/PokePartyCore_BattleCore.bundle')
        (output / 'source').mkdir()
        for name in ['autonomous_battle_training.py', 'public_battle_ppo.py', 'train_battler.py', 'main.swift',
                     'PublicBattleAgent.swift', 'BeliefSwitchLab.swift', 'PublicChampionPilot.swift', 'PublicOpponentStyle.swift',
                     'PublicTrackerAudit.swift', 'build.sh']:
            shutil.copy2(ROOT / 'rl' / name, output / 'source' / name)
        commands = [json.loads(line)['argv'] for line in (source / 'commands.jsonl').read_text().splitlines()]
        pool_size = next(c[2] for c in commands if '--belief-lab' in c)
        seen = json.loads((source / 'all_seen_teams.json').read_text()) + json.loads(args.exclude_teams.read_text())
        seen = list({roster_key(t): t for t in seen}.values())
        manifest = dict(schemaVersion=1, status='starting', configuration=config, poolSize=pool_size, rounds=[],
            generatorSHA256=digest(output / 'engine/generate'),
            inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
            sourceSHA256={p.name: digest(p) for p in (output / 'source').iterdir()},
            sourceManifestSHA256=digest(source / 'learning.json'), seenTeams=seen, trainingTeams=[],
            opponentScores={}, archive=[], deployment='unchanged',
            rules='Shared BattleCore simulator, legal-action masks, terminal game reward; no teacher actions or style labels.',
            limitations=['Starts from random joint policy; no claim of optimal strategy or app readiness.',
                'Public ranked move/stat priors and exact simulator event timing still assumed.',
                'Switch decision opportunities follow the existing simulator interface.',
                'Small fresh fields have correlated pairings; repeated selection does not establish statistical confidence.'])
    generator = output / 'engine/generate'
    common = [generator, output / 'inputs', manifest['poolSize'], output / 'inputs']
    environment = dict(os.environ, RL_WORKERS='1', OPENBLAS_NUM_THREADS='1', VECLIB_MAXIMUM_THREADS='1', OMP_NUM_THREADS='1')

    def frozen():
        if digest(generator) != manifest['generatorSHA256'] or any(
                digest(output / 'inputs' / n) != sha for n, sha in manifest['inputSHA256'].items()) or any(
                digest(output / 'source' / n) != sha for n, sha in manifest['sourceSHA256'].items()):
            raise ValueError('frozen training context changed')
        for name in ['autonomous_battle_training.py', 'public_battle_ppo.py', 'train_battler.py']:
            if digest(Path(__file__).parent / name) != manifest['sourceSHA256'][name]:
                raise ValueError('executing trainer changed; resume with the captured source version')

    def save():
        seen = manifest['seenTeams'] + manifest.get('reservedTeams', [])
        write_json(output / 'all_seen_teams.json', list({roster_key(t): t for t in seen}.values()))
        manifest['exclusionsSHA256'] = digest(output / 'all_seen_teams.json')
        write_json(output / 'league.json', manifest)

    def execute(argv, path):
        argv = list(map(str, argv))
        metadata = path.with_suffix('.command.json')
        expected = dict(argv=argv, generator=manifest['generatorSHA256'],
                        dependencies={c: digest(Path(c)) for i, c in enumerate(argv) if i and argv[i - 1] in
                                      ['--agent-policy', '--agent-opponent-policy', '--teams', '--exclude-teams', '--agent-query']})
        # A completed immutable command can be reused on retry, including its hash.
        if path.exists() and metadata.exists():
            old = json.loads(metadata.read_text())
            if old.get('request') != expected or old.get('outputSHA256') != digest(path):
                raise ValueError('cached episode or its frozen policy changed')
            return json.loads(path.read_text())
        if path.exists():
            # Failed commands may leave a partial JSON; only command metadata
            # with a verified output hash can make it reusable.
            path.unlink()
        path.parent.mkdir(parents=True, exist_ok=True)
        with lock:
            with (output / 'commands.jsonl').open('a') as stream:
                stream.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with path.with_suffix('.log').open('w') as stream:
            subprocess.run(argv, cwd=ROOT, env=environment, stdout=stream, stderr=subprocess.STDOUT, check=True)
        result = json.loads(path.read_text())
        write_json(metadata, dict(request=expected, outputSHA256=digest(path)))
        return result

    def rosters(folder, count, seed, excluded):
        exclusions = folder / 'exclude-teams.json'
        folder.mkdir(parents=True, exist_ok=True)
        write_json(exclusions, excluded)
        path = folder / 'rosters.json'
        report = execute([*common, '--blind-league', count, '--seed', seed, '--offmeta', 30,
                          '--players', 'rules-blind,nuke', '--exclude-teams', exclusions, '--league-report', path], path)
        teams = report['teams']
        keys = {roster_key(t) for t in teams}
        if len(teams) != count or len(keys) != count or keys & {roster_key(t) for t in excluded}:
            raise ValueError('roster uniqueness/exclusion violation')
        # Reserve immediately even if the round later crashes. Keep committed
        # teams separate so retrying the round can reproduce its original inputs.
        manifest['reservedTeams'] = list({roster_key(t): t for t in manifest.get('reservedTeams', []) + teams}.values())
        save()
        return teams

    def episode(folder, name, teams, actor, seat, model, opponent, seed, evaluate=False, extra=()):
        folder.mkdir(parents=True, exist_ok=True)
        teams_path = folder / 'teams.json'
        write_json(teams_path, teams)
        path = folder / f'{name}.json'
        argv = [*common, '--battle-agent', '--belief-champion', '--teams', teams_path, '--seat', seat,
                '--agent-actor', actor, '--agent-policy', model, '--agent-seed', seed, '--out', path]
        if opponent.get('path'):
            argv += ['--agent-opponent-policy', opponent['path']]
        else:
            argv += ['--agent-opponent', opponent['id']]
        if evaluate:
            argv += ['--agent-evaluate']
        return execute([*argv, *extra], path)

    def evaluate(folder, candidate, champion, seed, team_count, seen):
        all_rows, direct = [], []
        for field in range(2):
            field_seed = seed + field
            teams = rosters(folder / f'field-{field_seed}', team_count, field_seed, seen)
            seen.extend(teams)
            rng = random.Random(field_seed)
            for team in teams:
                rng.shuffle(team)
            cases = [(i, a, b, seat, actor, style) for i, (a, b) in enumerate(itertools.combinations(teams, 2))
                     for seat in [0, 1] for actor in [0, 1] for style in STYLES]
            def compare(case):
                i, a, b, seat, actor, style = case
                directory = folder / f'field-{field_seed}' / f'{i:03d}-{seat}-{actor}-{style}'
                row = dict(seed=field_seed, pairing=i, actor=actor, seat=seat, style=style)
                for name, model in [('candidate', candidate), ('champion', champion)]:
                    row[name] = episode(directory, name, [a, b], actor, seat, model,
                                        dict(id=style), field_seed, True)['score']
                h2h = None
                if style == 'balanced':
                    h2h = episode(directory, 'head-to-head', [a, b], actor, seat, candidate,
                                  dict(id='champion-agent', path=champion), field_seed, True)['score']
                return row, h2h
            with ThreadPoolExecutor(max_workers=args.workers) as pool:
                for row, h2h in pool.map(compare, cases):
                    all_rows.append(row)
                    if h2h is not None:
                        direct.append(h2h)
            print(f'{folder.name}: fresh field {field + 1}/2 finished', flush=True)
        result = assess(all_rows, sum(direct) / len(direct))
        write_json(folder / 'paired-outcomes.json', all_rows)
        write_json(folder / 'summary.json', result)
        return result

    try:
        frozen()
        schema = execute([*common, '--battle-agent', '--agent-schema', '--out', output / 'schema.json'], output / 'schema.json')
        if any(n.startswith('base_') for n in schema['featureNames']):
            raise ValueError('teacher action hints crossed the autonomous feature boundary')
        if 'current' not in manifest:
            initial = PPO(schema['featureNames'], seed=args.seed)
            initial.save(output / 'initial.json', output / 'initial-optimizer.json')
            manifest.update(current='initial.json', optimizer='initial-optimizer.json', champion='initial.json',
                            currentSHA256=digest(output / 'initial.json'), optimizerSHA256=digest(output / 'initial-optimizer.json'),
                            championSHA256=digest(output / 'initial.json'))
        if any(digest(output / manifest[k]) != manifest[k + 'SHA256'] for k in ['current', 'optimizer', 'champion']):
            raise ValueError('committed policy/optimizer changed')
        manifest.update(status='running', requestedRounds=args.rounds)
        save()
        for iteration in range(len(manifest['rounds']) + 1, args.rounds + 1):
            frozen()
            folder = output / f'round-{iteration:03d}'
            folder.mkdir(exist_ok=True)
            manifest['inProgress'] = dict(round=iteration, stage='training')
            save()
            # Work on a copy; a crash cannot partially advance the committed league.
            seen = copy.deepcopy(manifest['seenTeams'])
            new_teams = rosters(folder / 'new-training', args.train_teams, args.seed + iteration * 100, seen)
            seen.extend(new_teams)
            training_teams = manifest['trainingTeams'] + new_teams
            model = output / manifest['current']
            opponents = [dict(id=style) for style in STYLES]
            opponents.append(dict(id='self', path=str(model)))
            hashes = {digest(model)}
            for path in [manifest['champion'], *manifest['archive'][-4:]]:
                policy = output / path
                sha = digest(policy)
                if sha not in hashes:
                    opponents.append(dict(id='archive-' + sha[:12], path=str(policy)))
                    hashes.add(sha)
            weights = curriculum_weights(opponents, manifest['opponentScores'])
            rng = random.Random(args.seed + iteration)
            jobs = []
            for block in range(args.games // 4):
                # Retain earlier training experience, with half the blocks on new rosters.
                bank = new_teams if block % 2 == 0 else training_teams
                teams = copy.deepcopy(rng.sample(bank, 2))
                for team in teams:
                    rng.shuffle(team)
                opponent = rng.choices(opponents, weights=weights)[0]
                for seat, actor in itertools.product([0, 1], repeat=2):
                    jobs.append((len(jobs), teams, opponent, seat, actor))
            def train_game(job):
                index, teams, opponent, seat, actor = job
                game = episode(folder / 'training' / f'{index:04d}', 'episode', teams, actor, seat, model,
                               opponent, args.seed + iteration * 10000 + index)
                return game, dict(opponent=opponent['id'], score=game['score'])
            episodes, outcomes = [], []
            with ThreadPoolExecutor(max_workers=args.workers) as pool:
                for game, outcome in pool.map(train_game, jobs):
                    episodes.append(game)
                    outcomes.append(outcome)
                    if len(episodes) % 64 == 0:
                        print(f'Round {iteration}: {len(episodes)}/{args.games} training games', flush=True)
            if iteration == 1:
                # Verify all three decisions, cross-language inference and live-view
                # hidden-data independence before accepting any learning update.
                if {r['input']['kind'] for e in episodes for r in e['transitions']} != set(['throw', 'shield', 'switch']):
                    raise ValueError('training batch did not exercise all three decision kinds')
                index, teams, opponent, seat, actor = jobs[0]
                poisoned = episode(folder / 'public-audit', 'hidden-view', teams, actor, seat, model, opponent,
                                   args.seed + iteration * 10000, extra=['--agent-hidden-view-control'])
                if poisoned != episodes[0]:
                    raise ValueError('private view contents affected public agent trajectory')
                learner = PPO.load(model, output / manifest['optimizer'])
                for kind in ['throw', 'shield', 'switch']:
                    row = next(r for e in episodes for r in e['transitions'] if r['input']['kind'] == kind)
                    input_path = folder / 'public-audit' / f'{kind}-input.json'
                    write_json(input_path, row['input'])
                    path = input_path.with_name(kind + '-query.json')
                    query = execute([*common, '--battle-agent', '--belief-champion', '--agent-policy', model,
                                     '--agent-query', input_path, '--out', path], path)
                    np.testing.assert_allclose(query['x'], row['x'], rtol=1e-12, atol=1e-12)
                    output_values = learner.forward(np.asarray([row['x']]))[2]
                    mask = np.array([[i in row['input']['legal'] for i in range(3)]])
                    np.testing.assert_allclose(query['p'], masked_probabilities(output_values[:, :3], mask)[0], rtol=1e-10, atol=1e-10)
                    np.testing.assert_allclose(query['value'], output_values[0, 3], rtol=1e-10, atol=1e-10)
                manifest['publicBoundaryAudit'] = 'passed: all three heads, hidden-view trajectory parity, native/Python probabilities and value'
            learner = PPO.load(model, output / manifest['optimizer'])
            training = learner.update(episodes)
            candidate = folder / 'policy.json'
            optimizer = folder / 'optimizer.json'
            learner.save(candidate, optimizer)
            write_json(folder / 'training.json', dict(metrics=training, outcomes=outcomes,
                curriculum=[dict(opponent=o['id'], probability=p) for o, p in zip(opponents, weights)],
                behaviorPolicySHA256=digest(model), candidateSHA256=digest(candidate)))
            print(f'Round {iteration}: updated {training["decisions"]} decisions across all three heads', flush=True)
            manifest['inProgress'].update(stage='screening', training=training, candidateSHA256=digest(candidate))
            save()
            screen = evaluate(folder / 'screen', candidate, output / manifest['champion'],
                              args.seed + iteration * 100 + 10, args.screen_teams, seen)
            confirmation = None
            if screen['passed']:
                manifest['inProgress'].update(stage='confirmation', screen=screen)
                save()
                confirmation = evaluate(folder / 'confirmation', candidate, output / manifest['champion'],
                                        args.seed + iteration * 100 + 20, args.confirm_teams, seen)
            accepted = bool(confirmation and confirmation['passed'])
            if accepted:
                manifest['champion'] = str(candidate.relative_to(output))
                manifest['championSHA256'] = digest(candidate)
            # Continue learning even after rejection; keep champion separately.
            manifest.update(current=str(candidate.relative_to(output)), optimizer=str(optimizer.relative_to(output)),
                currentSHA256=digest(candidate), optimizerSHA256=digest(optimizer), seenTeams=seen, trainingTeams=training_teams,
                opponentScores=update_scores(manifest['opponentScores'], outcomes),
                archive=[*manifest['archive'], str(candidate.relative_to(output))])
            manifest['rounds'].append(dict(round=iteration, training=training, screen=screen, confirmation=confirmation,
                                           accepted=accepted, policy=manifest['current'], policySHA256=digest(candidate)))
            manifest.pop('inProgress', None)
            manifest.pop('reservedTeams', None)
            frozen()
            save()
            print(f'Round {iteration}: {"accepted research champion" if accepted else "checkpoint retained for learning; champion unchanged"}', flush=True)
        manifest['status'] = 'complete'
        save()
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        save()
        raise


if __name__ == '__main__':
    main()
