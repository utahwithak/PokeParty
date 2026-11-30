#!/usr/bin/env python3
"""Run bounded policy improvement rounds, retaining a simulator champion without deploying it."""

import argparse
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

from train_battler import ROOT, digest, integers, roster_key, summarize


def timestamp():
    return datetime.now(timezone.utc).isoformat()


def assess(summary, min_gain=0.005, min_head_to_head=0.51, max_style_loss=0.02):
    """Conservative experiment gates, not a statistical significance or deployment decision."""
    conditions = summary["conditions"]
    if not conditions:
        return ["no evaluation conditions"]
    failures = []
    if summary["meanFieldDelta"] < min_gain:
        failures.append("mean field gain below threshold")
    if any(c["meanFieldDelta"] < 0 for c in conditions):
        failures.append("field regression in an evaluation condition")
    if any(c["candidateVsBaseline"] < min_head_to_head for c in conditions):
        failures.append("head-to-head score below threshold in an evaluation condition")
    if any(delta < -max_style_loss for c in conditions for delta in c["fieldDelta"].values()):
        failures.append("regression against an opponent style exceeds threshold")
    return failures


def confirm(generator, inputs, baseline, candidate, exclusions, folder, seeds, biases,
            team_count, pool_size, margin, environment):
    folder.mkdir()
    reports = []
    excluded = {roster_key(t) for t in json.loads(exclusions.read_text())}
    for seed in seeds:
        for bias in biases:
            name = f"eval-{seed}-bias-{bias}"
            output = folder / f"{name}.json"
            command = [str(generator), str(inputs), str(pool_size), str(inputs),
                       "--blind-league", str(team_count), "--seed", str(seed), "--bias", str(bias),
                       "--offmeta", "30", "--exclude-teams", str(exclusions),
                       "--throw-chain", ",".join(map(str, baseline)),
                       "--throw-chain2", ",".join(map(str, [*baseline, candidate])),
                       "--margin", str(margin), "--players", "chain,chain2,rules-blind,engine-blind,nuke,spam",
                       "--league-report", str(output)]
            with (folder / "commands.jsonl").open("a") as log:
                log.write(json.dumps({"argv": command, "cwd": str(ROOT)}) + "\n")
            with (folder / f"{name}.log").open("w") as log:
                subprocess.run(command, cwd=ROOT, env=environment, stdout=log,
                               stderr=subprocess.STDOUT, check=True)
            report = json.loads(output.read_text())
            if excluded & {roster_key(t) for t in report["teams"]}:
                raise ValueError("confirmation evaluation overlaps training rosters")
            reports.append(report)
    result = summarize(reports)
    (folder / "summary.json").write_text(json.dumps(result, indent=2) + "\n")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-dir", type=Path, required=True, help="new directory for the entire loop")
    parser.add_argument("--team-counts", type=integers, default=[200, 300, 400],
                        help="training teams per round; number of values bounds the loop")
    parser.add_argument("--eval-teams", type=int, default=40)
    parser.add_argument("--confirm-teams", type=int, default=60)
    parser.add_argument("--pool-size", type=int, default=150)
    parser.add_argument("--sample", type=int, default=25)
    parser.add_argument("--margin", type=int, default=40)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--seed", type=int, default=210001)
    parser.add_argument("--biases", type=integers, default=[0, 10, 20])
    parser.add_argument("--min-gain", type=float, default=0.005)
    parser.add_argument("--min-head-to-head", type=float, default=0.51)
    parser.add_argument("--max-style-loss", type=float, default=0.02)
    parser.add_argument("--data-dir", type=Path, default=ROOT / "Core/bench/data")
    parser.add_argument("--generator", type=Path, default=ROOT / "rl/generate")
    parser.add_argument("--curriculum", type=Path, help="verified decision-label directory for every training round")
    parser.add_argument("--exclude-teams", type=Path, help="rosters already seen in earlier experiments")
    parser.add_argument("--opponent-population", type=Path, help="frozen archived-policy opponents for training")
    parser.add_argument("--base-chain", type=Path, nargs="+", default=[
        ROOT / "PokeParty/Resources/throw_policy_r1.json", ROOT / "PokeParty/Resources/throw_policy_r2.json"],
                        help="starting offline champion; live resources are only the default")
    args = parser.parse_args()
    if not 1 <= len(args.team_counts) <= 10 or min(args.team_counts) < 4:
        parser.error("specify one to ten rounds, with at least four training teams each")
    if min(args.eval_teams, args.confirm_teams, args.pool_size) < 4 or args.workers < 1 or args.seed < 0:
        parser.error("invalid team/pool counts, worker count or seed")
    if not 0 <= args.min_gain <= 1 or not 0.5 < args.min_head_to_head <= 1 or not 0 <= args.max_style_loss <= 1:
        parser.error("invalid acceptance thresholds")
    if not 1 <= args.sample <= 100 or args.margin < 0:
        parser.error("sample must be 1...100 and margin must be nonnegative")
    generator = args.generator.resolve()
    data_dir = args.data_dir.resolve()
    frozen = [generator, data_dir / "gamemaster.json", data_dir / "rankings-1500.json",
              ROOT / "Core/Sources/BattleCore/Resources/shield_policy.json",
              ROOT / "Core/Sources/BattleCore/Resources/switch_policy.json",
              *[p.resolve() for p in args.base_chain],
              ROOT / "rl/train_battler.py", ROOT / "rl/train_throw.py", ROOT / "rl/throw_training_metrics.py",
              Path(__file__).resolve(), ROOT / "rl/policy_population.py"]
    population = None
    if args.opponent_population:
        from policy_population import load_population
        population = load_population(args.opponent_population)
        root = args.opponent_population.resolve().parent
        frozen.append(args.opponent_population.resolve())
        frozen.append(root / population['exclusions']['path'])
        frozen.extend(root / entry['path'] for member in population['members'] for entry in member['chain'])
    if args.curriculum:
        frozen.extend(args.curriculum.resolve() / name for name in
                      ["labels.json", "throw_dataset.jsonl", "throw_meta.json", "exclude-teams.json"])
    if args.exclude_teams:
        frozen.append(args.exclude_teams.resolve())
    if any(not path.is_file() for path in frozen):
        parser.error("missing training inputs or generator; build with zsh rl/build.sh first")
    hashes = {str(path): digest(path) for path in frozen}
    folder = args.run_dir.resolve()
    folder.mkdir(parents=True, exist_ok=False)
    baseline_dir = folder / "baseline"
    baseline_dir.mkdir()
    champion = []
    for index, path in enumerate(args.base_chain):
        target = baseline_dir / f"throw_base_{index}.json"
        shutil.copyfile(path, target)
        champion.append(target)
    environment = dict(os.environ, RL_WORKERS=str(args.workers), OPENBLAS_NUM_THREADS=str(args.workers),
                       VECLIB_MAXIMUM_THREADS=str(args.workers), OMP_NUM_THREADS=str(args.workers))
    status = {"schemaVersion": 1, "started": timestamp(), "status": "running", "deployment": "unchanged",
              "configuration": {key: [str(x) if isinstance(x, Path) else x for x in value] if isinstance(value, list)
                                else str(value) if isinstance(value, Path) else value
                                for key, value in vars(args).items()},
              "frozenInputs": hashes, "champion": list(map(str, champion)), "rounds": [],
              "interpretation": "Acceptance selects an offline simulator champion; live validation is still required."}
    exclusions = folder / "all_seen_teams.json"
    seen_teams = []
    if args.exclude_teams:
        seen_teams.extend(json.loads(args.exclude_teams.read_text()))
    if args.curriculum:
        seen_teams.extend(json.loads((args.curriculum / "exclude-teams.json").read_text()))
    if population:
        root = args.opponent_population.resolve().parent
        seen_teams.extend(json.loads((root / population['exclusions']['path']).read_text()))
    exclusions.write_text(json.dumps(seen_teams) + "\n")

    def save():
        pending = folder / "loop.json.tmp"
        pending.write_text(json.dumps(status, indent=2) + "\n")
        pending.replace(folder / "loop.json")

    try:
        save()
        for index, team_count in enumerate(args.team_counts):
            for path, expected in hashes.items():
                if digest(Path(path)) != expected:
                    raise ValueError(f"training input changed during loop: {path}")
            round_dir = folder / f"round-{index + 1:03d}"
            train_seed = args.seed + index
            screen_seeds = [args.seed + 10000 + index * 10, args.seed + 10001 + index * 10]
            confirm_seeds = [args.seed + 20000 + index * 10, args.seed + 20001 + index * 10]
            entry = {"round": index + 1, "status": "training", "trainTeams": team_count,
                     "trainSeed": train_seed, "screenSeeds": screen_seeds, "confirmationSeeds": confirm_seeds,
                     "directory": str(round_dir), "accepted": False, "started": timestamp()}
            status["rounds"].append(entry)
            save()
            command = [sys.executable, str(ROOT / "rl/train_battler.py"), "--run-dir", str(round_dir),
                       "--generator", str(generator), "--data-dir", str(data_dir),
                       "--train-teams", str(team_count), "--eval-teams", str(args.eval_teams),
                       "--pool-size", str(args.pool_size), "--sample", str(args.sample),
                       "--train-seed", str(train_seed), "--eval-seeds", ",".join(map(str, screen_seeds)),
                       "--biases", ",".join(map(str, args.biases)), "--margin", str(args.margin)]
            if seen_teams:
                command.extend(["--exclude-teams", str(exclusions)])
            if args.curriculum:
                command.extend(["--curriculum", str(args.curriculum.resolve())])
            if args.opponent_population:
                command.extend(["--opponent-population", str(args.opponent_population.resolve())])
            command.extend(["--base-chain", *map(str, champion)])
            entry["command"] = command
            save()
            print(f"Round {index + 1}/{len(args.team_counts)}: training on {team_count} teams → {round_dir}", flush=True)
            with (folder / f"round-{index + 1:03d}.log").open("w") as log:
                subprocess.run(command, cwd=ROOT, env=environment, stdout=log, stderr=subprocess.STDOUT, check=True)
            seen_teams.extend(json.loads((round_dir / "training_teams.json").read_text()))
            # Confirmation cannot reuse a roster from this round's screening or an earlier round.
            for report_path in sorted(round_dir.glob("eval-*.json")):
                seen_teams.extend(json.loads(report_path.read_text())["teams"])
            exclusions.write_text(json.dumps(seen_teams) + "\n")
            screening = json.loads((round_dir / "summary.json").read_text())
            entry["screening"] = str(round_dir / "summary.json")
            entry["screenMeanFieldDelta"] = screening["meanFieldDelta"]
            reasons = assess(screening, args.min_gain, args.min_head_to_head, args.max_style_loss)
            if not reasons:
                entry["status"] = "confirming"
                save()
                print(f"Round {index + 1}: screening passed; checking fresh confirmation teams", flush=True)
                manifest = json.loads((round_dir / "manifest.json").read_text())
                base = [round_dir / "inputs" / f"throw_base_{i}.json" for i in range(len(champion))]
                candidate = round_dir / "throw_candidate.json"
                captured_generator = round_dir / "engine/generate"
                if digest(captured_generator) != manifest["generatorSHA256"] or digest(candidate) != manifest["candidateSHA256"]:
                    raise ValueError("candidate or captured generator changed before confirmation")
                confirmation = confirm(captured_generator, round_dir / "inputs", base, candidate, exclusions,
                                       round_dir / "confirmation", confirm_seeds, args.biases, args.confirm_teams,
                                       args.pool_size, args.margin, environment)
                for report_path in sorted((round_dir / "confirmation").glob("eval-*.json")):
                    seen_teams.extend(json.loads(report_path.read_text())["teams"])
                exclusions.write_text(json.dumps(seen_teams) + "\n")
                entry["confirmation"] = str(round_dir / "confirmation/summary.json")
                entry["confirmMeanFieldDelta"] = confirmation["meanFieldDelta"]
                reasons = assess(confirmation, args.min_gain, args.min_head_to_head, args.max_style_loss)
                if not reasons:
                    champion = [*base, candidate]
                    entry["accepted"] = True
                    status["champion"] = list(map(str, champion))
            entry.update(status="accepted" if entry["accepted"] else "rejected", reasons=reasons, finished=timestamp())
            save()
            print(f"Round {index + 1}: {entry['status']}, screening field change {screening['meanFieldDelta']:+.2%}", flush=True)
        status.update(status="complete", finished=timestamp())
        save()
        print(f"Loop complete. Status and champion: {folder / 'loop.json'}. Live weights unchanged.", flush=True)
    except BaseException as error:
        status.update(status="interrupted" if isinstance(error, KeyboardInterrupt) else "failed", error=str(error),
                      finished=timestamp())
        if status["rounds"] and status["rounds"][-1]["status"] in ("training", "confirming"):
            status["rounds"][-1]["status"] = status["status"]
        save()
        raise


if __name__ == "__main__":
    main()
