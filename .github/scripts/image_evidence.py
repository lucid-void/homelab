#!/usr/bin/env python3
"""Second, independent look for images in changed manifests.

    image_evidence.py --base origin/main --head HEAD    # the CI gate
    image_evidence.py --all                             # every manifest on disk

extract-images.py decides what gets scanned. If it misses an image, nothing is
scanned and the gate would pass. This check fails instead: every sign of an image
in a changed manifest must be on a line the extractor used.

It shares no parsing with the extractor, so one bug cannot blind both. The extractor
walks YAML blocks by indentation; this file ignores layout and looks at raw text:

    image     a key ending in "image" with a value (also `--image=...`)
    tag       a key `tag` / `newTag` / `imageTag` with a value
    repository, registry, digest    the same, for the other parts of a split image
    reference anything shaped like registry/path:tag or path@sha256:..., under any key
    no-image  a workload or HelmRelease with neither an extracted image nor a sign of one

Exceptions: image-detect.toml. Standard library only: the runner has no PyYAML.
"""
import argparse
import importlib.util
import re
import subprocess
import sys
import tomllib
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
CONFIG = ".github/scripts/image-detect.toml"

# These always run a container, so finding no image in one is itself suspicious.
RUNS_IMAGES = {"Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "CronJob",
               "Pod", "HelmRelease"}
# Flux sources: `ref.tag` is a git tag or a chart artifact, never a container.
SOURCES = {"GitRepository", "OCIRepository"}

VALUE = r"""["']?\s*(?::(?=\s)|(?<=["']):|=)\s*(?:[&!]\S+\s+)*(\S+)"""
KEYS = [
    ("image", re.compile(r"(?<![\w.])[\w.-]*(?:image|Image|IMAGE)" + VALUE)),
    ("tag", re.compile(r"(?<![\w.-])(?:tag|\w*Tag)" + VALUE)),
    ("repository", re.compile(r"(?<![\w.-])(?:repository|\w*Repository)" + VALUE)),
    ("registry", re.compile(r"(?<![\w.-])(?:registry|\w*Registry)" + VALUE)),
    ("digest", re.compile(r"(?<![\w.-])(?:digest|\w*Digest)" + VALUE)),
]
REFERENCE = re.compile(
    r"(?<![\w./:@$}%-])"
    r"((?:[a-z0-9][a-z0-9._-]*(?::\d+)?/)+[a-z0-9][a-z0-9._-]*"
    r"(?::(?=[\w.-]*\d)\w[\w.-]*(?:@sha256:[0-9a-f]{64})?|@sha256:[0-9a-f]{64}))"
    r"(?![\w/:])"
)
NOT_A_VALUE = {"", "{}", "[]", "null", "~", "true", "false", "|", "|-"}


def strip_comment(line):
    if line.lstrip().startswith("#"):
        return ""
    quote = None
    for i, c in enumerate(line):
        if quote:
            quote = None if c == quote else quote
        elif c in "\"'" and (i == 0 or line[i - 1] in " \t:=[{,"):
            quote = c
        elif c == "#" and line[i - 1] in " \t":
            return line[:i]
    return line


def documents(lines):
    """(first line, last line + 1, kind, name) per YAML document."""
    starts = [0] + [i for i, line in enumerate(lines) if re.match(r"---(\s|$)", line)]
    for start, end in zip(starts, starts[1:] + [len(lines)]):
        body = "\n".join(lines[start:end])
        kind = re.search(r"^[\"']?kind[\"']?:\s*[\"']?(\w+)", body, re.M)
        name = re.search(r"^metadata:.*?^\s+name:\s*[\"']?([\w.-]+)", body, re.M | re.S)
        yield start, end, kind and kind[1], name[1] if name else "?"


def signs(text):
    """Every sign of an image: (rule, line index, value)."""
    lines = [strip_comment(line) for line in text.splitlines()]
    for start, end, kind, _ in documents(lines):
        body = "\n".join(lines[start:end])
        seen = set()
        for rule, pattern in KEYS:
            if rule != "image" and kind in SOURCES:
                continue
            for m in pattern.finditer(body):
                value = m[1].strip("\"',}]")
                # A nested map or list: its own keys are looked at instead.
                if value in NOT_A_VALUE or m[1][0] in "{[" or m[1].endswith(":") or value == "-":
                    continue
                # An alias of something under an image key: checked where it is defined.
                if value[0] == "*" and re.search(
                        r"[iI]mage[\"']?\s*:\s+&" + re.escape(value[1:]) + r"(?!\S)", body):
                    continue
                line = start + body.count("\n", 0, m.start(1))
                seen.add((line, value))
                yield rule, line, value
        for m in REFERENCE.finditer(body):
            line = start + body.count("\n", 0, m.start(1))
            if (line, m[1]) not in seen:
                yield "reference", line, m[1]


