#!/usr/bin/env python3
"""Measure actions a policy actually takes; does not train or promote it."""

import argparse
import concurrent.futures as cf
import json
import os
from pathlib import Path
import random
import shutil
import subprocess

from audit_throw_replay import digest
from coach_iteration import GENERATOR, field, load_banks, write_json


def action_counts(episodes, game_master):
    costs = {move['moveId']: move['energy'] for move in game_master['moves']}
    counts = dict(throwDecisions=0, holdsWhileChargedReady=0, chargedMoves=0,
                  cheaperMoveWithExpensiveReadyAndShields=0, shieldDecisions=0, shields=0,
                  voluntarySwitchDecisions=0, voluntarySwitches=0,
                  forcedReplacementChoices=0, forcedReplacements=0)
    for episode in episodes:
        for transition in episode['transitions']:
            data, action = transition['input'], transition['a']
            if action not in data['legal']:
                raise ValueError('recorded an illegal action')
            observation = data['observation']
            if data['kind'] == 'throw':
                counts['throwDecisions'] += 1
                counts['holdsWhileChargedReady'] += action == 0
                counts['chargedMoves'] += action > 0
                own = observation['own'][observation['active']]
                charges = own['charged']
                if action > 0:
                    chosen = costs[charges[action - 1]]
                    highest = max(costs[move] for move in charges)
                    counts['cheaperMoveWithExpensiveReadyAndShields'] += (
                        observation['opponentShields'] > 0 and own['energy'] >= highest and chosen < highest)
            elif data['kind'] == 'shield':
                counts['shieldDecisions'] += 1
                counts['shields'] += action == 1
            elif data['kind'] == 'switch':
                if observation['mandatory']:
                    counts['forcedReplacementChoices'] += 1
                    counts['forcedReplacements'] += action > 0
                else:
                    counts['voluntarySwitchDecisions'] += 1
                    counts['voluntarySwitches'] += action > 0
            else:
                raise ValueError('unrecognized decision kind')
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('run', type=Path)
    parser.add_argument('--policy', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=GENERATOR)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--hints', action='store_true')
    parser.add_argument('--coach', action='store_true')
    parser.add_argument('--field', type=int, default=4)
    parser.add_argument('--seed', type=int, default=4000099)
    parser.add_argument('--workers', type=int, default=2)
    args = parser.parse_args()
    if min(args.field, args.workers) < 1 or args.seed < 0:
        parser.error('counts must be positive and seed nonnegative')
    output, run = args.output.resolve(), args.run.resolve()
    state = json.loads((run / 'state.json').read_text())
    frozen = run / 'team_banks.json'
    if frozen.exists():
        if state.get('teamBanksSHA256') and digest(frozen) != state['teamBanksSHA256']:
            raise ValueError('frozen team banks changed')
        teams = json.loads(frozen.read_text())['heldOut']
    else:
        _, teams = load_banks(Path(state['source']))
    games = field(teams, args.field, random.Random(args.seed))
    output.mkdir(parents=True, exist_ok=False)
    policy = output / 'policy.json'
    shutil.copy2(args.policy, policy)
    game_master = json.loads((run / 'inputs/gamemaster.json').read_text())
    environment = dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1')

    def one(item):
        index, game = item
        folder = output / f'game-{index:04d}'
        folder.mkdir()
        write_json(folder / 'teams.json', game['teams'])
        command = list(map(str, [args.generator.resolve(), run / 'inputs', 150, run / 'inputs', '--battle-agent',
                                '--belief-champion', '--agent-evaluate', '--agent-collect', '--teams', folder / 'teams.json',
                                '--seat', 0, '--agent-actor', game['actor'], '--agent-opponent', game['style'],
                                '--agent-seed', game['seed'], '--agent-policy', policy, '--out', folder / 'episode.json']))
        command += (['--agent-hints'] if args.hints else []) + (['--agent-coach'] if args.coach else [])
        write_json(folder / 'command.json', command)
        with (folder / 'command.log').open('w') as stream:
            subprocess.run(command, cwd=output, env=environment, stdout=stream, stderr=subprocess.STDOUT, check=True)
        return json.loads((folder / 'episode.json').read_text())

    generator_hash = digest(args.generator)
    with cf.ThreadPoolExecutor(args.workers) as pool:
        episodes = list(pool.map(one, enumerate(games)))
    if digest(args.generator) != generator_hash:
        raise ValueError('generator changed during action audit')
    report = dict(status='complete', games=len(episodes), policySHA256=digest(policy),
                  generatorSHA256=generator_hash, gamemasterSHA256=digest(run / 'inputs/gamemaster.json'),
                  coach=args.coach, hints=args.hints, seed=args.seed, actions=action_counts(episodes, game_master),
                  limitations=['Simulator probes on a small historical roster field, not live recordings.',
                               'Transitions include only decisions with multiple legal choices.',
                               'A cheap charged move can be a bait, but intent cannot be inferred from a move alone.',
                               'Holding while a charged move is affordable demonstrates farming capability, not optimal farming.'])
    write_json(output / 'audit.json', report)
    print(json.dumps(report, indent=2), flush=True)


if __name__ == '__main__':
    main()
