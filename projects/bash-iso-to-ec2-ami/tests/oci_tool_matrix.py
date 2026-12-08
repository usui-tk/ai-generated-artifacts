#!/usr/bin/env python3
"""Check the OCI test inventory and maintain its evidence ledger without AWS or Podman."""

import argparse
from contextlib import contextmanager
from datetime import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
from urllib.parse import urlsplit


HERE = Path(__file__).resolve().parent
PROJECT = HERE.parent
CASE_ID = re.compile(r"[a-z][a-z0-9.-]{2,63}\Z")
PROFILE = re.compile(r"[a-z0-9-]+/[0-9]+(?:\.[0-9]+)?\Z")
HEX = re.compile(r"[0-9a-f]{64}\Z")
IMAGE = re.compile(r"[a-z0-9./_-]+@sha256:[0-9a-f]{64}\Z")
VERSION = re.compile(r"[0-9]+(?:\.[0-9]+){2,3}\Z")
REPO = re.compile(r"[a-z0-9./_-]+\Z")
RECORD_STATUS = {"pass", "fail", "blocked", "reused"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def plain_file(path):
    return path.is_file() and not path.is_symlink()


def load(path):
    require(plain_file(path), f"not a regular file: {path}")
    return json.loads(path.read_text(encoding="utf-8"))


def print_json(value):
    print(json.dumps(value, indent=2, ensure_ascii=False, sort_keys=True))


def file_digest(path):
    require(plain_file(path), f"not a regular file: {path}")
    digest = hashlib.sha256()
    with path.open("rb") as file:
        while block := file.read(1024 * 1024):
            digest.update(block)
    return digest.hexdigest()


def identity(value):
    data = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(data.encode("utf-8")).hexdigest()


def safe_path(value):
    return (isinstance(value, str) and bool(re.fullmatch(r"[A-Za-z0-9_./+~-]+", value))
            and all(part not in ("", ".", "..") for part in value.split("/")))


def atomic_json(path, value):
    require(not path.is_symlink(), f"refusing to replace symlink: {path}")
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as file:
            json.dump(value, file, ensure_ascii=False, indent=2, sort_keys=True)
            file.write("\n")
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, path)
        directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def locked_fixture(entries):
    lines = []
    for name, entry in sorted(entries.items()):
        require(safe_path(name) and HEX.fullmatch(entry.get("sha256", "")), f"invalid fixture entry: {name}")
        lines.append(f"{entry['sha256']}  {name}\n")
    require("vendor-rpm-key.asc" in entries and any(name.startswith("rpms/") for name in entries),
            "fixture must include a vendor key and package closure")
    return hashlib.sha256("".join(lines).encode("ascii")).hexdigest()


