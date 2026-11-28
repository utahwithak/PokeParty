#!/usr/bin/env python3
"""Compare paired simulator outcomes and export replayable candidate regressions."""

import argparse
import json
import os
import shutil
import subprocess
from pathlib import Path

from train_battler import ROOT, digest


def policy_games(report, policy, opponents):
    games = {}
    for game in report["games"]:
        if game["playerA"] == policy and game["playerB"] in opponents:
            opponent, seat = game["playerB"], 0
        elif game["playerB"] == policy and game["playerA"] in opponents:
            opponent, seat = game["playerA"], 1
        else:
            continue
        if game["scoreA"] not in (0, 0.5, 1):
            raise ValueError("invalid simulator score")
        if any(not 0 <= game[key] < len(report["teams"]) for key in ("teamA", "teamB")):
            raise ValueError("game references an unknown team")
        key = (opponent, game["teamA"], game["teamB"], seat)
        if key in games:
            raise ValueError("duplicate game for a policy and scenario")
        games[key] = {"score": game["scoreA"] if seat == 0 else 1 - game["scoreA"],
                      "rating": game["ratingA"] if seat == 0 else 1000 - game["ratingA"]}
    return games


def paired_games(report):
    opponents = sorted(set(report["players"]) - {"chain", "chain2"})
    if not opponents or not {"chain", "chain2"}.issubset(report["players"]):
        raise ValueError("report needs a baseline, a candidate, and opponents")
    baseline = policy_games(report, "chain", opponents)
    candidate = policy_games(report, "chain2", opponents)
    if not baseline or baseline.keys() != candidate.keys():
        raise ValueError("baseline/candidate scenarios are not paired")
    pairs = []
    for key in sorted(baseline):
        opponent, team_a, team_b, seat = key
        pairs.append({"opponent": opponent, "teamA": team_a, "teamB": team_b, "seat": seat,
                      "baselineScore": baseline[key]["score"], "candidateScore": candidate[key]["score"],
                      "baselineRating": baseline[key]["rating"], "candidateRating": candidate[key]["rating"],
                      "delta": candidate[key]["score"] - baseline[key]["score"]})
    return pairs


def condition_summary(report, pairs):
    field = {}
    for name in sorted({pair["opponent"] for pair in pairs}):
        rows = [pair for pair in pairs if pair["opponent"] == name]
        field[name] = {
            "pairedGames": len(rows),
            "baselineScore": sum(row["baselineScore"] for row in rows) / len(rows),
            "candidateScore": sum(row["candidateScore"] for row in rows) / len(rows),
            "delta": sum(row["delta"] for row in rows) / len(rows),
            "improvedGames": sum(row["delta"] > 0 for row in rows),
            "regressedGames": sum(row["delta"] < 0 for row in rows),
            "winsToLosses": sum(row["baselineScore"] == 1 and row["candidateScore"] == 0 for row in rows),
        }
    return {"seed": report["seed"], "energyBias": report["energyBias"], "field": field,
            "meanFieldDelta": sum(row["delta"] for row in field.values()) / len(field)}


def select_regressions(cases, count):
    """Prefer score losses and diverse team pairings instead of repeated seats/biases."""
    ordered = sorted((case for case in cases if case["delta"] < 0), key=lambda c: (
        c["delta"], c["candidateRating"] - c["baselineRating"], c["seed"], c["energyBias"], c["opponent"], c["seat"]))
    selected, seen = [], set()
    for case in ordered:
        key = json.dumps([case["teams"], case["opponent"]], sort_keys=True)
        if key in seen:
            continue
        seen.add(key)
        selected.append(case)
        if len(selected) == count:
            break
    return selected if count else []


