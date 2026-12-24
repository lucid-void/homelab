#!/usr/bin/env python3
"""Fetch a release file into a cache directory, verified against upstream checksums.

    ci_tools.py fetch --url URL --sums-url SUMS_URL --dir DIR [--name NAME]

The Gitea runner's cache is writable by every PR's job, so a restored file is
never trusted: the checksum file is downloaded fresh from upstream on every
call, and a cached file that does not match it is replaced by a fresh download
(which must match, or the call fails). Prints the verified file's path.
Standard library only: the runner image has no pip packages.
"""
import argparse
import hashlib
import os
import re
import sys
import tempfile
import urllib.request
from pathlib import Path


def expected_sha256(sums_text, name):
    """The SHA-256 the checksum file lists for exactly `name`."""
    for line in sums_text.splitlines():
        parts = line.split()
        bsd = re.fullmatch(r"SHA256 \((.+)\) = ([0-9a-fA-F]{64})", line.strip())
        if bsd:
            parts = [bsd.group(2), bsd.group(1)]
        if len(parts) < 2:
            continue
        listed = parts[-1].lstrip("*")
        if listed.startswith("./"):
            listed = listed[2:]
        if listed == name:
            return parts[0].lower()
    raise KeyError(name)


def file_matches(path, sha256):
    """True when the file exists and its SHA-256 is `sha256`."""
    try:
        with open(path, "rb") as f:
            digest = hashlib.file_digest(f, "sha256").hexdigest()
    except OSError:
        return False
    return digest == sha256


def _download(url, dest):
    req = urllib.request.Request(url, headers={"User-Agent": "homelab-ci"})
    with urllib.request.urlopen(req, timeout=120) as resp, open(dest, "wb") as out:
        while chunk := resp.read(1 << 20):
            out.write(chunk)


def fetch(url, sums_url, directory, name=None):
    name = name or url.rsplit("/", 1)[-1]
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / name

    req = urllib.request.Request(sums_url, headers={"User-Agent": "homelab-ci"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        want = expected_sha256(resp.read().decode(), name)

    if file_matches(target, want):
        print(f"cache hit, verified: {name}", file=sys.stderr)
        return target

    fd, tmp = tempfile.mkstemp(dir=directory, prefix=f".{name}.")
    os.close(fd)
    try:
        _download(url, tmp)
        if not file_matches(tmp, want):
            raise SystemExit(f"checksum mismatch for fresh download of {name}")
        os.replace(tmp, target)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
    print(f"downloaded, verified: {name}", file=sys.stderr)
    return target


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("fetch")
    f.add_argument("--url", required=True)
    f.add_argument("--sums-url", required=True)
    f.add_argument("--dir", required=True)
    f.add_argument("--name")
    args = parser.parse_args(argv)
    print(fetch(args.url, args.sums_url, args.dir, args.name))
    return 0


if __name__ == "__main__":
    sys.exit(main())
