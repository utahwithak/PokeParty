#!/usr/bin/env python3
"""Measure tactical headroom on fixed champion losses; never train or promote a policy."""

import argparse
import json
import os
import random
import shutil
import subprocess
from pathlib import Path

from review_battler import policy_games
from training_artifacts import review_inputs
from train_battler import ROOT, digest, roster_key


def select_cases(reports, count, seed):
    """Balance known losses across opponent styles and seats, without outcome search."""
    strata, seen = {}, set()
    for report in reports:
        opponents = set(report['players']) - {'chain', 'chain2'}
        for (opponent, a, b, seat), outcome in policy_games(report, 'chain', opponents).items():
            if outcome['score'] != 0:
                continue
            teams = [report['teams'][a], report['teams'][b]]
            key = (opponent, seat, report['energyBias'], json.dumps(teams, sort_keys=True))
            if key in seen:
                continue
            seen.add(key)
            strata.setdefault((opponent, seat), []).append(dict(opponent=opponent, seat=seat,
                seed=report['seed'], energyBias=report['energyBias'], teams=teams,
                baseline=dict(score=outcome['score'], rating=outcome['rating'])))
    rng = random.Random(seed)
    for rows in strata.values():
        rng.shuffle(rows)
    result = []
    while len(result) < count and any(strata.values()):
        for key in sorted(strata):
            if strata[key] and len(result) < count:
                result.append(strata[key].pop())
    if len(result) != count:
        raise ValueError('not enough distinct champion losses for the requested cases')
    return result


def validate_result(case, report, categories=None):
    if report['baseline']['outcome'] != case['baseline']:
        raise ValueError('instrumented baseline did not reproduce archived champion outcome')
    if 'privileged' not in report['information']:
        raise ValueError('search information boundary missing')
    if report['originalChoiceChecks'] != len(report['baseline']['decisions']):
        raise ValueError('original decisions were not all verified')
    expected = {'throw', 'shield', 'switch', 'combined'} if categories is None else set(categories)
    if set(report['searches']) != expected:
        raise ValueError('missing tactical category')
    base = case['baseline']
    for name, search in report['searches'].items():
        outcome = search['best']
        if (outcome['score'], outcome['rating']) < (base['score'], base['rating']):
            raise ValueError('search discarded its baseline fallback')
        if not search['replayVerified'] or not 0 <= search['rollouts'] <= report['budgetPerCategory']:
            raise ValueError('unverified or unbounded search')
        script = search['script']
        if len(script) > report['depth'] or [s['index'] for s in script] != sorted({s['index'] for s in script}):
            raise ValueError('invalid decision sequence')
        allowed = {'throw', 'shield', 'switch'} if name == 'combined' else {name}
        for step in script:
            if step['kind'] not in allowed:
                raise ValueError('category intervention leaked')
            if not 0 <= step['index'] < len(search['decisions']):
                raise ValueError('script index outside verified trace')
            decision = search['decisions'][step['index']]
            if (decision['index'] != step['index'] or decision['kind'] != step['kind']
                    or step['action'] not in decision['legal'] or decision['chosen'] != step['action']):
                raise ValueError('script disagrees with verified decision trace')