def validate_case(row, project, fixtures):
    name = row["id"]
    require(CASE_ID.fullmatch(name) and PROFILE.fullmatch(row["profile"]), f"invalid case/profile: {name}")
    require((row["role"], row["component"]) in {("host", "awscli"), ("guest", "ssm"), ("guest", "ena")},
            f"invalid component/role: {name}")
    require(row["architecture"] == "linux/amd64", f"unsupported architecture: {name}")
    profile_dir = project / "profiles" / row["profile"].replace("/", "-", 1)
    profile = load(profile_dir / f"{row['role']}.json")
    require(profile.get("id") == row["profile"], f"profile ID mismatch: {name}")
    if row["state"] == "candidate":
        require(row.get("version") is None and REPO.fullmatch(row["repository"]) and row["block_reason"],
                f"candidate requires repository and a reason: {name}")
        require(name not in fixtures and not row.get("base_image") and not row.get("containerfile"),
                f"candidate is not admitted to execution: {name}")
        return row | {"fixture_manifest_sha256": None}
    require(row["state"] == "active" and name in fixtures and VERSION.fullmatch(row["version"]),
            f"active case requires version and locked fixtures: {name}")
    containerfile = row["containerfile"]
    require(re.fullmatch(r"oci-image-[a-z0-9-]+\.containerfile", containerfile) and IMAGE.fullmatch(row["base_image"]),
            f"active case requires an architecture-specific digest: {name}")
    content = (project / "tests" / containerfile).read_text()
    require(re.findall(r"^FROM\s+(\S+)\s*$", content, re.M) == [row["base_image"]],
            f"Containerfile base mismatch: {name}")
    require(re.fullmatch(r"[0-9A-F]{40}", row["vendor_fingerprint"]), f"invalid vendor signing fingerprint: {name}")
    expected = {"awscli": "awscli-native.json", "ssm": "ssm-offline.json", "ena": "ena.json"}
    require(row["evidence"] == expected[row["component"]], f"wrong result contract: {name}")
    component_pins = {}
    if row["component"] == "awscli":
        package = profile["aws_cli"]["package"]
        prefix = f"rpms/{package}-{row['version']}-"
        require(sum(item.startswith(prefix) for item in fixtures[name]) == 1, f"AWS CLI version mismatch: {name}")
        component_pins["package"] = package
    elif row["component"] == "ssm":
        pin = profile["guest"]["ssm_agent"]
        require(pin["version"] == row["version"] and
                fixtures[name]["amazon-ssm-agent.rpm"]["sha256"] == pin["rpm_sha256"] and
                fixtures[name]["amazon-ssm-agent.rpm.sig"]["sha256"] == pin["signature_sha256"],
                f"SSM profile pin mismatch: {name}")
    else:
        pin = profile["guest"]["source_archive"]
        require(pin["version"] == row["version"] and fixtures[name][pin["filename"]]["sha256"] == pin["sha256"],
                f"ENA profile source pin mismatch: {name}")
        for package in ("kernel-devel", "kernel-modules-core"):
            require(f"rpms/{package}-{row['kernel']}.rpm" in fixtures[name], f"target kernel package missing: {name}")
        component_pins["ena_source_sha256"] = pin["sha256"]
    return row | {"fixture_manifest_sha256": locked_fixture(fixtures[name]), "component_pins": component_pins}


def catalog(project=PROJECT):
    source = project / "tests"
    data = load(source / "oci-catalog-matrix.json")
    lock = load(source / "oci-lock-fixtures.json")
    require(data["schema"] == lock["schema"] == 1, "unknown case or fixture schema")
    files = data["source_files"]
    require(len(set(files)) == len(files) and all(safe_path(file) and plain_file(project / file) for file in files),
            "source_files must be unique project files")
    rows = [validate_case(row, project, lock["cases"]) for row in data["cases"]]
    ids = [row["id"] for row in rows]
    require(len(ids) == len(set(ids)), "duplicate case ID")
    require(set(lock["cases"]) == {row["id"] for row in rows if row["state"] == "active"},
            "a locked fixture lacks an active case")
    return {"source_files": files, "cases": rows}


def case_identity(row, sources):
    fields = ("id", "role", "profile", "component", "version", "architecture", "kernel", "base_image",
              "fixture_manifest_sha256", "component_pins")
    return identity({"case": {field: row.get(field) for field in fields}, "source_sha256": sources})


def prepare(args):
    inventory = catalog()
    staged = args.staged_project or PROJECT
    sources = file_digest(args.run / "source.sha256")
    for name in inventory["source_files"]:
        require(file_digest(staged / name) == file_digest(PROJECT / name), f"source changed during staging: {name}")
    rows = {row["id"]: row | {"identity": case_identity(row, sources)} for row in inventory["cases"]}
    atomic_json(args.run / "matrix.snapshot.json", {"schema": 1, "source_sha256": sources, "cases": rows})


def runtime_ok(host):
    return (host.get("architecture") == "x86_64" and host.get("uid") == 0 and host.get("selinux") == "Enforcing"
            and host.get("podman_selinux_enabled") is True and bool(host.get("podman")))


