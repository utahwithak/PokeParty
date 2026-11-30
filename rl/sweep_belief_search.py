#!/usr/bin/env python3
"""Develop intervention budgets, margins and belief priors on consumed fields; never confirmation."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import threading

import numpy as np

from train_battler import ROOT, digest, roster_key


def pick_cases(rows, blocks, seed):
    groups = {}
    for row in rows:
        groups.setdefault((row['seed'], row['style']), {}).setdefault(row['pairing'], []).append(row)
    rng = random.Random(seed)
    result = []
    for key in sorted(groups):
        pairs = list(groups[key])
        rng.shuffle(pairs)
        for pair in pairs[:blocks]:
            block = groups[key][pair]
            if {(r['seat'], r['actor']) for r in block} != {(0,0), (0,1), (1,0), (1,1)} or len(block) != 4:
                raise ValueError('development blocks require both assignments and both actors')
            result.extend(block)
    return result


def metrics(rows, name):
    def difference(group, control):
        return sum(r[name]-r[control] for r in group) / len(group)
    fields = [dict(seed=seed, difference=difference([r for r in rows if r['seed']==seed], 'reference'))
              for seed in sorted({r['seed'] for r in rows})]
    styles = [dict(style=style, difference=difference([r for r in rows if r['style']==style], 'reference'),
                   anchorDifference=difference([r for r in rows if r['style']==style], 'anchor'))
              for style in sorted({r['style'] for r in rows})]
    actors = [dict(actor=actor, difference=difference([r for r in rows if r['actor']==actor], 'reference')) for actor in [0,1]]
    times = [t for r in rows for t in r['timings'][name]]
    gain = difference(rows, 'reference')
    p95 = float(np.quantile(times, .95)) if times else 0
    eligible = gain > 0 and all(r['difference'] >= 0 for r in actors) and all(
        r['anchorDifference'] >= 0 and r['difference'] >= -.02 for r in styles) and p95 <= 100
    return dict(name=name, cases=len(rows), referenceDifference=gain, anchorDifference=difference(rows, 'anchor'),
                fields=fields, styles=styles, actors=actors, p95Milliseconds=p95, developmentEligible=eligible)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--generator', type=Path, default=ROOT / 'rl/generate')
    parser.add_argument('--blocks', type=int, default=4)
    parser.add_argument('--workers', type=int, default=2)
    parser.add_argument('--seed', type=int, default=1850001)
    parser.add_argument('--variants', default='single:1:500,double:2:500,strict:10000:2000')
    parser.add_argument('--style-model', type=Path)
    args = parser.parse_args()
    if not 1 <= args.blocks <= 16 or not 1 <= args.workers <= 4:
        parser.error('invalid development bounds')
    variants = []
    for specification in args.variants.split(','):
        parts = specification.split(':')
        if len(parts) not in [3,4,5]:
            parser.error('variants require name:budget:margin[:prior[:continuation]]')
        name, maximum, margin = parts[:3]
        prior = parts[3] if len(parts)>=4 else 'ranked'
        continuation = parts[4] if len(parts)==5 else 'reference'
        if continuation not in ['reference', 'mixture', 'adaptive', 'adaptive-uniform', 'adaptive-evidence', 'adaptive-guarded']:
            parser.error('invalid rollout continuation')
        if prior not in ['ranked','bench','moves','both','tracked','tracked-energy']:
            parser.error('invalid prior variant')
        if not name.replace('-', '').replace('_', '').isalnum() or name in ['anchor','reference']:
            parser.error('invalid variant name')
        if not 0 <= int(maximum) <= 10000 or not 0 <= int(margin) <= 10000:
            parser.error('invalid intervention budget/margin')
        variants.append(dict(name=name, maximum=int(maximum), margin=int(margin), prior=prior, continuation=continuation))
    if not 1 <= len(variants) <= 6 or len({v['name'] for v in variants}) != len(variants):
        parser.error('one to six distinct variants required')
    source = args.source.resolve()
    original = json.loads((source / 'evaluation.json').read_text())
    config = original['configuration']
    if original['status'] != 'complete' or not config.get('champion') or config.get('reference_search'):
        raise ValueError('completed unrestricted public-champion search experiment required')
    if any(digest(source / 'inputs' / n) != sha for n, sha in original['inputSHA256'].items()):
        raise ValueError('source inputs changed')
    if any(v['continuation'] in ['adaptive', 'adaptive-evidence', 'adaptive-guarded'] for v in variants):
        if args.style_model is None:
            parser.error('adaptive continuations require --style-model')
        model = json.loads(args.style_model.read_text())
        if not model.get('classificationGatePassed'):
            raise ValueError('style classifier must pass its separate roster-disjoint validation gate')
        learned = set(model['trainingRosterKeys']) | set(model['validationRosterKeys'])
        consumed = {'+'.join(roster_key(t)) for t in json.loads((source / 'all_seen_teams.json').read_text())}
        if not learned or learned & consumed:
            raise ValueError('style classifier rosters overlap development experiment')
    cases = pick_cases(json.loads((source / 'paired-outcomes.json').read_text()), args.blocks, args.seed)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copytree(source / 'inputs', output / 'inputs')
    if args.style_model:
        shutil.copy2(args.style_model, output / 'style_model.json')
    shutil.copy2(source / 'all_seen_teams.json', output / 'all_seen_teams.json')
    engine = output / 'engine'
    engine.mkdir()
    generator = engine / 'generate'
    shutil.copy2(args.generator, generator)
    shutil.copytree(args.generator.parent / 'PokePartyCore_BattleCore.bundle', engine / 'PokePartyCore_BattleCore.bundle')
    snapshot = output / 'source'
    snapshot.mkdir()
    for name in ['sweep_belief_search.py','BeliefSwitchLab.swift','PublicChampionPilot.swift', 'PublicTrackerAudit.swift','PublicOpponentStyle.swift','main.swift']:
        shutil.copy2(ROOT / 'rl' / name, snapshot / name)
    for path in ['Core/Sources/BattleCore/PublicBattleObservation.swift', 'PokeParty/Engine/OpponentTracker.swift',
                 'PokeParty/Engine/OpponentCatalog.swift', 'PokeParty/Engine/FormPrintGallery.swift',
                 'PokeParty/Services/OpponentNameMatcher.swift', 'PokeParty/Services/OpponentTypeReader.swift']:
        shutil.copy2(ROOT / path, snapshot / Path(path).name)
    commands = [json.loads(line) for line in (source / 'commands.jsonl').read_text().splitlines()]
    pool_size = next(c['argv'][2] for c in commands if '--belief-lab' in c['argv'])
    common = [generator, output / 'inputs', pool_size, output / 'inputs']
    manifest = dict(status='running', usage='development only: previously consumed rosters', deployment='unchanged',
        sourceManifestSHA256=digest(source / 'evaluation.json'), generatorSHA256=digest(generator),
        inputSHA256={p.name:digest(p) for p in (output/'inputs').iterdir()},
        sourceSHA256={p.name:digest(p) for p in snapshot.iterdir()},
        selection=dict(blocks=args.blocks, cases=len(cases), seed=args.seed), variants=variants, completedCases=0,
        styleModelSHA256=digest(output/'style_model.json') if args.style_model else None,
        interpretation='Variant selection on consumed data; any selected variant needs untouched confirmation.')
    results = []
    lock = threading.Lock()

    def save():
        (output/'paired-outcomes.json').write_text(json.dumps(results)+'\n')
        temporary = output/'sweep.json.tmp'
        temporary.write_text(json.dumps(manifest,indent=2)+'\n')
        temporary.replace(output/'sweep.json')

    def episode(case, directory, name, search=False, maximum=10000, margin=500, collect=False, prior='ranked', continuation='reference'):
        path = directory/f'{name}.json'
        argv = [*common,'--belief-lab','--belief-champion','--teams',directory/'teams.json','--seat',case['seat'],
                '--belief-actor',case['actor'],'--belief-opponent',case['style'],'--worlds',config['worlds'],
                '--belief-seed',7001,'--belief-max-changes',maximum,'--belief-margin-bps',margin,'--belief-prior',prior,
                '--belief-continuation',continuation,'--out',path]
        if search: argv.append('--belief-search-player')
        if continuation in ['adaptive', 'adaptive-evidence', 'adaptive-guarded']: argv.extend(['--belief-style-model', output/'style_model.json'])
        if collect: argv.append('--collect')
        argv = list(map(str,argv))
        with lock, (output/'commands.jsonl').open('a') as stream:
            stream.write(json.dumps(dict(argv=argv,cwd=str(ROOT)))+'\n')
        with path.with_suffix('.log').open('w') as stream:
            subprocess.run(argv,cwd=ROOT,stdout=stream,stderr=subprocess.STDOUT,check=True,
                env=dict(os.environ,RL_WORKERS='1',VECLIB_MAXIMUM_THREADS='1',OPENBLAS_NUM_THREADS='1'))
        result=json.loads(path.read_text())
        if result['searchOverrides'] > maximum or result['beliefPrior'] != prior:
            raise ValueError('intervention budget exceeded')
        if result['beliefContinuation'] != continuation:
            raise ValueError('incorrect rollout continuation')
        return result

    def evaluate(item):
        index,case=item
        directory=output/f'case-{index:03d}'
        directory.mkdir()
        old=source/f"field-{case['seed']}"/f"{case['pairing']:03d}-{case['seat']}-{case['style']}-actor{case['actor']}"
        shutil.copy2(old/'teams.json',directory/'teams.json')
        anchor=episode(case,directory,'anchor')
        reference=episode(case,directory,'reference',search=True)
        if anchor['score']!=case['baseline'] or reference['score']!=case['search']:
            raise ValueError('archived reference outcomes did not reproduce')
        row=dict(case,anchor=anchor['score'],reference=reference['score'],timings={})
        for variant in variants:
            run=episode(case,directory,variant['name'],search=True,maximum=variant['maximum'],margin=variant['margin'],
                        prior=variant['prior'],continuation=variant['continuation'])
            row[variant['name']]=run['score']
            row['timings'][variant['name']]=run['searchDecisionMilliseconds']
        return row

    try:
        save()
        # A zero-change search must preserve the complete public baseline trajectory.
        check=output/'zero-control'
        check.mkdir()
        c=cases[0]
        old=source/f"field-{c['seed']}"/f"{c['pairing']:03d}-{c['seat']}-{c['style']}-actor{c['actor']}"
        shutil.copy2(old/'teams.json',check/'teams.json')
        anchor=episode(c,check,'anchor',collect=True)
        zero=episode(c,check,'zero',search=True,maximum=0,collect=True)
        if zero['score']!=anchor['score'] or zero['labels']!=anchor['labels'] or zero['searchOverrides']!=0:
            raise ValueError('zero-intervention search changed baseline trajectory')
        manifest['zeroBudgetControl']='passed: score and complete public trajectory identical'
        with ThreadPoolExecutor(max_workers=args.workers) as workers:
            for start in range(0,len(cases),args.workers*8):
                for row in workers.map(evaluate,list(enumerate(cases[start:start+args.workers*8],start))):
                    results.append(row)
                    manifest['completedCases']=len(results)
                save()
                print(f'Development cases {len(results)}/{len(cases)}',flush=True)
        reports=[metrics(results,v['name']) for v in variants]
        eligible=[r for r in reports if r['developmentEligible']]
        manifest.update(status='complete',results=reports,
            selected=max(eligible,key=lambda r:r['referenceDifference'])['name'] if eligible else None)
        if digest(generator)!=manifest['generatorSHA256'] or any(digest(output/'inputs'/n)!=s for n,s in manifest['inputSHA256'].items()):
            raise ValueError('frozen development context changed')
        if args.style_model and digest(output/'style_model.json') != manifest['styleModelSHA256']:
            raise ValueError('frozen style model changed')
    except BaseException as error:
        manifest.update(status='interrupted' if isinstance(error,KeyboardInterrupt) else 'failed',error=str(error))
        raise
    finally:
        save()


if __name__=='__main__':
    main()
