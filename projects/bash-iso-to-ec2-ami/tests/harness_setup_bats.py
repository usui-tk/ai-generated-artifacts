#!/usr/bin/env python3
"""Provision the locked Bats-core runtime and print its verified bin path."""

import argparse
import errno
import hashlib
import io
import json
from pathlib import Path, PurePosixPath
import re
import stat
import tarfile
import tempfile
from urllib.error import URLError
from urllib.request import Request, urlopen


PROJECT = Path(__file__).resolve().parent.parent
LOCK = PROJECT / "tests" / "harness-lock-bats-core.json"
RUNTIME_DIRS = {"bin", "lib", "libexec"}


def load_lock():
    lock = json.loads(LOCK.read_text(encoding="utf-8"))
    if (lock["schema"] != 1 or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", lock["version"])
            or not re.fullmatch(r"[0-9a-f]{40}", lock["commit"])
            or not re.fullmatch(r"[0-9a-f]{64}", lock["archive_sha256"])
            or lock["archive_url"] != f"https://codeload.github.com/bats-core/bats-core/tar.gz/{lock['commit']}"):
        raise ValueError("invalid Bats-core lock")
    return lock


def checkout_root():
    for candidate in (PROJECT, *PROJECT.parents):
        marker = candidate / ".git"
        if marker.is_file() or (marker / "HEAD").is_file():
            return candidate
    return PROJECT


def runtime_files(archive, lock):
    if hashlib.sha256(archive).hexdigest() != lock["archive_sha256"]:
        raise ValueError("Bats-core archive SHA-256 mismatch")
    files = {}
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as source:
        if source.pax_headers.get("comment") != lock["commit"]:
            raise ValueError("Bats-core archive commit mismatch")
        for member in source:
            path = PurePosixPath(member.name)
            if (not path.parts or path.is_absolute() or ".." in path.parts
                    or path.parts[0] != f"bats-core-{lock['commit']}"):
                raise ValueError(f"unexpected archive path: {member.name}")
            if member.isdir() or len(path.parts) < 2:
                continue
            relative = PurePosixPath(*path.parts[1:])
            if relative.parts[0] not in RUNTIME_DIRS and relative != PurePosixPath("LICENSE.md"):
                continue
            if not member.isfile() or relative in files:
                raise ValueError(f"invalid runtime entry: {relative}")
            mode = 0o755 if member.mode & 0o111 else 0o644
            files[relative] = (source.extractfile(member).read(), mode)
    if not all(PurePosixPath(name) in files for name in ("bin/bats", "libexec/bats-core/bats", "LICENSE.md")):
        raise ValueError("incomplete Bats-core runtime")
    return files


def verify_cache(destination, lock):
    if destination.is_symlink() or not destination.is_dir():
        raise ValueError(f"invalid Bats-core cache: {destination}")
    entries = list(destination.rglob("*"))
    if any(path.is_symlink() or not (path.is_file() or path.is_dir()) for path in entries):
        raise ValueError(f"invalid entry in Bats-core cache: {destination}")
    archive = destination / "archive.tar.gz"
    files = runtime_files(archive.read_bytes(), lock)
    present = {path.relative_to(destination).as_posix() for path in entries if path.is_file()}
    if present != {str(path) for path in files} | {archive.name}:
        raise ValueError(f"Bats-core cache has missing or extra files: {destination}")
    for relative, (data, mode) in files.items():
        path = destination / relative
        if path.read_bytes() != data or stat.S_IMODE(path.stat().st_mode) != mode:
            raise ValueError(f"Bats-core cached file changed: {relative}")


def provision(output, local_archive):
    output = output.resolve()
    if output.is_relative_to(checkout_root()):
        raise ValueError("Bats-core cache must be outside the checkout")
    lock = load_lock()
    destination = output / f"bats-core-{lock['version']}"
    local_data = local_archive.read_bytes() if local_archive else None
    if destination.exists() or destination.is_symlink():
        if local_data is not None and hashlib.sha256(local_data).hexdigest() != lock["archive_sha256"]:
            raise ValueError("Bats-core archive SHA-256 mismatch")
    else:
        if local_data is None:
            request = Request(lock["archive_url"], headers={"User-Agent": "iso-to-ec2-ami-bats-provisioner"})
            try:
                with urlopen(request, timeout=60) as response:
                    local_data = response.read()
            except (URLError, TimeoutError) as error:
                raise ValueError(
                    f"Cannot download the pinned Bats-core archive ({error}). "
                    "Retry with --archive FILE using the archive identified by the lock."
                ) from error
        files = runtime_files(local_data, lock)
        output.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tempfile.TemporaryDirectory(prefix=".bats-stage-", dir=output) as temporary:
            stage = Path(temporary) / "runtime"
            stage.mkdir(mode=0o700)
            (stage / "archive.tar.gz").write_bytes(local_data)
            for relative, (data, mode) in files.items():
                path = stage / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                path.chmod(mode)
            try:
                stage.rename(destination)
            except OSError as error:
                if error.errno not in {errno.EEXIST, errno.ENOTEMPTY}:
                    raise
    verify_cache(destination, lock)
    print(destination / "bin")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path, help="cache directory outside the checkout")
    parser.add_argument("--archive", type=Path, help="use a locally staged archive instead of downloading")
    args = parser.parse_args()
    try:
        provision(args.out, args.archive)
    except (OSError, ValueError, KeyError, TypeError, tarfile.TarError) as error:
        parser.exit(1, f"harness_setup_bats: {error}\n")


if __name__ == "__main__":
    main()