def validate_component_result(row, evidence):
    tool = row["component"]
    require(isinstance(evidence, dict), f"invalid evidence type: {row['id']}")
    if tool == "awscli":
        good = (evidence.get("ready") is True and evidence.get("v2") is True
                and evidence.get("package_version") == row["version"]
                and evidence.get("package") == row["component_pins"]["package"]
                and evidence.get("terminal_owner") == evidence.get("package"))
    elif tool == "ssm":
        good = (evidence.get("version") == row["version"] and evidence.get("binary_ran") is True
                and evidence.get("unit_enablement") == "enabled" and evidence.get("service_started") is False
                and evidence.get("managed_node_checked") is False)
    else:
        good = (evidence.get("ena_version") == row["version"] and evidence.get("kernel_release") == row["kernel"]
                and evidence.get("source_sha256") == row["component_pins"]["ena_source_sha256"]
                and bool(HEX.fullmatch(evidence.get("module_sha256", "")))
                and type(evidence.get("matched_symbol_crcs")) is int and evidence["matched_symbol_crcs"] > 0)
    require(good, f"evidence violates the case contract: {row['id']}")


def run_files(run):
    files = {}
    for file in sorted(run.rglob("*")):
        name = file.relative_to(run).as_posix()
        require(not file.is_symlink(), f"symlink in run evidence: {name}")
        if file.is_dir() or name == "integrity.json":
            continue
        require(safe_path(name), f"invalid evidence path: {name}")
        files[name] = file_digest(file)
    return files


def seal(args):
    files = run_files(args.run)
    require({"result.json", "host.json", "source.sha256", "matrix.snapshot.json"} <= set(files),
            "run is missing required evidence files")
    manifest = {"schema": 1, "files": files}
    verified_observations(args.run, manifest)
    atomic_json(args.run / "integrity.json", manifest)


def verified_observations(run, manifest=None):
    integrity = manifest if manifest is not None else load(run / "integrity.json")
    files = integrity["files"]
    require(integrity["schema"] == 1 and files == run_files(run), f"run integrity mismatch: {run}")
    run_result = load(run / "result.json")
    host = load(run / "host.json")
    snapshot = load(run / "matrix.snapshot.json")
    require(snapshot["schema"] == 1 and run_result["schema"] == 2 and run_result["stage"] == "oci",
            "unsupported run schema")
    require(host == run_result["host"] and type(host["qualified"]) is bool, "inconsistent host evidence")
    require(host["qualified"] is False or runtime_ok(host), "invalid qualification claims")
    require(snapshot["source_sha256"] == files["source.sha256"], "run source manifest does not match snapshot")
    run_id = identity(integrity)
    host_id = identity(host)
    completed_at = run_result["completed_at"]
    require(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{9}Z", completed_at),
            "invalid UTC completion time")
    # Python 3.9 accepts six fractional digits. Retain the original nanosecond
    # value for stable chronological ordering and evidence identity.
    datetime.fromisoformat(completed_at[:26] + "+00:00")
    observed, seen = [], set()
    for result in run_result["cases"]:
        name = result["case"]
        require(CASE_ID.fullmatch(name) and name not in seen and result["status"] in RECORD_STATUS,
                f"invalid or duplicate case result: {name}")
        seen.add(name)
        row = snapshot["cases"][name]
        require(load(run / name / "result.json") == result and result["log"] == f"{name}/case.log"
                and result["log"] in files,
                f"case result or log path mismatch: {name}")
        require(result["identity"] == row["identity"] == case_identity(row, snapshot["source_sha256"]),
                f"case identity differs from snapshot: {name}")
        require(result["base_image"] == row.get("base_image"), f"base provenance differs from snapshot: {name}")
        require(row["state"] == "active" or result["status"] == "blocked", f"candidate executed without admission: {name}")
        if result["status"] == "pass":
            manifest_digest = files[f"{name}/SHA256SUMS"]
            require(manifest_digest == row["fixture_manifest_sha256"] == result["fixture_lock_sha256"],
                    f"passing result must use the fixed fixture: {name}")
            require(re.fullmatch(r"(?:sha256:)?[0-9a-f]{64}", result["test_image_id"] or ""),
                    f"missing image ID: {name}")
            validate_component_result(row, load(run / name / row["evidence"]))
            if row["component"] == "awscli":
                models = load(run / name / "aws-cli-model.json")
                require(models.get("ready") is True and models.get("requests_sent") is False
                        and type(models.get("checked")) is int and models["checked"] > 0,
                        f"local AWS CLI model proof missing or invalid: {name}")
        if result["status"] == "reused":
            require(host["qualified"] and HEX.fullmatch(result.get("reused_from", ""))
                    and result["fixture_lock_sha256"] == row["fixture_manifest_sha256"],
                    f"reuse requires a prior ID, qualified host, and admitted fixture: {name}")
        observed.append({"observation_id": identity([run_id, name]), "run_id": run_id,
                         "case_id": name, "input_identity": row["identity"], "component": row["component"],
                         "role": row["role"], "profile": row["profile"], "architecture": row["architecture"],
                         "version": row["version"], "kernel": row["kernel"], "base_image": result["base_image"],
                         "fixture_lock_sha256": result["fixture_lock_sha256"], "test_image_id": result["test_image_id"],
                         "source_sha256": snapshot["source_sha256"], "host_identity": host_id,
                         "completed_at": completed_at, "status": result["status"], "reason": result["reason"],
                         "qualified": host["qualified"] and result["status"] == "pass",
                         "reused_from": result.get("reused_from"),
                         "evidence_sha256": {p: h for p, h in files.items() if p.startswith(name + "/")}})
    require(bool(observed), "empty run is not eligible for the evidence ledger")
    counts = {status: sum(row["status"] == status for row in observed) for status in RECORD_STATUS}
    require(run_result["summary"] == {"selected": len(observed)} | counts, "run counts disagree with case outcomes")
    return observed


