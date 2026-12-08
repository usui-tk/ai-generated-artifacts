"""Check script interpreter declarations against working-tree and Git index modes."""

import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys


SHEBANGS = {
    ".sh": b"#!/usr/bin/env bash",
    ".bats": b"#!/usr/bin/env bats",
    ".py": b"#!/usr/bin/env python3",
}
PROJECT = Path(__file__).resolve().parents[1]


def index_modes(project):
    if shutil.which("git") is None:
        return {}
    git = ["git", "-C", str(project)]
    probe = subprocess.run(
        [*git, "rev-parse", "--is-inside-work-tree"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False,
    )
    if probe.stdout != b"true\n":
        return {}
    records = subprocess.check_output([*git, "ls-files", "--stage", "-z", "--", "."])
    modes = {}
    for record in records.rstrip(b"\0").split(b"\0"):
        if not record:
            continue
        entry, path = record.split(b"\t", 1)
        mode, _, stage = entry.split()
        modes[os.fsdecode(path)] = mode if stage == b"0" else b"unmerged"
    return modes


def check_sources(project):
    modes = index_modes(project)
    issues = []
    for path in sorted(project.rglob("*")):
        if path.suffix not in SHEBANGS or not path.is_file():
            continue
        name = path.relative_to(project).as_posix()
        if path.is_symlink():
            issues.append(f"{name}: source must be a regular file")
            continue
        with path.open("rb") as source:
            header = source.readline().rstrip(b"\n")
        executable = path.suffix != ".py" or header.startswith(b"#!")
        if executable and header != SHEBANGS[path.suffix]:
            issues.append(f"{name}: expected {SHEBANGS[path.suffix].decode()}")
        if bool(path.stat().st_mode & stat.S_IXUSR) != executable:
            issues.append(f"{name}: working-tree executable bit disagrees with its interpreter declaration")
        expected_mode = b"100755" if executable else b"100644"
        if name in modes and modes[name] != expected_mode:
            issues.append(f"{name}: Git index mode must be {expected_mode.decode()}")
    return issues


if __name__ == "__main__":
    results = check_sources(PROJECT)
    if results:
        print("\n".join(results), file=sys.stderr)
        sys.exit(1)
