"""Verify a local pinned disk archive and extract exactly one regular RAW file."""

import gzip
import hashlib
import os
from pathlib import Path
import stat
import sys
import tarfile

CHUNK_SIZE = 1024 * 1024
TAR_OVERHEAD_LIMIT = 64 * 1024


class BoundedTarStream:
    def __init__(self, stream, limit):
        self.stream = stream
        self.remaining = limit

    def read(self, size):
        data = self.stream.read(min(size, self.remaining + 1))
        self.remaining -= len(data)
        if self.remaining < 0:
            raise ValueError("expanded tar stream exceeds its size limit")
        return data


def verify_archive(source, copy, size, expected):
    digest = hashlib.sha512()
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as original, copy.open("xb") as verified:
        metadata = os.fstat(original.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_size != size:
            raise ValueError("archive must be a regular file of the pinned size")
        remaining = size
        while remaining:
            data = original.read(min(CHUNK_SIZE, remaining))
            if not data:
                raise ValueError("archive ended before the pinned size")
            digest.update(data)
            verified.write(data)
            remaining -= len(data)
        if original.read(1):
            raise ValueError("archive exceeds the pinned size")
    if digest.hexdigest() != expected:
        raise ValueError("archive SHA-512 differs from the publisher pin")


def extract_raw(copy, destination, name, size):
    digest = hashlib.sha256()
    with gzip.open(copy, "rb") as archive:
        bounded = BoundedTarStream(archive, size + TAR_OVERHEAD_LIMIT)
        with tarfile.open(fileobj=bounded, mode="r|", ignore_zeros=True) as members:
            member = members.next()
            if (
                member is None
                or member.type not in (tarfile.REGTYPE, tarfile.AREGTYPE)
                or member.issparse()
                or member.name != name
                or member.size != size
            ):
                raise ValueError("archive does not contain the exact regular RAW member")
            with members.extractfile(member) as raw, destination.open("xb") as disk:
                remaining = size
                while remaining:
                    data = raw.read(min(CHUNK_SIZE, remaining))
                    if not data:
                        raise ValueError("truncated RAW member")
                    digest.update(data)
                    if data.count(0) == len(data):
                        disk.seek(len(data), os.SEEK_CUR)
                    else:
                        disk.write(data)
                    remaining -= len(data)
                disk.truncate(size)
            if members.next() is not None:
                raise ValueError("archive must contain only the pinned RAW member")
        # Reach the gzip trailer even if the tar reader has stopped at padding.
        while bounded.read(CHUNK_SIZE):
            pass
    return digest.hexdigest()


def main():
    source, directory, archive_size, sha512, raw_name, raw_size = sys.argv[1:]
    stage = Path(directory)
    copy = stage / "verified.tar.gz"
    try:
        verify_archive(source, copy, int(archive_size), sha512)
        digest = extract_raw(copy, stage / "source.raw", raw_name, int(raw_size))
    except (OSError, EOFError, tarfile.TarError, ValueError) as exc:
        sys.exit(f"prepare-disk-input: {exc}")
    copy.unlink()
    print(digest)


if __name__ == "__main__":
    main()
