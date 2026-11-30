#!/usr/bin/env python3
"""One isolated throw-policy improvement round. Never replaces deployed weights."""

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def roster_key(team):
    # Ignore ordering: a different lead is still the same held-out roster.
    return tuple(sorted(member["speciesId"].removesuffix("_shadow") for member in team))


def rates(report, player):
    totals = {}
    for game in report["games"]:
        if game["playerA"] == player:
            opponent, score = game["playerB"], game["scoreA"]
        elif game["playerB"] == player:
            opponent, score = game["playerA"], 1 - game["scoreA"]
        else:
            continue
        item = totals.setdefault(opponent, {"score": 0, "games": 0})
        item["score"] += score
        item["games"] += 1
    return {opponent: item["score"] / item["games"] for opponent, item in totals.items()}


def summarize(reports):
    """Report each fixed condition separately; repeated teams/seats are not independent samples."""
    conditions = []
    for report in reports:
        baseline, candidate = rates(report, "chain"), rates(report, "chain2")
        field = sorted(set(baseline) & set(candidate))
        if not field or "chain" not in candidate:
            raise ValueError("evaluation is missing baseline, candidate, or shared opponents")
        differences = {name: candidate[name] - baseline[name] for name in field}
        conditions.append({
            "seed": report["seed"], "energyBias": report["energyBias"],
            "games": len(report["games"]),
            "candidateVsBaseline": candidate["chain"],
            "baselineVsField": {name: baseline[name] for name in field},
            "candidateVsField": {name: candidate[name] for name in field},
            "fieldDelta": differences,
            "meanFieldDelta": sum(differences.values()) / len(differences),
        })
    worst_delta = min(c["meanFieldDelta"] for c in conditions)
    return {
        "schemaVersion": 1,
        "conditions": conditions,
        "meanFieldDelta": sum(c["meanFieldDelta"] for c in conditions) / len(conditions),
        "worstConditionDelta": worst_delta,
        "recommendation": "keep_baseline" if worst_delta <= 0 else "review_candidate_on_independent_tests",
        "deployment": "unchanged",
        "interpretation": "Descriptive simulator results; no automatic promotion or statistical confidence claim.",
        "limitations": [
            "This round trains throws/holds only. Shield and switch policies are fixed.",
            "Shield and switch simulator features still include privileged opponent information.",
            "Live tracking errors, action delays, and driver safeguards are not fully represented.",
            "Real recordings are captured separately; they are not yet converted into training labels.",
        ],
    }


def integers(text):
    try:
        values = [int(value) for value in text.split(",")]
    except ValueError as error:
        raise argparse.ArgumentTypeError("use comma-separated integers") from error
    if not values or len(set(values)) != len(values):
        raise argparse.ArgumentTypeError("values must be nonempty and distinct")
    return values


