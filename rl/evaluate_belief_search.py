#!/usr/bin/env python3
"""Evaluate online public-belief search before attempting further distillation."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import itertools
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import threading

import numpy as np

from train_battler import ROOT, digest, roster_key


STYLES = ('balanced', 'pressure', 'patient')


def mirror_controls(rows):
    controls = {}
    for row in rows:
        if row['style'] == 'champion':
            controls.setdefault((row['seed'], row['pairing'], row['seat']), []).append(row)
    if any(len(group) != 2 or {r['actor'] for r in group} != {0, 1}
           or sum(r.get('anchor', r['baseline']) for r in group) != 1 for group in controls.values()):
        raise ValueError('identical public champion self-play is not complementary across actor labels')
    return dict(checkedGames=2 * len(controls), passed=bool(controls))


def summarize(rows, times, field_count, styles=STYLES):
    def score(group):
        return dict(pairedGames=len(group), baselineScore=sum(r['baseline'] for r in group) / len(group),
                    searchScore=sum(r['search'] for r in group) / len(group),
                    difference=sum(r['search'] - r['baseline'] for r in group) / len(group))
    fields = [dict(seed=seed, **score([r for r in rows if r['seed'] == seed])) for seed in sorted({r['seed'] for r in rows})]
    actors = [dict(actor=actor, **score([r for r in rows if r.get('actor') == actor]))
              for actor in sorted({r['actor'] for r in rows if 'actor' in r})]
    styles = [dict(style=style, **score([r for r in rows if r['style'] == style])) for style in styles]
    latency = dict(decisions=len(times), p50Milliseconds=float(np.quantile(times, .5)),
                   p95Milliseconds=float(np.quantile(times, .95)), maxMilliseconds=max(times)) if times else {}
    overall = score(rows)
    checks = dict(meanGainAtLeastTwoPoints=overall['difference'] >= .02,
                  positiveOnAtLeastThreeQuartersOfFields=sum(f['difference'] > 0 for f in fields) >= (3 * field_count + 3) // 4,
                  positiveAgainstEachStyle=all(s['difference'] > 0 for s in styles),
                  positiveInBothSimulatorSeats=all(a['difference'] > 0 for a in actors),
                  searchP95Within100Milliseconds=bool(times) and latency['p95Milliseconds'] <= 100)
    anchor = {}
    if rows and 'anchor' in rows[0]:
        anchor = dict(score=sum(r['anchor'] for r in rows) / len(rows),
                      candidateDifference=sum(r['search']-r['anchor'] for r in rows) / len(rows))
        checks['positiveAgainstOriginalChampionInEveryStyle'] = all(
            sum(r['search']-r['anchor'] for r in rows if r['style']==style['style']) > 0 for style in styles)
    return dict(**overall, fields=fields, styles=styles, actors=actors, anchor=anchor, latency=latency, checks=checks,
                passed=all(checks.values()),
                interpretation='Descriptive field/style replication with correlated roster pairings; not statistical proof or incumbent promotion.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path, help='completed public-belief experiment with frozen inputs')
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--exclude-teams', required=True, type=Path)
    parser.add_argument('--fields', type=int, default=4)
    parser.add_argument('--teams', type=int, default=16)
    parser.add_argument('--worlds', type=int, default=16)
    parser.add_argument('--workers', type=int, default=2)
    parser.add_argument('--seed', type=int, default=1790001)
    parser.add_argument('--champion', action='store_true', help='project archived champion weights through the public boundary')
    parser.add_argument('--styles', default=','.join(STYLES))
    parser.add_argument('--max-changes', type=int, default=10000)
    parser.add_argument('--margin-bps', type=int, default=500)
    parser.add_argument('--reference-search', action='store_true', help='compare against unrestricted search and retain original champion as anchor')
    parser.add_argument('--prior', choices=['ranked','bench','moves','both','tracked','tracked-energy'], default='ranked')
    parser.add_argument('--continuation', choices=['reference', 'mixture', 'adaptive', 'adaptive-uniform', 'adaptive-evidence', 'adaptive-guarded'], default='reference')
    parser.add_argument('--style-model', type=Path)
    parser.add_argument('--randomize-leads', action='store_true', help='choose each roster lead independently of rank; preserve remaining bench order')
    args = parser.parse_args()
    if not 0 <= args.max_changes <= 10000 or not 0 <= args.margin_bps <= 10000:
        parser.error('invalid search intervention budget or margin')
    styles = args.styles.split(',')
    if len(set(styles)) != len(styles) or not styles or set(styles) - {*STYLES, 'champion'} or ('champion' in styles and not args.champion):
        parser.error('invalid styles or missing public champion adapter')
    if not 2 <= args.fields <= 8 or not 4 <= args.teams <= 24 or not 1 <= args.worlds <= 64 or not 1 <= args.workers <= 4 or args.seed < 0:
        parser.error('invalid bounded evaluation')
    source = args.source.resolve()
    if args.continuation in ['adaptive', 'adaptive-evidence', 'adaptive-guarded']:
        if args.style_model is None or not args.champion:
            parser.error('adaptive continuations require --style-model and --champion')
        model = json.loads(args.style_model.read_text())
        if not model.get('classificationGatePassed'):
            raise ValueError('style classifier did not pass separate validation')
        learned = set(model['trainingRosterKeys']) | set(model['validationRosterKeys'])
        supplied_exclusions = {'+'.join(roster_key(t)) for t in json.loads(args.exclude_teams.read_text())}
        if not learned or not learned.issubset(supplied_exclusions):
            raise ValueError('fresh fields must exclude every classifier training and validation roster')
    original = json.loads((source / 'learning.json').read_text())
    if original['status'] != 'complete' or any(digest(source / 'inputs' / name) != sha for name, sha in original['inputSHA256'].items()):
        raise ValueError('source experiment must be complete with intact frozen inputs')
    commands = [json.loads(line) for line in (source / 'commands.jsonl').read_text().splitlines()]
    consumed_seeds = {int(c['argv'][c['argv'].index('--seed') + 1]) for c in commands if '--seed' in c['argv']}
    if consumed_seeds.intersection(range(args.seed, args.seed + args.fields)):
        raise ValueError('evaluation needs fresh seeds')
    # Recover the public pool size from an actual captured native command.
    pool_size = next(c['argv'][2] for c in commands if '--belief-lab' in c['argv'])
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    if args.style_model:
        shutil.copy2(args.style_model, output / 'style_model.json')
    engine = output / 'engine'
    engine.mkdir()
    generator = engine / 'generate'
    shutil.copy2(args.generator, generator)
    bundle = args.generator.parent / 'PokePartyCore_BattleCore.bundle'
    shutil.copytree(bundle, engine / bundle.name)
    scripts = output / 'source'
    scripts.mkdir()
    paths = ['rl/evaluate_belief_search.py', 'rl/BeliefSwitchLab.swift', 'rl/PublicChampionPilot.swift', 'rl/PublicTrackerAudit.swift', 'rl/PublicOpponentStyle.swift', 'Core/Sources/BattleCore/PublicBattleObservation.swift',
             'PokeParty/Engine/OpponentTracker.swift', 'PokeParty/Engine/OpponentCatalog.swift',
             'PokeParty/Engine/FormPrintGallery.swift', 'PokeParty/Services/OpponentNameMatcher.swift', 'PokeParty/Services/OpponentTypeReader.swift', 'rl/main.swift',
             'Core/Sources/BattleCore/ThreeVThreeBattle.swift', 'Core/Sources/BattleCore/SwitchObservation.swift',
             'Core/Sources/BattleCore/ShieldObservation.swift', 'Core/Sources/BattleCore/Battle.swift']
    for path in paths:
        shutil.copy2(ROOT / path, scripts / Path(path).name)
    excluded = json.loads(args.exclude_teams.read_text()) + json.loads((source / 'all_seen_teams.json').read_text())
    exclusions = output / 'all_seen_teams.json'
    outcomes, times = [], []
    manifest = dict(status='running', stage='fresh-rosters', deployment='unchanged',
        configuration={k: str(v) if isinstance(v, Path) else v for k, v in vars(args).items()},
        generatorSHA256=digest(generator), inputSHA256={p.name: digest(p) for p in (output / 'inputs').iterdir()},
        sourceSHA256={p.name: digest(p) for p in scripts.iterdir()}, sourceManifestSHA256=digest(source / 'learning.json'),
        completedFields=0, completedPairedGames=0,
        styleModelSHA256=digest(output / 'style_model.json') if args.style_model else None,
        reference='unrestricted public search' if args.reference_search else 'public-projected champion' if args.champion else 'safe observable baseline',
        criteria=dict(minimumMeanGain=.02, minimumPositiveFieldFraction=.75, eachStylePositive=True,
                      eachActorPositive=True, searchP95Milliseconds=100),
        limitations=['Controlled public-belief switch research, not an incumbent comparison.',
            'Exact public animation and cooldown tracking assumed; not measured from live video.',
            'Ranked move/stat priors and broad energy samples are uncalibrated.',
            'Counter-swap boundary phases and unobserved ability/status state remain approximate.',
            'Actual opponents are three synthetic styles and an optional projected champion, not human players.',
            'Rollout continuations use the configured reference, mixture or public-behavior adaptation; style predictions are imperfect.',
            'The public champion adapter uses fixed energy 40 and averages shield logits over public move hypotheses.',
            'Search timing excludes process startup and I/O; concurrent CLI measurements are not device latency.',
            'Shared roster pairings are correlated. Passing descriptive criteria is not statistical proof.'])

    def save():
        exclusions.write_text(json.dumps(list({roster_key(t): t for t in excluded}.values())) + '\n')
        manifest['exclusionsSHA256'] = digest(exclusions)
        (output / 'paired-outcomes.json').write_text(json.dumps(outcomes) + '\n')
        pending = output / 'evaluation.json.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(output / 'evaluation.json')

    lock = threading.Lock()
    common = [generator, output / 'inputs', pool_size, output / 'inputs']

    def execute(argv, path):
        argv = list(map(str, argv))
        with lock, (output / 'commands.jsonl').open('a') as stream:
            stream.write(json.dumps(dict(argv=argv, cwd=str(ROOT))) + '\n')
        with path.open('w') as stream:
            subprocess.run(argv, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True,
                env=dict(os.environ, RL_WORKERS='1', VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1'))

    def frozen():
        if digest(generator) != manifest['generatorSHA256'] or any(digest(output / 'inputs' / name) != sha for name, sha in manifest['inputSHA256'].items()):
            raise ValueError('frozen evaluation context changed')
        if args.style_model and digest(output / 'style_model.json') != manifest['styleModelSHA256']:
            raise ValueError('frozen style model changed')

    def evaluate(case):
        seed, index, a, b, seat, style, actor = case
        directory = output / f'field-{seed}' / f'{index:03d}-{seat}-{style}-actor{actor}'
        directory.mkdir(parents=True)
        teams = directory / 'teams.json'
        teams.write_text(json.dumps([a, b]) + '\n')
        row = dict(seed=seed, pairing=index, seat=seat, style=style, actor=actor)
        measurements = []
        for name in (['anchor', 'baseline', 'search'] if args.reference_search else ['baseline', 'search']):
            path = directory / f'{name}.json'
            argv = [*common, '--belief-lab', '--teams', teams, '--seat', seat, '--belief-opponent', style, '--belief-actor', actor,
                    '--worlds', args.worlds, '--belief-seed', 7001, '--out', path]
            if name == 'search' or (name == 'baseline' and args.reference_search):
                argv.append('--belief-search-player')
            if name == 'search':
                argv.extend(['--belief-max-changes', args.max_changes, '--belief-margin-bps', args.margin_bps, '--belief-prior', args.prior,
                             '--belief-continuation', args.continuation])
                if args.continuation in ['adaptive', 'adaptive-evidence', 'adaptive-guarded']:
                    argv.extend(['--belief-style-model', output / 'style_model.json'])
                    argv.extend(['--belief-style-trace', directory / 'search-style.json'])
            if args.champion:
                argv.append('--belief-champion')
            execute(argv, path.with_suffix('.log'))
            episode = json.loads(path.read_text())
            if episode['featureNames'][-1] != 'after_charged_move' or episode['actorSide'] != actor:
                raise ValueError('generator lacks resumed-timing observation schema')
            row[name] = episode['score']
            if name == 'search':
                if episode['searchOverrides'] > args.max_changes:
                    raise ValueError('candidate exceeded intervention budget')
                if episode['beliefPrior'] != args.prior:
                    raise ValueError('candidate used a different belief prior')
                if episode['beliefContinuation'] != args.continuation:
                    raise ValueError('candidate used a different rollout continuation')
                measurements = episode['searchDecisionMilliseconds']
                if not all(np.isfinite(t) and t >= 0 for t in measurements):
                    raise ValueError('invalid monotonic search timings')
        return row, measurements

    try:
        save()
        for seed in range(args.seed, args.seed + args.fields):
            frozen()
            report = output / f'fresh-rosters-{seed}.json'
            execute([*common, '--blind-league', args.teams, '--seed', seed, '--offmeta', 30, '--players', 'rules-blind,nuke',
                     '--exclude-teams', exclusions, '--league-report', report], report.with_suffix('.log'))
            teams = json.loads(report.read_text())['teams']
            keys = {roster_key(t) for t in teams}
            if len(teams) != args.teams or len(keys) != len(teams) or keys & {roster_key(t) for t in excluded}:
                raise ValueError('fresh roster count, uniqueness or exclusion check failed')
            excluded.extend(teams)
            if args.randomize_leads:
                lead_rng = random.Random(seed ^ 0x1EAD)
                teams = [team[lead:lead+1] + team[:lead] + team[lead+1:]
                         for team in teams for lead in [lead_rng.randrange(3)]]
            (output / f'field-teams-{seed}.json').write_text(json.dumps(teams) + '\n')
            manifest['stage'] = f'evaluating-{seed}'
            save()
            cases = [(seed, i, a, b, seat, style, actor) for i, (a, b) in enumerate(itertools.combinations(teams, 2))
                     for seat in [0, 1] for style in styles for actor in [0, 1]]
            with ThreadPoolExecutor(max_workers=args.workers) as workers:
                for start in range(0, len(cases), args.workers * 8):
                    for row, measurements in workers.map(evaluate, cases[start:start + args.workers * 8]):
                        outcomes.append(row)
                        times.extend(measurements)
                        if len(outcomes) % 120 == 0:
                            manifest['completedPairedGames'] = len(outcomes)
                            save()
                            print(f"Completed {len(outcomes)} paired comparisons", flush=True)
            manifest['completedFields'] += 1
            manifest['completedPairedGames'] = len(outcomes)
            save()
            print(f'Completed fresh field {seed}', flush=True)
        frozen()
        manifest['baselineMirrorSymmetry'] = mirror_controls(outcomes)
        manifest.update(status='complete', stage='complete', results=summarize(outcomes, times, args.fields, styles),
                        promotion='public projection evaluated; original privileged incumbent unchanged' if args.champion else 'not evaluated against incumbent')
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error, KeyboardInterrupt) else 'failed', error=str(error))
        raise
    finally:
        save()


if __name__ == '__main__':
    main()
