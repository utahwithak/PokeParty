#!/usr/bin/env python3
"""Inventory recordings, preserve replay logs, and prune only a verified plan."""
import argparse
import datetime
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile

SESSION = re.compile(r"\d{4}-\d{2}-\d{2}T\d{6}(?:-HUD)?\Z")
REPO = Path(__file__).resolve().parents[2]


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n")
    temporary.replace(path)


def inventory(folder):
    """Stat images, but hash every retained log. Refuse symlinks anywhere."""
    if folder.is_symlink():
        raise ValueError(f"Symlinked session: {folder}")
    files = []
    for base, directories, names in os.walk(folder, followlinks=False):
        for name in directories + names:
            if (Path(base) / name).is_symlink():
                raise ValueError(f"Symlink in session: {Path(base) / name}")
        files.extend(Path(base) / name for name in names)
    fingerprint = hashlib.sha256()
    metadata = {}
    size = allocated = frames = 0
    for path in sorted(files):
        relative = path.relative_to(folder).as_posix()
        info = path.stat()
        size += info.st_size
        allocated += info.st_blocks * 512
        fingerprint.update(json.dumps([relative, info.st_size, info.st_mtime_ns]).encode())
        if relative.startswith("frames/"):
            frames += 1
        else:
            metadata[relative] = {"bytes": info.st_size, "sha256": digest(path)}
    return {"bytes": size, "allocatedBytes": allocated, "files": len(files),
            "frames": frames, "fingerprint": fingerprint.hexdigest(), "metadata": metadata}


def references(root):
    paths = subprocess.check_output(["git", "ls-files"], cwd=REPO, text=True).splitlines()
    texts = {}
    for name in paths:
        path = REPO / name
        if path.suffix in {".swift", ".md", ".sh"} and path.is_file():
            texts[name] = path.read_text(errors="replace")
    result = {}
    for folder in root.iterdir():
        if SESSION.fullmatch(folder.name):
            stamp = re.compile(r"(?<!\d)" + folder.name[11:17] + r"(?!\d)")
            result[folder.name] = [name for name, text in texts.items()
                                   if folder.name in text or stamp.search(text)]
    return result


def make_plan(root, found_references):
    sessions = []
    for folder in sorted(root.iterdir()):
        if not SESSION.fullmatch(folder.name) or not folder.is_dir():
            continue
        state = inventory(folder)
        reasons = []
        refs = found_references.get(folder.name, [])
        if refs:
            reasons.append("Referenced by project source or documentation")
        if "readings.jsonl" not in state["metadata"]:
            reasons.append("No saved observations; pixels are still the primary evidence")
        else:
            try:
                lines = [json.loads(line) for line in (folder / "readings.jsonl").read_text().splitlines()]
                if not any(line.get("kind") == "snapshot" for line in lines):
                    reasons.append("No decoded battle snapshots")
            except (ValueError, UnicodeError):
                reasons.append("Observation log needs repair")
        try:
            summary = json.loads((folder / "session.json").read_text())
            if summary.get("ended") is None:
                reasons.append("Session has not been finalized")
        except (OSError, ValueError):
            reasons.append("Missing or invalid session summary")
        sessions.append({"name": folder.name, "action": "keep-raw" if reasons else "archive-observations",
                         "reasons": reasons or ["Processed session with preserved observation replay"],
                         "references": refs, "source": state,
                         "archive": f".curation/observations/{folder.name}.tar.gz"})
    return {"version": 1, "root": str(root.resolve()),
            "createdUTC": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            "sessions": sessions}


def load_plan(path):
    plan = json.loads(path.read_text())
    if plan["version"] != 1:
        raise ValueError("Unsupported plan version")
    root = Path(plan["root"])
    if root.is_symlink() or not root.is_dir():
        raise ValueError("Recording root moved or disappeared")
    names = [entry["name"] for entry in plan["sessions"]]
    if len(names) != len(set(names)):
        raise ValueError("Duplicate sessions in plan")
    for entry in plan["sessions"]:
        name = entry["name"]
        if not SESSION.fullmatch(name) or (root / name).parent.resolve() != root.resolve():
            raise ValueError(f"Unsafe session path: {name}")
        expected = f".curation/observations/{name}.tar.gz"
        if entry["archive"] != expected:
            raise ValueError(f"Unexpected archive path: {entry['archive']}")
        if entry["action"] not in {"keep-raw", "archive-observations"}:
            raise ValueError("Unknown action")
    return plan, root


def verify_archive(path, metadata):
    """Compare the complete member list and uncompressed bytes with the source manifest."""
    with tarfile.open(path, "r:gz") as archive:
        members = archive.getmembers()
        if len(members) != len(metadata) or {m.name for m in members} != set(metadata):
            raise ValueError(f"Archive member mismatch: {path}")
        for member in members:
            if not member.isfile():
                raise ValueError(f"Unsafe archive member: {member.name}")
            stream = archive.extractfile(member)
            actual = hashlib.sha256(stream.read()).hexdigest()
            expected = metadata[member.name]
            if member.size != expected["bytes"] or actual != expected["sha256"]:
                raise ValueError(f"Archive content mismatch: {member.name}")