def missed(text, found):
    """Signs no extracted image accounts for: (rule, line index, what).

    `found` is the extractor's result: (reference, line indexes it was read from).
    """
    used = defaultdict(list)
    for ref, where in found:
        for line in where:
            used[line].append(ref)
    out = [(rule, line, value) for rule, line, value in signs(text)
           if not any(value in ref for ref in used.get(line, []))]
    # A document that already has a missed sign above needs no second finding.
    known = used.keys() | {line for _, line, _ in out}
    for start, end, kind, name in documents(text.splitlines()):
        if kind in RUNS_IMAGES and not any(start <= line < end for line in known):
            out.append(("no-image", start, f"{kind}/{name}"))
    return out


def check(path, text, found, allow):
    """Error lines for one manifest, after applying the allowlist."""
    by_rule = defaultdict(list)
    for rule, line, what in missed(text, found):
        by_rule[rule].append((line, what))
    entries = {e["rule"]: e for e in allow if e["file"] == path}
    errors = []
    for rule in sorted(by_rule.keys() | entries.keys()):
        hits, entry = by_rule.get(rule, []), entries.get(rule)
        want = entry.get("count", 1) if entry else 0
        if len(hits) == want:
            continue
        if entry:
            errors.append((path, (hits or [(0, "")])[0][0],
                           f'the allow entry for rule "{rule}" covers {want} finding(s) but there '
                           f"are {len(hits)}: {', '.join(w for _, w in hits) or 'none'}. Update or "
                           f"remove that entry in {CONFIG}."))
            continue
        for line, what in hits:
            errors.append((path, line, explain(rule, what)))
    return errors


def explain(rule, what):
    if rule == "no-image":
        problem = f"{what} runs containers, but no image was found in it, so none is scanned."
    else:
        problem = f'this looks like a container image ({rule} "{what}"), but it was not scanned.'
    return (
        f"{problem} Fix: write it as `image: repo:tag`, or as `repository:` and `tag:` "
        f"at the same level. A chart that takes only a tag: add a [[tag_only]] entry in {CONFIG}. "
        f'Nothing here to scan: add an [[allow]] entry with file, rule = "{rule}" and a reason. '
        f"If the manifest is already in one of those forms, fix .github/scripts/extract-images.py."
    )


def validate(config):
    keys = {"allow": ({"file", "rule", "reason"}, {"count"}),
            "tag_only": ({"file", "image", "reason"}, set())}
    for table, entries in config.items():
        if table not in keys:
            raise ValueError(f"{CONFIG}: unknown table {table!r}")
        required, optional = keys[table]
        seen = set()
        for e in entries:
            if not required <= e.keys() <= required | optional or not e["reason"].strip():
                raise ValueError(f"{CONFIG}: [[{table}]] needs {sorted(required)}, got {e}")
            key = (e["file"], e.get("rule"))
            if key in seen:
                raise ValueError(f"{CONFIG}: duplicate [[{table}]] entry for {key}")
            seen.add(key)
    return config


def load_extractor():
    spec = importlib.util.spec_from_file_location("extract_images", HERE / "extract-images.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--all", action="store_true", help="every tracked manifest, as on disk")
    args = parser.parse_args()
    if not args.all and not args.base:
        parser.error("--base or --all is required")

    config = validate(tomllib.loads((HERE / "image-detect.toml").read_text()))
    if args.all:
        paths = git("ls-files", "-z", "kubernetes").split("\0")
    else:
        # d: a deleted file has nothing left to scan
        paths = git("diff", "--name-only", "-z", "--diff-filter=d",
                    f"{args.base}...{args.head}", "--", "kubernetes").split("\0")
    paths = [p for p in paths if p.lower().endswith((".yml", ".yaml"))]

    extractor, errors = load_extractor(), []
    for path in paths:
        text = Path(path).read_text() if args.all else git("show", f"{args.head}:{path}")
        found = extractor.extract(text, extractor.tag_only(config, path))
        errors += check(path, text, found, config.get("allow", []))

    for path, line, message in errors:
        print(f"::error file={path},line={line + 1}::{path}:{line + 1}: {message}")
    print(f"{len(paths)} manifest(s) checked, {len(errors)} problem(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
