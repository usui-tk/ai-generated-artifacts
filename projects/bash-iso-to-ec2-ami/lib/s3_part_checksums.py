#!/usr/bin/env python3
"""Plan a deterministic S3 SHA-256 multipart upload from a sealed disk."""

import argparse
import base64
import hashlib
import json
import os
import stat


MIB = 1024 * 1024
MAX_PARTS = 10_000
MIN_PART_BYTES = 64 * MIB
MAX_DISK_BYTES = 2 * 1024 ** 4


def base64_digest(digest):
    return base64.b64encode(digest).decode("ascii")


def planned_part_bytes(disk_bytes):
    if not 0 < disk_bytes <= MAX_DISK_BYTES:
        raise ValueError("VMDK size is outside the supported transfer range")
    alignment = MAX_PARTS * MIB
    return max(MIN_PART_BYTES, (disk_bytes + alignment - 1) // alignment * MIB)


def plan(path, expected_sha256, expected_size):
    part_bytes = planned_part_bytes(expected_size)
    artifact_sha = hashlib.sha256()
    composite_sha = hashlib.sha256()
    parts = []
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as disk:
        original = os.fstat(disk.fileno())
        if not stat.S_ISREG(original.st_mode) or original.st_size != expected_size:
            raise ValueError("VMDK size or type differs from the artifact manifest")
        offset = 0
        while offset < expected_size:
            size = min(part_bytes, expected_size - offset)
            unread = size
            part_sha = hashlib.sha256()
            while unread:
                block = disk.read(min(unread, MIB))
                if not block:
                    raise ValueError("VMDK ended while computing multipart checksums")
                part_sha.update(block)
                artifact_sha.update(block)
                unread -= len(block)
            digest = part_sha.digest()
            composite_sha.update(digest)
            parts.append({"number": len(parts) + 1, "offset": offset, "size": size,
                          "checksum_sha256": base64_digest(digest)})
            offset += size
        final = os.fstat(disk.fileno())
        if (disk.read(1) or (original.st_mtime_ns, original.st_ctime_ns, original.st_size) !=
                (final.st_mtime_ns, final.st_ctime_ns, final.st_size) or
                artifact_sha.hexdigest() != expected_sha256):
            raise ValueError("VMDK changed while computing multipart checksums")
    composite = base64_digest(composite_sha.digest())
    return {"part_bytes": part_bytes, "parts": parts, "composite_sha256": composite,
            "head_checksum_sha256": f"{composite}-{len(parts)}"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("disk")
    parser.add_argument("sha256")
    parser.add_argument("bytes", type=int)
    args = parser.parse_args()
    try:
        print(json.dumps(plan(args.disk, args.sha256, args.bytes), separators=(",", ":")))
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