def read_ledger(path):
    if not path.exists() and not path.is_symlink():
        return {"schema": 1, "observations": {}}
    value = load(path)
    require(value["schema"] == 1 and isinstance(value["observations"], dict), "unsupported ledger format")
    for key, row in value["observations"].items():
        require(row["observation_id"] == key == identity([row["run_id"], row["case_id"]])
                and row["status"] in RECORD_STATUS and type(row["qualified"]) is bool
                and (not row["qualified"] or row["status"] == "pass"), "invalid ledger observation")
    return value


@contextmanager
def ledger_lock(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(path) + ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), "ledger lock must be a regular file")
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def qualifying(rows):
    # A newer actual failure disqualifies reuse of an earlier pass on the same inputs and host.
    latest = {}
    for row in sorted(rows, key=lambda value: (value["completed_at"], value["observation_id"])):
        if row["status"] != "reused":
            latest[(row["input_identity"], row["host_identity"])] = row
    return {key: row for key, row in latest.items() if row["qualified"]}


def merge(args):
    incoming = [row for path in args.runs for row in verified_observations(path)]
    with ledger_lock(args.ledger):
        ledger = read_ledger(args.ledger)
        old = ledger["observations"]
        combined = old.copy()
        for row in incoming:
            key = row["observation_id"]
            require(key not in combined or combined[key] == row, f"conflicting observation: {key}")
            combined[key] = row
        for row in incoming:
            if row["status"] == "reused":
                measured = qualifying(item for item in combined.values() if item["completed_at"] <= row["completed_at"])
                prior = measured.get((row["input_identity"], row["host_identity"]), {})
                require(prior.get("observation_id") == row["reused_from"],
                        "reuse does not point to latest prior qualified evidence for the same inputs and host")
        atomic_json(args.ledger, {"schema": 1, "observations": combined})
    print_json({"observations": len(combined), "added": len(combined) - len(old)})