def archive_sessions(plan_path):
    plan, root = load_plan(plan_path)
    for entry in plan["sessions"]:
        if entry["action"] != "archive-observations" or entry.get("prunedUTC"):
            continue
        folder = root / entry["name"]
        if inventory(folder) != entry["source"]:
            raise ValueError(f"Session changed since planning: {folder.name}; generate a new plan")
        path = root / entry["archive"]
        if path.parent.is_symlink() or (root / ".curation").is_symlink() or path.is_symlink():
            raise ValueError("Archive path must not be a symlink")
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".tmp")
        with tarfile.open(temporary, "w:gz") as archive:
            for relative in entry["source"]["metadata"]:
                archive.add(folder / relative, arcname=relative, recursive=False)
        verify_archive(temporary, entry["source"]["metadata"])
        temporary.replace(path)
        entry["archiveSHA256"] = digest(path)
        entry["archiveBytes"] = path.stat().st_size
        write_json(plan_path, plan)
    return plan


def prune_sessions(plan_path):
    plan, root = load_plan(plan_path)
    candidates = [e for e in plan["sessions"] if e["action"] == "archive-observations" and not e.get("prunedUTC")]
    # Validate the whole batch before deleting anything, including all source files' sizes and timestamps.
    for entry in candidates:
        folder, archive = root / entry["name"], root / entry["archive"]
        if inventory(folder) != entry["source"]:
            raise ValueError(f"Session changed since planning: {folder.name}")
        if archive.is_symlink() or archive.parent.is_symlink() or (root / ".curation").is_symlink():
            raise ValueError("Archive path must not be a symlink")
        if not entry.get("archiveSHA256") or digest(archive) != entry["archiveSHA256"]:
            raise ValueError(f"Missing or changed archive: {entry['name']}")
        verify_archive(archive, entry["source"]["metadata"])
    free_before = shutil.disk_usage(root).free
    for entry in candidates:
        folder = root / entry["name"]
        if inventory(folder) != entry["source"]:
            raise ValueError(f"Session changed during pruning: {folder.name}")
        shutil.rmtree(folder)
        entry["prunedUTC"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        write_json(plan_path, plan)
    return {"removedSessions": len(candidates), "freeSpaceChangeBytes": shutil.disk_usage(root).free - free_before}


def distill_fixtures(root, spec_path, output):
    specs = json.loads(spec_path.read_text())
    output.mkdir(parents=True, exist_ok=True)
    for spec in specs:
        source = root / spec["session"] / "readings.jsonl"
        events = []
        for raw in source.read_text().splitlines():
            event = json.loads(raw)
            if event.get("kind") != "snapshot" or not spec["range"][0] <= event["t"] <= spec["range"][1]:
                continue
            snapshot = event["snapshot"]
            if not any(field in snapshot for field in spec["fields"]):
                continue
            projected = {key: value for key, value in snapshot.items()
                         if key in spec["fields"] or key in {"myIcons", "fainted"}}
            item = {"i": event["i"], "t": event["t"], "snapshot": projected}
            for rule in spec.get("throwBanners", []):
                if any(line["text"] == rule["evidence"] for line in snapshot.get("screenText", [])):
                    item["ownThrow"] = rule["move"]
                    item["evidence"] = rule["evidence"]
            events.append(item)
        if not events:
            raise ValueError(f"No events for fixture: {spec['id']}")
        fixture = {"id": spec["id"], "purpose": spec["purpose"], "sourceSession": spec["session"],
                   "sourceReadingsSHA256": digest(source), "range": spec["range"],
                   "projection": spec["fields"], "costs": spec.get("costs", {}), "events": events}
        write_json(output / (spec["id"] + ".json"), fixture)


def summarize(plan):
    keep = [e for e in plan["sessions"] if e["action"] == "keep-raw"]
    archived = [e for e in plan["sessions"] if e["action"] == "archive-observations"]
    return {"sessions": len(plan["sessions"]), "keepRaw": len(keep), "archiveObservations": len(archived),
            "retainedRawGB": round(sum(e["source"]["bytes"] for e in keep) / 1e9, 3),
            "candidateGB": round(sum(e["source"]["bytes"] for e in archived) / 1e9, 3),
            "archiveMB": round(sum(e.get("archiveBytes", 0) for e in archived) / 1e6, 3)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["plan", "archive", "prune", "fixtures"])
    parser.add_argument("--root", type=Path, default=REPO / "recordings")
    parser.add_argument("--plan", type=Path, default=REPO / "recordings/.curation/plan.json")
    parser.add_argument("--spec", type=Path, default=Path(__file__).with_name("fixture-cases.json"))
    parser.add_argument("--output", type=Path, default=REPO / "Core/Tests/BattleTrackingTests/Fixtures")
    args = parser.parse_args()
    if args.command == "plan":
        plan = make_plan(args.root.resolve(), references(args.root))
        write_json(args.plan, plan)
        print(json.dumps(summarize(plan), indent=2))
    elif args.command == "archive":
        print(json.dumps(summarize(archive_sessions(args.plan)), indent=2))
    elif args.command == "prune":
        print(json.dumps(prune_sessions(args.plan), indent=2))
    else:
        distill_fixtures(args.root, args.spec, args.output)
        print(f"Wrote fixtures to {args.output}")


if __name__ == "__main__":
    main()
