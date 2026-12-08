#!/usr/bin/env python3
"""Download the exact public inputs for the project-local OCI cases."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import shutil
import tempfile
from urllib.error import URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


HERE = Path(__file__).resolve().parent
FILE_PATH = re.compile(r"(?:rpms/)?[A-Za-z0-9][A-Za-z0-9._+~-]*\Z")
KEY_PATH = re.compile(r"fixtures/[A-Za-z0-9][A-Za-z0-9._+-]*\.asc\Z")
CASE_NAME = re.compile(r"[a-z0-9][a-z0-9.-]*\Z")
SHA256 = re.compile(r"[0-9a-f]{64}\Z")


def https_only(url):
    parsed = urlsplit(url)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
        raise ValueError("fixture sources must be HTTPS without embedded credentials")


class HTTPSRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        https_only(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def plan_cases(lock, requested):
    if lock.get("schema") != 1 or not isinstance(lock.get("cases"), dict):
        raise ValueError("invalid fixture lock schema")
    cases = lock["cases"]
    selected = {}
    for case in dict.fromkeys(requested or cases):
        if not CASE_NAME.fullmatch(case) or case not in cases:
            raise ValueError(f"unknown fixture case: {case}")
        entries = cases[case]
        if not entries or not any(name.startswith("rpms/") for name in entries):
            raise ValueError(f"missing RPM closure for {case}")
        for name, entry in entries.items():
            if not FILE_PATH.fullmatch(name) or not SHA256.fullmatch(entry.get("sha256", "")):
                raise ValueError(f"invalid locked path or digest for {case}: {name}")
            if "url" in entry and "key" not in entry:
                https_only(entry["url"])
            elif "url" in entry or not KEY_PATH.fullmatch(entry.get("key", "")):
                raise ValueError(f"invalid source for {case}: {name}")
        selected[case] = entries
    return selected


def acquire(entry, output):
    digest = hashlib.sha256()
    if "key" in entry:
        stream = (HERE / entry["key"]).open("rb")
    else:
        stream = build_opener(HTTPSRedirect()).open(
            Request(entry["url"], headers={"User-Agent": "ISO-to-EC2-AMI fixture fetch"}), timeout=60)
    with stream, output.open("xb") as file:
        while block := stream.read(1024 * 1024):
            digest.update(block)
            file.write(block)
    if digest.hexdigest() != entry["sha256"]:
        raise ValueError(f"SHA-256 mismatch for {entry.get('url', entry.get('key'))}")


def fetch(out, requested):
    lock = json.loads((HERE / "oci-lock-fixtures.json").read_text(encoding="utf-8"))
    selected = plan_cases(lock, requested)
    out.mkdir(parents=True, exist_ok=True)
    for case in selected:
        target = out / case
        if target.exists() or target.is_symlink():
            raise ValueError(f"fixture already exists: {target}; use a new --out or select missing cases")
    with tempfile.TemporaryDirectory(prefix=".isoami-fixtures.", dir=out) as temporary:
        root = Path(temporary)
        cache = root / "downloads"
        cache.mkdir()
        entries_by_hash = {entry["sha256"]: entry for entries in selected.values() for entry in entries.values()}
        with ThreadPoolExecutor(max_workers=6) as executor:
            downloads = [executor.submit(acquire, entry, cache / digest) for digest, entry in entries_by_hash.items()]
            for download in downloads:
                download.result()
        for case, entries in selected.items():
            destination = root / case
            (destination / "rpms").mkdir(parents=True)
            sums = []
            for name, entry in sorted(entries.items()):
                digest = entry["sha256"]
                shutil.copyfile(cache / digest, destination / name)
                sums.append(f"{digest}  {name}\n")
            (destination / "SHA256SUMS").write_text("".join(sums), encoding="ascii")
        for case in selected:
            (root / case).rename(out / case)
            print(out / case)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--case", action="append")
    args = parser.parse_args()
    try:
        fetch(args.out, args.case)
    except (OSError, ValueError, URLError) as error:
        parser.exit(1, f"fetch_fixtures: {error}\n")