def reuse(args):
    snapshot = load(args.run / "matrix.snapshot.json")
    host = load(args.run / "host.json")
    if not host["qualified"] or not runtime_ok(host):
        return
    row = snapshot["cases"][args.case]
    old = qualifying(read_ledger(args.ledger)["observations"].values())
    match = old.get((row["identity"], identity(host)))
    if match:
        print(match["observation_id"])


def report(args):
    records = list(read_ledger(args.ledger)["observations"].values())
    records.sort(key=lambda row: (row["completed_at"], row["observation_id"]))
    if args.format == "json":
        print_json({"schema": 1, "observations": records})
        return
    print("# OCI test history\n\n| Time UTC | Case | Tool version | Kernel | Status | Qualified | Observation ID |\n"
          "| --- | --- | --- | --- | --- | --- | --- |")
    for row in records:
        columns = [row["completed_at"], row["case_id"], row["version"] or "", row["kernel"] or "",
                   row["status"], "yes" if row["qualified"] else "no", row["observation_id"]]
        print("| " + " | ".join(value.replace("|", "\\|").replace("\n", " ") for value in columns) + " |")


def discover(args):
    rows = catalog()["cases"]
    known = {(row["component"], row["profile"], row["version"]) for row in rows if row["state"] == "active"}
    candidates = load(args.feed)
    require(candidates["schema"] == 1 and isinstance(candidates["releases"], list), "invalid version-candidate feed")
    result, seen = [], set()
    for row in candidates["releases"]:
        key = (row["component"], row["profile"], row["version"])
        require(any(key[:2] == (case["component"], case["profile"]) for case in rows)
                and VERSION.fullmatch(row["version"]) and key not in seen, f"invalid or duplicate version candidate: {key}")
        source = urlsplit(row["source_url"])
        require(source.scheme == "https" and source.hostname and not (source.username or source.password),
                "release metadata requires a public HTTPS source")
        seen.add(key)
        if key not in known:
            result.append({"component": key[0], "profile": key[1], "version": key[2], "source_url": row["source_url"],
                           "status": "candidate", "eligible_for_execution": False})
    print_json({"schema": 1, "candidates": result})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("check")
    fields = commands.add_parser("list")
    fields.add_argument("--active", action="store_true")
    fields.add_argument("--ids", action="store_true")
    fields = commands.add_parser("prepare")
    fields.add_argument("run", type=Path)
    fields.add_argument("--staged-project", type=Path)
    fields.set_defaults(action=prepare)
    fields = commands.add_parser("seal")
    fields.add_argument("run", type=Path)
    fields.set_defaults(action=seal)
    fields = commands.add_parser("merge")
    fields.add_argument("--ledger", required=True, type=Path)
    fields.add_argument("runs", nargs="+", type=Path)
    fields.set_defaults(action=merge)
    fields = commands.add_parser("reuse")
    fields.add_argument("--ledger", required=True, type=Path)
    fields.add_argument("run", type=Path)
    fields.add_argument("case")
    fields.set_defaults(action=reuse)
    fields = commands.add_parser("report")
    fields.add_argument("--ledger", required=True, type=Path)
    fields.add_argument("--format", choices=["markdown", "json"], default="markdown")
    fields.set_defaults(action=report)
    fields = commands.add_parser("discover")
    fields.add_argument("--feed", required=True, type=Path)
    fields.set_defaults(action=discover)
    args = parser.parse_args()
    try:
        if hasattr(args, "action"):
            args.action(args)
        else:
            data = catalog()
            rows = [row for row in data["cases"] if args.command == "check" or not args.active or row["state"] == "active"]
            if args.command == "check":
                print_json({"valid": True, "active": sum(row["state"] == "active" for row in rows), "cases": len(rows)})
            elif args.ids:
                print("\n".join(row["id"] for row in rows))
            else:
                print_json(data | {"cases": rows})
    except (OSError, KeyError, ValueError, TypeError, AttributeError) as error:
        parser.exit(1, f"matrix: {error}\n")


if __name__ == "__main__":
    main()
