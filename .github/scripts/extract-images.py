#!/usr/bin/env python3
"""Pair old/new container image references across a PR diff.

Renovate rarely changes a whole image reference in this repo. Two of the three
image-carrying forms split the repository and the tag onto separate lines, so a
bump shows up in the diff as a lone `tag:` line while the repository sits on an
unchanged context line. Diffing the raw `+`/`-` hunks therefore misses most
bumps. Instead we extract the full image set from the base and head versions of
every changed file and diff those two sets.

Recognised forms:

    image: repo/name:tag                 # plain manifests, initContainers
    repository: repo/name                # bjw-s app-template / Helm values
    tag: "1.2.3"
    registry: ghcr.io                    # optional, next to repository

A chart that takes only a `tag:` is scanned when image-detect.toml names its image
([[tag_only]]). image_evidence.py fails the PR when a changed manifest shows an image
that was not found here.

Helm chart coordinates (`chart:` + `version:`, OCIRepository `url:`) are
deliberately not matched -- they are chart artifacts, not runnable images, and
grype cannot scan them.

Output: a GitHub Actions matrix on stdout, e.g.
    {"include": [{"old": "alpine:3.21", "new": "alpine:3.24", "file": "..."}]}
An image present in head but absent from base is emitted with old == "",
meaning "no baseline" -- the caller falls back to an absolute threshold.
"""

import argparse
import json
import re
import subprocess
import sys
import tomllib
from pathlib import Path

# A tag we can hand to a scanner. Rejects Helm templating and empty values.
IMAGE_RE = re.compile(r'^\s*(?:-\s+)?image:\s*["\']?([^"\'\s#]+)["\']?\s*(?:#.*)?$')
REPOSITORY_RE = re.compile(r'^(\s*)repository:\s*["\']?([^"\'\s#]+)["\']?\s*(?:#.*)?$')
REGISTRY_RE = re.compile(r'^(\s*)registry:\s*["\']?([^"\'\s#]+)["\']?\s*(?:#.*)?$')
TAG_RE = re.compile(r'^(\s*)tag:\s*["\']?([^"\'\s#]+)["\']?\s*(?:#.*)?$')


def _repo_key(ref: str) -> str:
    """Pairing key for an image reference: everything before tag and digest.

    `repo:tag@sha256:...` must key off `repo`, or a digest change alone would
    look like a brand-new image and lose its baseline.
    """
    ref = ref.split("@", 1)[0]
    return ref.rpartition(":")[0]


def _is_scannable(ref: str) -> bool:
    """Reject templated, empty, or untagged references."""
    if not ref or "{{" in ref or "${" in ref:
        return False
    if ref in ("{}", "[]", "null", "~"):
        return False
    # Must have a tag; an untagged ref would resolve to :latest and compare
    # against nothing meaningful.
    name, sep, tag = ref.split("@", 1)[0].rpartition(":")
    if not sep or "/" in tag:
        return False
    return bool(name and tag)


def _registry(lines: list, idx: int, indent: str):
    """Line index and value of the `registry:` next to the repository on line idx."""
    for step in (-1, 1):
        at = idx + step
        while 0 <= at < len(lines):
            body = lines[at].lstrip()
            if body and not body.startswith("#"):
                if len(lines[at]) - len(body) < len(indent) or REPOSITORY_RE.match(lines[at]):
                    break
                m = REGISTRY_RE.match(lines[at])
                if m and m.group(1) == indent and _is_plain(m.group(2)):
                    return at, m.group(2)
            at += step
    return None


def _is_plain(value: str) -> bool:
    return "{{" not in value and "${" not in value


def extract(text: str, tag_image: str = "") -> list:
    """All images in one file: (full reference, line indexes it was read from).

    `tag_image` is the file's [[tag_only]] image, used for a `tag:` that has no
    `repository:` beside it.
    """
    found = []
    lines = text.splitlines()

    for idx, line in enumerate(lines):
        if line.lstrip().startswith("#"):
            continue

        m = IMAGE_RE.match(line)
        if m and _is_scannable(m.group(1)):
            found.append((m.group(1), (idx,)))
            continue

        m = REPOSITORY_RE.match(line)
        if not m:
            continue
        indent, repo = m.group(1), m.group(2)
        if not _is_plain(repo):
            continue

        # Search to the end of the enclosing block, not a fixed number of lines:
        # a long comment above `tag:` must not hide the image from the scan.
        for at in range(idx + 1, len(lines)):
            follow = lines[at]
            body = follow.lstrip()
            if not body or body.startswith("#"):
                continue
            if len(follow) - len(body) < len(indent) or re.match(r"(---|\.\.\.)(\s|$)", follow):
                break  # left the block, or a new YAML document started
            if REPOSITORY_RE.match(follow):
                break  # next image block started; this one has no tag
            tm = TAG_RE.match(follow)
            if not tm:
                continue
            if len(tm.group(1)) != len(indent):
                continue  # different nesting level, not this image's tag
            tag = tm.group(2)
            if not _is_plain(tag):
                break
            registry = _registry(lines, idx, indent)
            if registry:
                found.append((f"{registry[1]}/{repo}:{tag}", (idx, at, registry[0])))
            else:
                found.append((f"{repo}:{tag}", (idx, at)))
            break

    if tag_image:
        used = {at for _, where in found for at in where}
        for idx, line in enumerate(lines):
            m = TAG_RE.match(line)
            if m and idx not in used and _is_plain(m.group(2)):
                found.append((tag_image.replace("{tag}", m.group(2)), (idx,)))

    return found


def tag_only(config: dict, path: str) -> str:
    return next((e["image"] for e in config.get("tag_only", []) if e["file"] == path), "")


def pair(old_refs: list, new_refs: list) -> list:
    """(old, new) for every image in the new list that the old list does not have.

    A repository can appear with several tags in one file. The baseline is then a
    tag the change removes, or else any tag of that repository that was there.
    """
    pairs = []
    for new in dict.fromkeys(new_refs):
        if new in old_refs:
            continue  # untouched by this PR
        same_repo = [o for o in old_refs if _repo_key(o) == _repo_key(new)]
        removed = [o for o in same_repo if o not in new_refs]
        pairs.append(((removed or same_repo or [""])[0], new))
    return pairs


def git_show(ref: str, path: str) -> str:
    """File contents at a git ref; empty string if the file does not exist."""
    result = subprocess.run(
        ["git", "show", f"{ref}:{path}"],
        capture_output=True,
        text=True,
    )
    return result.stdout if result.returncode == 0 else ""


def changed_files(base: str, head: str) -> list:
    result = subprocess.run(
        [
            "git", "diff", "--name-only", f"{base}...{head}",
            "--", "kubernetes/**.yml", "kubernetes/**.yaml",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    return [p for p in result.stdout.splitlines() if p.strip()]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    args = parser.parse_args()

    config = tomllib.loads(Path(__file__).with_name("image-detect.toml").read_text())
    pairs = {}
    for path in changed_files(args.base, args.head):
        image = tag_only(config, path)
        old_refs = [ref for ref, _ in extract(git_show(args.base, path), image)]
        new_refs = [ref for ref, _ in extract(git_show(args.head, path), image)]

        for old_ref, new_ref in pair(old_refs, new_refs):
            # Same image in two files (e.g. a shared sidecar) scans once, with a
            # baseline if either file has one.
            if not pairs.get(new_ref, {}).get("old"):
                pairs[new_ref] = {"old": old_ref, "new": new_ref, "file": path}

    include = sorted(pairs.values(), key=lambda p: p["new"])
    print(json.dumps({"include": include}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