def summarize(results):
    summary = {}
    for name in ['throw', 'shield', 'switch', 'combined']:
        rows = [r['searches'][name] for r in results]
        summary[name] = dict(cases=len(rows), wins=sum(s['best']['score'] == 1 for s in rows),
            ties=sum(s['best']['score'] == .5 for s in rows),
            meanRatingGain=sum(s['best']['rating'] - r['baseline']['outcome']['rating']
                               for r, s in zip(results, rows)) / len(rows),
            multiDecisionWins=sum(s['best']['score'] == 1 and len(s['script']) > 1 for s in rows),
            budgetExhaustedCases=sum(s['budgetExhausted'] for s in rows))
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source_run', type=Path, help='completed training/refinement with fixed champion in chain')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--exclude-teams', type=Path, required=True)
    parser.add_argument('--cases', type=int, default=12)
    parser.add_argument('--seed', type=int, default=1300001)
    parser.add_argument('--depth', type=int, default=3)
    parser.add_argument('--width', type=int, default=6)
    parser.add_argument('--budget', type=int, default=1600, help='rollouts per category per case')
    args = parser.parse_args()
    if not 1 <= args.cases <= 100 or not 1 <= args.depth <= 4 or not 1 <= args.width <= 32 or args.budget < 1:
        parser.error('invalid benchmark bounds')
    source = args.source_run.resolve()
    artifacts = review_inputs(source)
    reports = [json.loads(p.read_text()) for p in artifacts['reports']]
    cases = select_cases(reports, args.cases, args.seed)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    engine = output / 'engine'
    engine.mkdir()
    generator = engine / 'generate'
    shutil.copy2(args.generator, generator)
    bundle = args.generator.parent / 'PokePartyCore_BattleCore.bundle'
    if bundle.is_dir():
        shutil.copytree(bundle, engine / bundle.name)
    shutil.copy2(ROOT / 'rl/main.swift', engine / 'main.swift')
    shutil.copy2(Path(__file__), output / 'benchmark-source.py')
    excluded = json.loads(args.exclude_teams.read_text())
    for report in reports:
        excluded.extend(report['teams'])
    if (source / 'excluded_teams.json').exists():
        excluded.extend(json.loads((source / 'excluded_teams.json').read_text()))
    exclusions = output / 'all_seen_teams.json'
    exclusions.write_text(json.dumps(list({roster_key(t): t for t in excluded}.values())) + '\n')
    config = artifacts['manifest']['configuration']
    chain = [output / 'inputs' / f'throw_base_{i}.json' for i in range(len(config['base_chain']))]
    manifest = dict(schemaVersion=1, status='running', deployment='unchanged', sourceRun=str(source),
        sourceManifestSHA256=digest(artifacts['manifestPath']),
        reportsSHA256={p.name: digest(p) for p in artifacts['reports']},
        generatorSHA256=digest(generator), inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
        allSeenTeamsSHA256=digest(exclusions), configuration=dict(cases=args.cases, seed=args.seed,
        depth=args.depth, width=args.width, budgetPerCategory=args.budget), cases=[],
        information='privileged simulator search', observablePolicyResult=None,
        limitations=['Selected known champion losses, not an unbiased win-rate benchmark.',
            'Search ranks exact full-state outcomes; shield/switch hooks also use privileged opponent information.',
            'Bounded beam search can miss winning sequences. Failure to rescue never proves optimal play.',
            'Opponent policy is fixed, not an adapting adversary or minimax solution.',
            'Only existing switch seams are explored, not arbitrary mid-segment switches or live input delays.',
            'No observable-state policy has been trained or evaluated by this diagnostic.'])

    def save():
        pending = output / 'benchmark.json.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(output / 'benchmark.json')

    results = []
    try:
        save()
        for index, case in enumerate(cases, 1):
            if digest(generator) != manifest['generatorSHA256'] or any(
                    digest(output / 'inputs' / name) != expected for name, expected in manifest['inputSHA256'].items()):
                raise ValueError('captured benchmark input changed')
            folder = output / f'case-{index:03d}'
            folder.mkdir()
            teams = folder / 'teams.json'
            teams.write_text(json.dumps(case['teams']) + '\n')
            report_path = folder / 'search.json'
            command = [generator, output / 'inputs', config['pool_size'], output / 'inputs',
                '--tactical-search', '--teams', teams, '--out', report_path,
                '--throw-chain', ','.join(map(str, chain)), '--margin', config['margin'],
                '--opponent', case['opponent'], '--seat', case['seat'], '--bias', case['energyBias'],
                '--search-depth', args.depth, '--beam-width', args.width, '--search-budget', args.budget]
            entry = dict(case, directory=str(folder), command=list(map(str, command)))
            manifest['cases'].append(entry)
            save()
            with (folder / 'search.log').open('w') as log:
                subprocess.run(entry['command'], cwd=ROOT, env=dict(os.environ, RL_WORKERS='1'),
                               stdout=log, stderr=subprocess.STDOUT, check=True)
            result = json.loads(report_path.read_text())
            validate_result(case, result)
            entry.update(status='complete', reportSHA256=digest(report_path))
            results.append(result)
            manifest['summary'] = summarize(results)
            save()
            print(f'Case {index}/{len(cases)} verified: ' + ', '.join(
                f'{k}={v["best"]["score"]:g}' for k, v in sorted(result['searches'].items())), flush=True)
        manifest['status'] = 'complete'
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