def verify_replay(case, replay):
    pairs = paired_games(replay)
    match = next((row for row in pairs if row["opponent"] == case["opponent"]
                  and row["teamA"] == 0 and row["teamB"] == 1 and row["seat"] == case["seat"]), None)
    if match is None or any(match[key] != case[key] for key in (
            "baselineScore", "candidateScore", "baselineRating", "candidateRating")):
        raise ValueError("replay did not reproduce the recorded policy outcomes and ratings")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run_dir", type=Path, help="completed single-round training directory")
    parser.add_argument("--output", type=Path, help="new output directory; default: run_dir/review")
    parser.add_argument("--cases", type=int, default=10)
    parser.add_argument("--replay", action="store_true", help="replay exported cases and verify both policy outcomes")
    parser.add_argument("--generator", type=Path,
                        help="optional rebuilt replay engine; archived inputs stay fixed and outcomes must still match")
    args = parser.parse_args()
    if not 0 <= args.cases <= 100:
        parser.error("cases must be 0...100")
    run_dir = args.run_dir.resolve()
    manifest = json.loads((run_dir / "manifest.json").read_text())
    if manifest["status"] != "complete":
        parser.error("only completed rounds can be reviewed")
    generator, candidate = run_dir / "engine/generate", run_dir / "throw_candidate.json"
    if digest(generator) != manifest["generatorSHA256"] or digest(candidate) != manifest["candidateSHA256"]:
        parser.error("captured generator or candidate changed after training")
    replay_generator = args.generator.resolve() if args.generator else generator
    if not replay_generator.is_file():
        parser.error("replay generator does not exist")
    for name, entry in manifest["inputs"].items():
        if digest(run_dir / "inputs" / name) != entry["sha256"]:
            parser.error(f"captured input changed: {name}")
    config = manifest["configuration"]
    chain = [run_dir / "inputs" / f"throw_base_{index}.json" for index in range(len(config["base_chain"]))]
    reports, cases, conditions = {}, [], []
    for seed in config["eval_seeds"]:
        for bias in config["biases"]:
            path = run_dir / f"eval-{seed}-bias-{bias}.json"
            report = json.loads(path.read_text())
            if report["seed"] != seed or report["energyBias"] != bias:
                parser.error("evaluation condition does not match its manifest")
            expected_games = len(report["teams"]) * (len(report["teams"]) - 1) // 2
            expected_games *= len(report["players"]) * (len(report["players"]) - 1) // 2 * 4
            if len(report["games"]) != expected_games:
                parser.error("incomplete league report")
            pairs = paired_games(report)
            conditions.append(condition_summary(report, pairs))
            reports[path.name] = digest(path)
            for pair in pairs:
                if pair["delta"] < 0:
                    cases.append({**pair, "seed": seed, "energyBias": bias, "report": str(path),
                                  "teams": [report["teams"][pair["teamA"]], report["teams"][pair["teamB"]]]})
    output = args.output.resolve() if args.output else run_dir / "review"
    output.mkdir(parents=True, exist_ok=False)
    if args.generator:
        # Preserve an override too, so future builds cannot change saved reproduction commands.
        engine_dir = output / "engine"
        engine_dir.mkdir()
        shutil.copy2(replay_generator, engine_dir / "generate")
        bundle = replay_generator.parent / "PokePartyCore_BattleCore.bundle"
        if bundle.is_dir():
            shutil.copytree(bundle, engine_dir / bundle.name)
        replay_generator = engine_dir / "generate"
    review = {"schemaVersion": 1, "status": "running", "sourceRun": str(run_dir),
              "sourceManifestSHA256": digest(run_dir / "manifest.json"), "reportsSHA256": reports,
              "capturedGeneratorSHA256": manifest["generatorSHA256"],
              "replayGeneratorSHA256": digest(replay_generator), "usesCapturedGenerator": args.generator is None,
              "conditions": conditions, "cases": [], "deployment": "unchanged",
              "limitations": ["Cases reproduce complete simulator matchups, not individual decision mistakes.",
                              "These evaluation cases are diagnostic; training on them requires new held-out evaluation.",
                              "The simulator still differs from live observation, shield/switch information and input timing."]}
    try:
        for index, case in enumerate(select_regressions(cases, args.cases), 1):
            folder = output / f"case-{index:03d}"
            folder.mkdir()
            teams_path = folder / "teams.json"
            teams_path.write_text(json.dumps(case["teams"], indent=2) + "\n")
            replay_path = folder / "replay.json"
            command = [str(replay_generator), str(run_dir / "inputs"), str(config["pool_size"]), str(run_dir / "inputs"),
                       "--blind-league", "2", "--teams", str(teams_path), "--seed", str(case["seed"]),
                       "--bias", str(case["energyBias"]), "--offmeta", "0",
                       "--throw-chain", ",".join(map(str, chain)),
                       "--throw-chain2", ",".join(map(str, [*chain, candidate])), "--margin", str(config["margin"]),
                       "--players", "chain,chain2," + case["opponent"], "--league-report", str(replay_path)]
            entry = {**case, "directory": str(folder), "command": command, "cwd": str(ROOT), "replayVerified": False}
            review["cases"].append(entry)
            (folder / "case.json").write_text(json.dumps(entry, indent=2) + "\n")
            if args.replay:
                with (folder / "replay.log").open("w") as log:
                    subprocess.run(command, cwd=ROOT, env=dict(os.environ, RL_WORKERS="1"),
                                   stdout=log, stderr=subprocess.STDOUT, check=True)
                verify_replay(case, json.loads(replay_path.read_text()))
                entry["replayVerified"] = True
                (folder / "case.json").write_text(json.dumps(entry, indent=2) + "\n")
        review["status"] = "complete"
    except BaseException as error:
        review.update(status="failed", error=str(error))
        raise
    finally:
        (output / "review.json").write_text(json.dumps(review, indent=2) + "\n")
    print(f"Reviewed {len(conditions)} conditions; exported {len(review['cases'])} regression cases → {output / 'review.json'}")
    if args.replay:
        print("All exported cases reproduced both policy scores and ratings exactly.")


if __name__ == "__main__":
    main()
