#!/usr/bin/env python3
"""Select only Metalink resources matching the already-verified ISO pin."""

import argparse
import json
import re
import sys
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from xml.etree import ElementTree

MAX_DESCRIPTOR = 2 * 1024 * 1024
MAX_HEADERS = 64 * 1024
MAX_MIRRORS = 4
V4 = "{urn:ietf:params:xml:ns:metalink}"
V3 = "{http://www.metalinker.org/}"
MEDIA_TYPES = {"application/metalink4+xml", "application/metalink+xml"}
TOKEN = r"[!#$%&'*+.^_`|~0-9A-Za-z-]+"
LINK_PARAM = re.compile(rf'\s*;\s*({TOKEN})(?:\s*=\s*(?:"([^"\\]*)"|({TOKEN})))?')
LINK_TARGET = re.compile(r"\s*<([^<>\s]+)>")
HOST_LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")


def url_host(url):
    """Return the HTTPS DNS host for a bounded URL or reject the URL."""
    if not re.fullmatch(r"[!-~]{1,4096}", url) or "\\" in url:
        raise ValueError("invalid URL")
    parts = urlsplit(url)
    host = parts.hostname
    if (parts.scheme != "https" or not host or parts.username is not None
            or parts.port not in (None, 443) or parts.fragment
            or not all(HOST_LABEL.fullmatch(label) for label in host.split("."))):
        raise ValueError("URL must use HTTPS with an approved host and no credentials")
    return host


def allowed_hosts(extra_hosts, *origins):
    hosts = {url_host(origin) for origin in origins if origin}
    for host in json.loads(extra_hosts):
        if isinstance(host, str) and all(HOST_LABEL.fullmatch(label) for label in host.lower().split(".")):
            hosts.add(host.lower())
        else:
            raise ValueError("invalid Metalink mirror host")
    return hosts


def read_bounded(path, maximum):
    with Path(path).open("rb") as stream:
        data = stream.read(maximum + 1)
    if not data or len(data) > maximum:
        raise ValueError("metadata is empty or exceeds its size limit")
    return data


def links(value):
    """Parse a Link field with token/quoted parameters and comma separators."""
    position = 0
    while position < len(value):
        target = LINK_TARGET.match(value, position)
        if target is None:
            raise ValueError("invalid Link header")
        position = target.end()
        params = {}
        while param := LINK_PARAM.match(value, position):
            name, quoted, token = param.groups()
            name = name.lower()
            if name in params:
                raise ValueError("ambiguous Link header parameter")
            params[name] = quoted if quoted is not None else token or ""
            position = param.end()
        yield target[1], params
        tail = re.match(r"\s*(,|$)", value[position:])
        if tail is None:
            raise ValueError("invalid Link header separator")
        position += tail.end()


def discover(args):
    """Read only the final successful response's describedby Link fields."""
    data = read_bounded(args.path, MAX_HEADERS).decode("iso-8859-1")
    blocks = re.split(r"\r?\n\r?\n", data.strip())
    final = blocks[-1].splitlines()
    if not final or not re.fullmatch(r"HTTP/[\d.]+ 2\d\d(?: .*)?", final[0]):
        return []
    hosts = allowed_hosts(args.hosts, args.origin, args.effective_url)
    references = set()
    for line in final[1:]:
        name, colon, value = line.partition(":")
        if name.lower() != "link" or not colon:
            continue
        for target, params in links(value.strip()):
            if "describedby" not in params.get("rel", "").lower().split():
                continue
            if params.get("type", "").lower() not in MEDIA_TYPES:
                continue
            url = urljoin(args.effective_url, target)
            if url_host(url) in hosts:
                references.add(url)
    if len(references) > 1:
        raise ValueError("multiple Metalink descriptors advertised")
    return sorted(references)


def extract(args):
    """Read v4 or v3 XML without allowing DTDs or entities."""
    data = read_bounded(args.path, MAX_DESCRIPTOR).decode("utf-8-sig")
    if "\0" in data or "<!DOCTYPE" in data or "<!ENTITY" in data:
        raise ValueError("unsupported XML declaration")
    root = ElementTree.fromstring(data)
    if root.tag == f"{V4}metalink":
        ns = V4
        files_path, hashes_path, urls_path = "file", "hash", "url"
    elif root.tag == f"{V3}metalink":
        ns = V3
        files_path, hashes_path, urls_path = "files/file", "verification/hash", "resources/url"
    else:
        raise ValueError("unsupported Metalink document")

    files = [file for file in root.findall(ns + files_path.replace("/", "/" + ns))
             if file.get("name") == args.filename]
    if len(files) != 1:
        raise ValueError("Metalink must identify exactly one approved ISO filename")
    media = files[0]
    hashes = media.findall(ns + hashes_path.replace("/", "/" + ns))
    approved = [("256", args.sha256)]
    if args.sha512:
        approved.append(("512", args.sha512))
    matched = False
    for bits, digest in approved:
        values = [(element.text or "").strip().lower() for element in hashes
                  if element.get("type", "").lower() in {f"sha-{bits}", f"sha{bits}"}]
        if values:
            if values != [digest]:
                raise ValueError(f"Metalink SHA-{bits} does not match the approved ISO checksum")
            matched = True
    if not matched:
        raise ValueError("Metalink does not provide an approved whole-file checksum")

    sizes = media.findall(f"{ns}size")
    size = None
    if sizes:
        value = (sizes[0].text or "").strip()
        if len(sizes) != 1 or not re.fullmatch(r"[1-9][0-9]{0,12}", value):
            raise ValueError("invalid Metalink file size")
        size = int(value)
        if size > args.limit or (args.size and size != args.size):
            raise ValueError("Metalink file size outside the approved bounds")

    hosts = allowed_hosts(args.hosts, args.origin, args.metadata_url, args.effective_url)
    urls = {}
    for element in media.findall(ns + urls_path.replace("/", "/" + ns)):
        url = (element.text or "").strip()
        try:
            if url_host(url) not in hosts:
                continue
        except ValueError:
            continue
        if ns == V4:
            priority = element.get("priority", "999999")
            if not re.fullmatch(r"[1-9][0-9]{0,5}", priority):
                continue
            priority = int(priority)
        else:
            preference = element.get("preference", "1")
            if not re.fullmatch(r"(?:100|[1-9][0-9]?)", preference):
                continue
            priority = 100 - int(preference)
        urls[url] = min(priority, urls.get(url, priority))

    return {"size_bytes": size, "urls": sorted(urls, key=urls.get)[:MAX_MIRRORS]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("discover", "extract"):
        command = commands.add_parser(name)
        command.add_argument("path")
        command.add_argument("--origin", required=True)
        command.add_argument("--effective-url", default="")
        command.add_argument("--hosts", default="[]")
        if name == "extract":
            command.add_argument("--metadata-url", default="")
            command.add_argument("--filename", required=True)
            command.add_argument("--sha256", required=True)
            command.add_argument("--sha512", default="")
            command.add_argument("--size", type=int, required=True)
            command.add_argument("--limit", type=int, required=True)
    args = parser.parse_args()
    try:
        data = discover(args) if args.command == "discover" else extract(args)
    except (ValueError, OSError, ElementTree.ParseError, RecursionError) as exc:
        print(f"iso-metalink: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(data))
    return 0


if __name__ == "__main__":
    sys.exit(main())
