#!/usr/bin/env python3
"""Bounded exact-replay research with sparse corrections to the public coach."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import traceback

import numpy as np

import coach_iteration as ci
from coach_validation import assess_gate, evaluation_banks, grouped_holdout, value_diagnostics
from start_verified_training import digest, verify_frozen


def ensemble(nets):
    """Export the exact mean of independent MLPs in the native two-ReLU format."""
    first = nets[0]
    if any(n.names != first.names or n.rules_version != first.rules_version for n in nets):
        raise ValueError('ensemble schemas differ')
    widths = [n.hidden for n in nets]
    result = ci.Net(first.names, hidden=sum(widths), rules_version=first.rules_version)
    result.p[0] = np.concatenate([n.p[0] for n in nets], axis=1)
    result.p[1] = np.concatenate([n.p[1] for n in nets])
    result.p[2] = np.zeros((sum(widths), sum(widths)))
    offset = 0
    for n in nets:
        result.p[2][offset:offset+n.hidden, offset:offset+n.hidden] = n.p[2]
        offset += n.hidden
    result.p[3] = np.concatenate([n.p[3] for n in nets])
    result.p[4] = np.concatenate([n.p[4] / len(nets) for n in nets])
    result.p[5] = np.mean([n.p[5] for n in nets], axis=0)
    return result


def splits(groups, seed):
    """Stable whole-game fit / margin-calibration / diagnostic partitions."""
    audit = grouped_holdout(groups, seed)
    calibration = grouped_holdout(groups, seed + 104729, fraction=1 / 9) & ~audit
    fit = ~(audit | calibration)
    if not fit.any() or not calibration.any():
        raise ValueError('insufficient independent games for three partitions')
    return fit, calibration, audit


def bootstrap_weights(groups, seed):
    unique, inverse = np.unique(groups, return_inverse=True)
    rng = np.random.default_rng(seed)
    counts = np.bincount(rng.integers(len(unique), size=len(unique)), minlength=len(unique))
    return counts[inverse].astype(float)


def paired_interval(candidate_path, coach_path, seed):
    """Bootstrap whole paired matchups, preserving both seats and all styles."""
    candidate = json.loads(Path(candidate_path).read_text())['games']
    coach = json.loads(Path(coach_path).read_text())['games']
    if len(candidate) != len(coach) or not candidate:
        raise ValueError('paired evaluation lengths differ')
    grouped = {}
    for a, b in zip(candidate, coach):
        if {k: v for k, v in a.items() if k != 'score'} != {k: v for k, v in b.items() if k != 'score'}:
            raise ValueError('evaluation inputs are not paired')
        key = json.dumps([a['teams'], a['seed']], sort_keys=True)
        grouped.setdefault(key, []).append(a['score'] - b['score'])
    values = np.asarray([np.mean(v) for v in grouped.values()])
    if len({len(v) for v in grouped.values()}) != 1:
        raise ValueError('matchup clusters have unequal weights')
    rng = np.random.default_rng(seed)
    means = values[rng.integers(len(values), size=(3000, len(values)))].mean(axis=1)
    return dict(matchups=len(values), mean=float(values.mean()),
                lower95=float(np.quantile(means, .025)), upper95=float(np.quantile(means, .975)),
                interpretation='Descriptive paired matchup bootstrap; repeated selection is not an independent final test.')


def collect(runner, teams, baseline, run, config, round_number, previous):
    games = ci.matchups(teams, config['games'], random.Random(config['seed'] * 1000 + round_number))
    packets = runner.many(games, baseline, 'branch', config['branches'])
    mismatches = sum(p['prefixMismatches'] for p in packets)
    if mismatches:
        raise ValueError(f'{mismatches} inconsistent replay prefixes')
    rows = [(i, label) for i, p in enumerate(packets) for label in p['labels']]
    legal = np.zeros((len(rows), 3), bool)
    q = np.full((len(rows), 3), np.nan)
    for i, (_, label) in enumerate(rows):
        if label['base'] != int(np.argmax(label['x'][-3:])):
            raise ValueError('collection baseline diverged from the public coach')
        legal[i, label['legal']] = True
        for action in label['legal']:
            q[i, action] = label['q'][action]
        if not np.isfinite(q[i, legal[i]]).all():
            raise ValueError('missing legal replay outcomes')
    data = dict(x=np.asarray([l['x'] for _, l in rows]), legal=legal, q=q,
                kinds=np.asarray([l['kind'] for _, l in rows]),
                game=np.asarray([round_number * 10_000_000 + i for i, _ in rows]))
    if previous is not None:
        data = {k: np.concatenate([previous[k], data[k]]) for k in data}
    temporary = run / 'labels.tmp.npz'
    np.savez_compressed(temporary, **data)
    os.replace(temporary, run / 'labels.npz')
    return data, dict(games=len(games), newLabels=len(rows), replayMismatches=mismatches)


def candidates(data, names, config, round_number, run, log):
    fit, calibration, audit = splits(data['game'], config['seed'])
    coach = data['x'][:, -3:].argmax(1)
    if not data['legal'][np.arange(len(coach)), coach].all():
        raise ValueError('coach hint is not a legal action')
    models, reports = [], {}
    for kind_index, kind in enumerate(ci.KINDS):
        selected = data['kinds'] == kind
        training = fit & selected
        calibration_kind = calibration & selected
        if training.sum() < 100 or calibration_kind.sum() < 50:
            reports[kind] = dict(skipped='insufficient independent training/calibration data')
            continue
        nets = []
        for member in range(3):
            seed = config['seed'] + round_number * 100 + kind_index * 10 + member
            net = ci.Net(names, hidden=64, seed=seed)
            weights = bootstrap_weights(data['game'][training], seed)
            net.fit_values(data['x'][training], data['legal'][training], data['q'][training], weights,
                           epochs=config['epochs'], lr=.0005, seed=seed)
            nets.append(net)
        net = ensemble(nets)
        predicted = net.forward(data['x'])[2][:, :3]
        best = np.where(data['legal'], predicted, -np.inf).argmax(1)
        index = np.arange(len(best))
        gain = predicted[index, best] - predicted[index, coach]
        realised = data['q'][index, best] - data['q'][index, coach]
        margins = []
        for margin in [.04, .08, .12, .20]:
            changed = calibration_kind & (best != coach) & (gain > margin)
            count, games = int(changed.sum()), int(len(np.unique(data['game'][changed])))
            mean = float(realised[changed].mean()) if count else None
            margins.append(dict(margin=margin, overrides=count, games=games, meanGain=mean))
        eligible = [m for m in margins if m['overrides'] >= 30 and m['games'] >= 15 and m['meanGain'] > 0]
        # Calibration only nominates experiments. Complete paired battles decide acceptance.
        chosen = max(eligible, key=lambda m: m['meanGain']) if eligible else None
        reports[kind] = dict(calibration=margins, chosen=chosen,
            audit=value_diagnostics(predicted, data['legal'], data['q'], coach, data['kinds'],
                                    audit & selected, chosen['margin'] if chosen else .20))
        if chosen is None:
            log(f'round {round_number} {kind}: no positive calibrated correction; keep coach')
            continue
        path = run / f'round-{round_number:03d}-{kind}-ensemble.json'
        net.save(path, f'Three game-bootstrap value fits, {kind} only; no policy distillation')
        model = json.loads(path.read_text())
        for budget in [1, 3]:
            candidate = run / f'round-{round_number:03d}-{kind}-cap{budget}.json'
            ci.write_json(candidate, dict(model, decision='q-margin', margin=chosen['margin'],
                kindMargins={k: 1e9 for k in ci.KINDS if k != kind}, maximumOverrides=budget))
            models.append(candidate)
        log(f'round {round_number} {kind}: margin {chosen["margin"]}; test 1 and 3 changes per battle')
    ci.write_json(run / f'round-{round_number:03d}-calibration.json', reports)
    return models


def work(run):
    job_path = run / 'training.json'
    job = json.loads(job_path.read_text())
    config = job['configuration']
    log = ci.log_to(run)
    runner = ci.Runner(run, config['workers'])
    banks = json.loads((run / 'team_banks.json').read_text())
    screen, confirm = evaluation_banks(banks['heldOut'], config['seed'])
    names = json.loads((run / 'coach.json').read_text())['featureNames']
    baseline = run / 'coach.json'
    state = dict(round=0, champion='coach.json', rulesVersion=ci.RULES_VERSION, history=[],
                 source=str(run), teamBanksSHA256=job['teamBanksSHA256'])
    data = None

    def save(status, phase):
        job.update(status=status, phase=phase, pid=os.getpid(), updatedAt=datetime.now(timezone.utc).isoformat())
        ci.write_json(job_path, job)
        ci.write_json(run / 'state.json', state)

    try:
        for r in range(1, config['rounds'] + 1):
            if (run / 'STOP').exists():
                break
            verify_frozen(run, job)
            if digest(run / 'team_banks.json') != job['teamBanksSHA256'] or digest(baseline) != job['coachSHA256']:
                raise ValueError('frozen team banks or coach changed')
            save('running', f'round_{r}_collect')
            data, collection = collect(runner, banks['training'], baseline, run, config, r, data)
            log(f'round {r}: {collection}; {len(data["game"])} pooled labels, coach continuation')
            save('running', f'round_{r}_fit')
            models = candidates(data, names, config, r, run, log)
            report = dict(round=r, collection=collection, candidates={}, selected=None)
            save('running', f'round_{r}_screen')
            games = ci.field(screen, config['screenField'], random.Random(config['seed'] + r * 2))
            coach_scores = run / f'round-{r:03d}-screen-coach.json'
            coach_result = runner.evaluate(games, baseline, scores_path=coach_scores) if models else None
            passing = []
            for candidate in models:
                scores = run / f'{candidate.stem}-screen-scores.json'
                result = runner.evaluate(games, candidate, scores_path=scores)
                assessment = assess_gate(result, coach_result, .005, .01, .01)
                report['candidates'][candidate.name] = dict(screen=result, coachScreen=coach_result,
                    assessment=assessment, paired=paired_interval(scores, coach_scores, config['seed'] + r))
                log(f'{candidate.name}: screen gain {assessment["gain"]:+.4f}; passed={assessment["passed"]}')
                if assessment['passed']:
                    passing.append((assessment['gain'], candidate))
                ci.write_json(run / f'round-{r:03d}-gate.json', report)
            # Nominate just one candidate before looking at any confirmation results.
            if passing:
                _, candidate = max(passing, key=lambda item: item[0])
                report['selected'] = candidate.name
                ci.write_json(run / f'round-{r:03d}-gate.json', report)
                save('running', f'round_{r}_confirm')
                games = ci.field(confirm, config['confirmField'], random.Random(config['seed'] + r * 2 + 1))
                paths = [run / f'round-{r:03d}-confirm-{name}.json' for name in ['candidate', 'coach']]
                result = runner.evaluate(games, candidate, scores_path=paths[0])
                coach_result = runner.evaluate(games, baseline, scores_path=paths[1])
                assessment = assess_gate(result, coach_result, .005, .01, .01)
                interval = paired_interval(*paths, config['seed'] + r)
                accepted = assessment['passed'] and interval['lower95'] > 0
                incumbent_check = None
                if accepted and state['champion'] != 'coach.json':
                    incumbent = runner.evaluate(games, run / state['champion'])
                    incumbent_check = assess_gate(result, incumbent, .005, .01, .01)
                    accepted = incumbent_check['passed']
                report['confirmation'] = dict(candidate=result, coach=coach_result,
                    assessment=assessment, paired=interval, incumbent=incumbent_check, accepted=accepted)
                if accepted:
                    state['champion'] = candidate.name
                log(f'{candidate.name}: confirmation gain {assessment["gain"]:+.4f}, '
                    f'paired interval [{interval["lower95"]:+.4f}, {interval["upper95"]:+.4f}]; accepted={accepted}')
            ci.write_json(run / f'round-{r:03d}-gate.json', report)
            state['history'].append(report)
            state['round'] = r
            save('running', f'round_{r}_finished')
        job['retainedPolicy'] = state['champion']
        save('stopped' if (run / 'STOP').exists() else 'complete', 'finished')
    except BaseException as error:
        job['error'] = f'{type(error).__name__}: {error}'
        save('failed', job.get('phase', 'startup'))
        traceback.print_exc()
        raise


def start(args):
    source, run = args.source.resolve(), args.output.resolve()
    source_job = json.loads((source / 'training.json').read_text())
    verify_frozen(source, source_job)
    source_state = json.loads((source / 'state.json').read_text())
    ci.require_rules(source_state)
    if digest(source / 'team_banks.json') != source_state['teamBanksSHA256']:
        raise ValueError('source team banks changed')
    run.mkdir(parents=True, exist_ok=False)
    for folder in ['inputs', 'engine']:
        shutil.copytree(source / folder, run / folder)
    shutil.copy2(source / 'team_banks.json', run / 'team_banks.json')
    (run / 'source').mkdir()
    for name in ['selective_coach_training.py', 'coach_iteration.py', 'coach_validation.py', 'start_verified_training.py']:
        shutil.copy2(Path(__file__).parent / name, run / 'source' / name)
    # Keep the actual native source snapshot used to build the copied executable.
    shutil.copytree(source / 'source', run / 'native_provenance')
    model = json.loads((source / 'round-000.json').read_text())
    ci.require_rules(model)
    if model['featureNames'][-3:] != ['coach_action_0', 'coach_action_1', 'coach_action_2']:
        raise ValueError('requires explicit public-coach feature schema')
    ci.write_json(run / 'coach.json', dict(model, decision='q-margin', margin=1e9,
                                         kindMargins={}, maximumOverrides=0))
    job = dict(status='prepared', phase='startup', rulesVersion=ci.RULES_VERSION,
        createdAt=datetime.now(timezone.utc).isoformat(), deployment='unchanged',
        sourceRun=str(source), sourceManifestSHA256=digest(source / 'training.json'),
        generatorSHA256=digest(run / 'engine/generate'), teamBanksSHA256=digest(run / 'team_banks.json'),
        coachSHA256=digest(run / 'coach.json'),
        sourceSHA256={p.name: digest(p) for p in (run / 'source').iterdir() if p.is_file()},
        inputSHA256={p.name: digest(p) for p in (run / 'inputs').iterdir() if p.is_file()},
        configuration=dict(rounds=args.rounds, games=args.games, branches=args.branches,
            workers=args.workers, seed=args.seed, epochs=args.epochs,
            screenField=args.screen_field, confirmField=args.confirm_field),
        protocol='Exact public-coach baseline; per-kind game-bootstrap ensembles; calibrated margins; '
                 '1/3 overrides per battle; roster-disjoint paired screen/confirmation; no distillation.',
        limitations=['Simulator research, not live-game evidence.',
                     'Historical roster banks and repeated selection are not an untouched final test.',
                     'Remaining chance-buff, equal-Attack CMP and battle-clock approximations are unchanged.'])
    ci.write_json(run / 'training.json', job)
    environment = dict(os.environ, VECLIB_MAXIMUM_THREADS='1', OPENBLAS_NUM_THREADS='1', OMP_NUM_THREADS='1')
    with (run / 'training.log').open('ab') as stream:
        process = subprocess.Popen([sys.executable, str(run / 'source/selective_coach_training.py'), '_work', str(run)],
            cwd=run, env=environment, stdin=subprocess.DEVNULL, stdout=stream,
            stderr=subprocess.STDOUT, start_new_session=True)
    (run / 'worker.pid').write_text(str(process.pid) + '\n')
    print(json.dumps(dict(run=str(run), pid=process.pid, configuration=job['configuration']), indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('start')
    p.add_argument('--source', required=True, type=Path)
    p.add_argument('--output', required=True, type=Path)
    p.add_argument('--rounds', type=int, default=3)
    p.add_argument('--games', type=int, default=4000)
    p.add_argument('--branches', type=int, default=12)
    p.add_argument('--workers', type=int, default=4)
    p.add_argument('--seed', type=int, default=7000101)
    p.add_argument('--epochs', type=int, default=30)
    p.add_argument('--screen-field', type=int, default=100)
    p.add_argument('--confirm-field', type=int, default=200)
    p = sub.add_parser('_work')
    p.add_argument('run', type=Path)
    args = parser.parse_args()
    if args.command == '_work':
        work(args.run.resolve())
    else:
        if min(args.rounds, args.games, args.branches, args.workers, args.epochs,
               args.screen_field, args.confirm_field) < 1 or args.seed < 0:
            parser.error('counts must be positive and seed nonnegative')
        start(args)


if __name__ == '__main__':
    main()
