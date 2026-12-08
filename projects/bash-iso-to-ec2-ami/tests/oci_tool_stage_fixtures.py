"""Stage only the inputs recorded in one case's SHA256SUMS."""

import hashlib
import json
import re
import shutil
import sys
from pathlib import Path


COMMON_FILES = {"vendor-rpm-key.asc"}
CASE_FILES = {
    "al2023-awscli": set(),
    "azure4-ssm": {
        "amazon-ssm-agent.rpm",
        "amazon-ssm-agent.rpm.sig",
        "amazon-ssm-agent.asc",
    },
    "azure4-ena-6.18.62": set(),
    "azure4-ena-6.18.64": set(),
}
RPM_PATH = re.compile(r"rpms/[A-Za-z0-9][A-Za-z0-9._+~-]*\.rpm\Z")
SUM_LINE = re.compile(r"([0-9a-f]{64}) [ *]([^\s]+)\Z")


def stage(case, source, dest):
    allowed = COMMON_FILES | CASE_FILES[case]
    if case.startswith("azure4-ena-"):
        profile = Path(__file__).resolve().parents[1] / "profiles/azure-linux-4.0/guest.json"
        with profile.open(encoding="utf-8") as stream:
            archive = json.load(stream)["guest"]["source_archive"]["filename"]
        if not re.fullmatch(r"[A-Za-z0-9._-]+\.tar\.gz", archive):
            raise ValueError("invalid ENA source archive name in the guest profile")
        allowed.add(archive)
    manifest = source / "SHA256SUMS"
    if source.is_symlink() or not source.is_dir():
        raise ValueError(f"missing real case directory: {source}")
    if manifest.is_symlink() or not manifest.is_file():
        raise ValueError("missing regular SHA256SUMS")
    entries = {}
    for line in manifest.read_text(encoding="ascii").splitlines():
        match = SUM_LINE.fullmatch(line)
        if not match:
            raise ValueError(f"invalid SHA256SUMS line: {line[:180]}")
        checksum, name = match.groups()
        if name in entries or (name not in allowed and not RPM_PATH.fullmatch(name)):
            raise ValueError(f"unexpected or duplicate fixture path: {name}")
        entries[name] = checksum
    missing = allowed.difference(entries)
    if missing:
        raise ValueError(f"required files absent from SHA256SUMS: {', '.join(sorted(missing))}")
    rpm_dir = source / "rpms"
    if rpm_dir.is_symlink() or not rpm_dir.is_dir():
        raise ValueError("missing real rpms/ directory")
    rpms = {name.removeprefix("rpms/"): checksum for name, checksum in entries.items()
            if RPM_PATH.fullmatch(name)}
    if not rpms or {path.name for path in rpm_dir.glob("*.rpm")} != set(rpms):
        raise ValueError("rpms/ must contain exactly the RPMs listed in SHA256SUMS")

    dest.mkdir()
    (dest / "rpms").mkdir()
    for name, checksum in sorted(entries.items()):
        original = source / name
        if original.is_symlink() or not original.is_file():
            raise ValueError(f"missing regular fixture: {name}")
        copied = dest / name
        shutil.copyfile(original, copied)
        digest = hashlib.sha256()
        with copied.open("rb") as contents:
            for block in iter(lambda: contents.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != checksum:
            raise ValueError(f"SHA-256 mismatch: {name}")
    (dest / "SHA256SUMS").write_text(
        "".join(f"{checksum}  {name}\n" for name, checksum in sorted(entries.items())),
        encoding="ascii",
    )
    (dest / "rpms" / "manifest.sha256").write_text(
        "".join(f"{checksum}  {name}\n" for name, checksum in sorted(rpms.items())),
        encoding="ascii",
    )


if __name__ == "__main__":
    try:
        stage(sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]))
    except (KeyError, OSError, ValueError) as error:
        sys.exit(str(error))