def mix_curriculum(dataset, curriculum_data):
    """Keep repairs in training and broad self-play as the majority and validation source."""
    import zlib
    rows = [json.loads(line) for line in curriculum_data.read_text().splitlines()]
    if any(zlib.crc32(row["g"].encode()) % 10 == 0 for row in rows):
        raise ValueError("curriculum groups must be training-only")
    broad_count = len(dataset.read_text().splitlines())
    if not rows or len(rows) > broad_count // 3:
        raise ValueError("increase broad training teams: curriculum must be nonempty and at most 25% of combined positions")
    with dataset.open("a") as stream:
        stream.write(curriculum_data.read_text())
    return {"broadPositions": broad_count, "repairPositions": len(rows),
            "validation": "fresh broad-play groups only"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-dir", required=True, type=Path, help="new directory for this experiment")
    parser.add_argument("--data-dir", type=Path, default=ROOT / "Core/bench/data")
    parser.add_argument("--generator", type=Path, default=ROOT / "rl/generate")
    parser.add_argument("--train-teams", type=int, default=60)
    parser.add_argument("--eval-teams", type=int, default=40)
    parser.add_argument("--pool-size", type=int, default=150)
    parser.add_argument("--train-seed", type=int, default=1001)
    parser.add_argument("--eval-seeds", type=integers, default=[9090, 9091])
    parser.add_argument("--biases", type=integers, default=[0, 10, 20])
    parser.add_argument("--sample", type=int, default=15)
    parser.add_argument("--margin", type=int, default=40)
    parser.add_argument("--teams", type=Path, help="optional training teams: JSON array of TeamMember arrays")
    parser.add_argument("--exclude-teams", type=Path,
                        help="additional rosters excluded from evaluation, such as earlier training rounds")
    parser.add_argument("--base-chain", type=Path, nargs="+", default=[
        ROOT / "PokeParty/Resources/throw_policy_r1.json",
        ROOT / "PokeParty/Resources/throw_policy_r2.json",
    ])
    parser.add_argument("--curriculum", type=Path,
                        help="completed label_battler directory; mix train-only repair labels with fresh self-play")
    parser.add_argument("--opponent-population", type=Path, help="frozen policy_population.json archive manifest")
    parser.add_argument("--team-context", action="store_true", help="experimental 54-feature own-bench throw learner")
    args = parser.parse_args()
    if min(args.train_teams, args.eval_teams) < 4 or args.pool_size < 4:
        parser.error("use at least four teams and a pool of at least four species")
    if args.train_seed < 0 or any(seed < 0 for seed in args.eval_seeds):
        parser.error("seeds must be nonnegative")
    if args.train_seed in args.eval_seeds:
        parser.error("training and evaluation seeds must differ")
    if not 1 <= args.sample <= 100 or args.margin < 0:
        parser.error("sample must be 1...100 and margin must be nonnegative")

    curriculum = None
    if args.curriculum:
        curriculum = json.loads((args.curriculum / "labels.json").read_text())
        if curriculum["status"] != "complete":
            parser.error("curriculum must be complete")
        for name, key in [("throw_dataset.jsonl", "datasetSHA256"),
                          ("throw_meta.json", "featureSchemaSHA256"),
                          ("exclude-teams.json", "exclusionsSHA256")]:
            if digest(args.curriculum / name) != curriculum[key]:
                parser.error("curriculum changed: " + name)

    population = None
    if args.opponent_population:
        from policy_population import load_population
        population = load_population(args.opponent_population)
        if population['margin'] != args.margin:
            parser.error("population and training margins must match")

    run_dir = args.run_dir.resolve()
    generator = args.generator.resolve()
    if not generator.is_file():
        parser.error("build the generator first: zsh rl/build.sh")
    # Each run snapshots its inputs; trainers and generators only write into this directory.
    input_paths = [args.data_dir / "gamemaster.json", args.data_dir / "rankings-1500.json",
                   ROOT / "Core/Sources/BattleCore/Resources/shield_policy.json",
                   ROOT / "Core/Sources/BattleCore/Resources/switch_policy.json", *args.base_chain]
    if args.teams:
        input_paths.append(args.teams)
    if args.exclude_teams:
        input_paths.append(args.exclude_teams)
    if any(not path.is_file() for path in input_paths):
        parser.error("missing input file: " + ", ".join(str(p) for p in input_paths if not p.is_file()))
    try:
        import numpy
    except ImportError:
        parser.error("NumPy is required; run with rl/venv/bin/python or install NumPy in your training environment")
    run_dir.mkdir(parents=True, exist_ok=False)
    inputs = run_dir / "inputs"
    inputs.mkdir()
    manifest = {"schemaVersion": 1, "started": datetime.now(timezone.utc).isoformat(),
                "status": "running", "configuration": vars(args).copy(), "inputs": {},
                "generatorSHA256": digest(generator)}
    manifest["pythonVersion"] = sys.version
    manifest["numpyVersion"] = numpy.__version__
    # Paths are strings in the machine-readable experiment manifest.
    manifest["configuration"] = {key: [str(x) if isinstance(x, Path) else x for x in value] if isinstance(value, list)
                                  else str(value) if isinstance(value, Path) else value
                                  for key, value in manifest["configuration"].items()}
    sources = [ROOT / "rl/main.swift", ROOT / "rl/train_throw.py", ROOT / "rl/throw_training_metrics.py",
               Path(__file__).resolve(), ROOT / "rl/policy_population.py"]
    for folder in ["Core/Sources/BattleCore", "PokeParty/Engine", "PokeParty/Models"]:
        sources.extend(sorted((ROOT / folder).rglob("*.swift")))
    manifest["sourceSHA256"] = {str(p.relative_to(ROOT)): digest(p) for p in sources}
    manifest_path = run_dir / "manifest.json"

    def save_manifest():
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n")

    def snapshot(source, name):
        target = inputs / name
        shutil.copyfile(source, target)
        manifest["inputs"][name] = {"source": str(source.resolve()), "sha256": digest(target)}
        return target

    def execute(command, log_name):
        command = [str(value) for value in command]
        if command[0] == str(generator) and digest(generator) != manifest["generatorSHA256"]:
            raise ValueError("generator changed during the experiment; rebuild and start a new run")
        print(f"Running {log_name}; log: {run_dir / log_name}", flush=True)
        with (run_dir / "commands.jsonl").open("a") as history:
            history.write(json.dumps({"argv": command, "cwd": str(ROOT), "log": log_name}) + "\n")
        with (run_dir / log_name).open("w") as log:
            subprocess.run(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)

    try:
        source_dir = run_dir / "source"
        for source in sources:
            target = source_dir / source.relative_to(ROOT)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, target)
        engine_dir = run_dir / "engine"
        engine_dir.mkdir()
        shutil.copyfile(generator, engine_dir / "generate")
        shutil.copymode(generator, engine_dir / "generate")
        bundle = generator.parent / "PokePartyCore_BattleCore.bundle"
        if bundle.is_dir():
            shutil.copytree(bundle, engine_dir / bundle.name)
        generator = engine_dir / "generate"
        snapshot(input_paths[0], "gamemaster.json")
        snapshot(input_paths[1], "rankings-1500.json")
        snapshot(input_paths[2], "shield_policy.json")
        snapshot(input_paths[3], "switch_policy.json")
        chain = [snapshot(path, f"throw_base_{index}.json") for index, path in enumerate(args.base_chain)]
        supplied = snapshot(args.teams, "supplied_teams.json") if args.teams else None
        prior_teams = snapshot(args.exclude_teams, "prior_training_teams.json") if args.exclude_teams else None
        curriculum_data = curriculum_teams = curriculum_meta = None
        if curriculum:
            snapshot(args.curriculum / "labels.json", "curriculum_manifest.json")
            curriculum_data = snapshot(args.curriculum / "throw_dataset.jsonl", "curriculum.jsonl")
            curriculum_meta = snapshot(args.curriculum / "throw_meta.json", "curriculum_meta.json")
            curriculum_teams = snapshot(args.curriculum / "exclude-teams.json", "curriculum_teams.json")
        opponent_chains = population_teams = None
        if population:
            snapshot(args.opponent_population, "opponent_population.json")
            for name, expected in population['contextSHA256'].items():
                if digest(inputs / name) != expected:
                    raise ValueError("population simulator context differs: " + name)
            population_root = args.opponent_population.resolve().parent
            captured_chains = []
            sampled_members = []
            base_signature = tuple(digest(path) for path in chain)
            for index, member in enumerate(population['members']):
                stages = []
                for stage, entry in enumerate(member['chain']):
                    captured = snapshot(population_root / entry['path'], f"opponent_{index}_{stage}.json")
                    if digest(captured) != entry['sha256']:
                        raise ValueError("opponent policy changed while capturing inputs")
                    stages.append(str(captured))
                if tuple(entry['sha256'] for entry in member['chain']) != base_signature:
                    captured_chains.append(stages)
                    sampled_members.append(member['name'])
            if not captured_chains:
                raise ValueError('population has no opponents distinct from the current base')
            opponent_chains = inputs / "opponent_chains.json"
            opponent_chains.write_text(json.dumps(captured_chains) + "\n")
            manifest['inputs'][opponent_chains.name] = {'source': 'generated from captured population', 'sha256': digest(opponent_chains)}
            population_teams = snapshot(population_root / population['exclusions']['path'], "population_teams.json")
            if digest(population_teams) != population['exclusions']['sha256']:
                raise ValueError("population exclusions changed while capturing inputs")
            manifest['opponentPopulation'] = {'members': sampled_members,
                                              'basePolicy': 'already included once among existing opponents',
                                              'sampling': 'round-robin alongside the five existing opponents'}
        save_manifest()
        base_chain = ",".join(map(str, chain))
        common = [generator, inputs, args.pool_size, inputs]
        dataset = run_dir / "throw_dataset.jsonl"
        train_teams = run_dir / "training_teams.json"
        generate = [*common, "--throw-gen", args.train_teams, "--seed", args.train_seed,
                    "--sample", args.sample, "--base-throw", base_chain, "--base-margin", args.margin,
                    "--bias-center", 10, "--offmeta", 0 if supplied else 30,
                    "--out", dataset, "--team-manifest", train_teams]
        if args.team_context:
            generate.append("--team-context")
        if supplied:
            generate.extend(["--teams", supplied])
        if curriculum_teams and not supplied:
            generate.extend(["--exclude-teams", curriculum_teams])
        if opponent_chains:
            generate.extend(["--opponent-chains", opponent_chains])
        execute(generate, "generate.log")
        # The generator writes the feature schema alongside the input policies.
        shutil.copyfile(inputs / "throw_meta.json", run_dir / "throw_meta.json")
        if curriculum_data:
            if json.loads(curriculum_meta.read_text()) != json.loads((run_dir / "throw_meta.json").read_text()):
                raise ValueError("curriculum feature schema differs from generator")
            manifest["curriculumMix"] = mix_curriculum(dataset, curriculum_data)
        groups = {json.loads(line)["g"] for line in dataset.read_text().splitlines()}
        import zlib
        if not any(zlib.crc32(g.encode()) % 10 == 0 for g in groups) or not any(
                zlib.crc32(g.encode()) % 10 != 0 for g in groups):
            raise ValueError("dataset needs both training and validation games; increase --train-teams")
        candidate = run_dir / "throw_candidate.json"
        execute([sys.executable, source_dir / "rl/train_throw.py", dataset, candidate,
                 "--selection-margin", args.margin], "train.log")
        excluded_teams = json.loads(train_teams.read_text())
        if prior_teams:
            excluded_teams.extend(json.loads(prior_teams.read_text()))
        if curriculum_teams:
            excluded_teams.extend(json.loads(curriculum_teams.read_text()))
        if population_teams:
            excluded_teams.extend(json.loads(population_teams.read_text()))
        exclusion_path = run_dir / "excluded_teams.json"
        exclusion_path.write_text(json.dumps(excluded_teams) + "\n")
        training_rosters = {roster_key(t) for t in excluded_teams}
        reports = []
        for seed in args.eval_seeds:
            for bias in args.biases:
                label = f"eval-{seed}-bias-{bias}"
                report_path = run_dir / f"{label}.json"
                execute([*common, "--blind-league", args.eval_teams, "--seed", seed, "--bias", bias,
                         "--offmeta", 30, "--exclude-teams", exclusion_path,
                         "--throw-chain", base_chain, "--throw-chain2", base_chain + "," + str(candidate),
                         "--margin", args.margin, "--players", "chain,chain2,rules-blind,engine-blind,nuke,spam",
                         "--league-report", report_path], f"{label}.log")
                report = json.loads(report_path.read_text())
                if training_rosters & {roster_key(t) for t in report["teams"]}:
                    raise ValueError("training/evaluation team overlap")
                reports.append(report)
        summary = summarize(reports)
        (run_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
        manifest.update(status="complete", candidateSHA256=digest(candidate), datasetSHA256=digest(dataset),
                        finished=datetime.now(timezone.utc).isoformat())
        save_manifest()
        print(f"Complete. Mean field change: {summary['meanFieldDelta']:+.2%}. Results: {run_dir / 'summary.json'}")
        print("Deployed weights unchanged. Review simulator results and live recordings before deployment.")
    except Exception as error:
        manifest.update(status="failed", error=str(error))
        save_manifest()
        raise


if __name__ == "__main__":
    main()
