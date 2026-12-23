#!/usr/bin/env python3
"""Normalise grype + osv-scanner output, compute the CVE delta, render the PR comment.

Three subcommands:

    analyze    -- one image pair. Reads the raw scanner output from a scan
                  directory, writes meta.json, exits non-zero if the gate fails.
    osv-check  -- checks one osv-scanner run: its exit code and that its output
                  parses.
    comment    -- all image pairs. Reads every meta.json and renders the
                  markdown posted to the PR.

Gate: when a baseline exists, any Critical, High or unknown-severity finding the
running image does not already have fails, even when the upgrade fixes more than it
adds. "Already has" is decided per finding, never from totals: see `new_findings`.
A baseline that exists but could not be scanned counts as empty, so every such
finding is new. For a brand-new image there is nothing to compare against, so an
absolute threshold applies instead: any Critical fails.

The two scanners disagree on how severity is expressed and both are normalised
to the same Critical/High/Medium/Low bands here:

  grype  -- `matches[].vulnerability.severity`, already a band name. Stable
            across the versions this repo has used.
  osv v2 -- no severity label at all. `database_specific.severity` (which
            osv-scanner v1 populated, and which the pre-2026 version of this
            workflow keyed off) is now consistently null, so the v1 filters
            silently counted zero for every image. v2 exposes severity only as
            a CVSS base score, banded here using the standard CVSS v3 ranges.
            The workflow reads osv-scanner's gh-annotations output, whose CVSS
            column is the JSON format's `groups[].max_severity`: the JSON
            reporter embeds every full advisory and needed more than 6 GiB on
            tdarr_node 3.12.00, the gh-annotations one ~0.5 GiB. (SARIF is not
            a substitute: its per-rule score can miss a grouped advisory.)
"""

import argparse
import glob
import json
import os
import re
import sys
from collections import Counter, defaultdict

# Standard CVSS v3.1 qualitative severity ranges.
CVSS_BANDS = [(9.0, "Critical"), (7.0, "High"), (4.0, "Medium"), (0.0, "Low")]

GATING = ("Critical", "High", "Unknown")

# Package types installed by the distribution's package manager. Their file is only
# the package database, so the package name alone says where the finding is.
OS_PACKAGES = {"deb", "apk", "rpm", "alpm", "portage"}


def band(score):
    """CVSS base score -> qualitative band. None for an unscored advisory."""
    if score is None:
        return "Unknown"
    for threshold, name in CVSS_BANDS:
        if score >= threshold:
            return name
    return "Unknown"


class Finding:
    """One vulnerability occurrence, normalised across scanners."""

    __slots__ = ("vid", "ids", "package", "version", "severity", "ecosystem", "place")

    def __init__(self, vid, package, version, severity, ecosystem, place=""):
        self.vid = vid
        self.ids = [vid]  # every advisory ID on this row; osv-scanner groups some
        self.package = package
        self.version = version
        self.severity = severity
        self.ecosystem = ecosystem
        self.place = place  # the file the package was found in

    def as_row(self):
        return [self.package, self.version, self.vid, self.severity, self.ecosystem]


def load(path):
    if not path or not os.path.exists(path) or os.path.getsize(path) == 0:
        return None
    try:
        with open(path) as fh:
            return json.load(fh)
    except (json.JSONDecodeError, OSError):
        return None


def parse_grype(path):
    data = load(path)
    if not data:
        return []
    findings = []
    for match in data.get("matches") or []:
        vuln = match.get("vulnerability") or {}
        artifact = match.get("artifact") or {}
        kind = artifact.get("type", "?")
        locations = artifact.get("locations") or []
        # Supporting evidence (a copyright file, say) is not where the package lives.
        primary = [loc for loc in locations
                   if (loc.get("annotations") or {}).get("evidence") == "primary"]
        paths = sorted({loc.get("path", "?") for loc in primary or locations})
        # grype's "Negligible" is a known severity: a low one, not an unknown one.
        severity = (vuln.get("severity") or "Unknown").capitalize()
        findings.append(
            Finding(
                vuln.get("id", "?"),
                artifact.get("name", "?"),
                artifact.get("version", "?"),
                "Low" if severity == "Negligible" else severity,
                kind,
                "" if kind in OS_PACKAGES else ", ".join(paths),
            )
        )
    return findings


class OsvFormatError(ValueError):
    """osv-scanner's gh-annotations output is not in the shape parsed here."""


# The vulnerability table osv-scanner renders per source file. Any other table
# header means the format changed: fail loudly rather than count zero.
OSV_HEADER = ["PACKAGE", "VULNERABILITY ID", "CVSS", "CURRENT VERSION", "FIXED VERSION"]
# Only with --x-flag-deprecated-packages, which the workflow does not pass.
OSV_DEPRECATION_HEADER = ["PACKAGE", "CURRENT VERSION", "DEPRECATED"]

_GH_UNESCAPE = {"%25": "%", "%0D": "\r", "%0A": "\n"}


def _preferred_id(ids):
    """Prefer a CVE ID so grype and osv IDs line up in the comment."""
    for vid in ids:
        if vid.startswith("CVE-"):
            return vid
    return ids[0] if ids else "?"


def _source_path(path):
    # osv-scanner prints the source relative to the job's working directory
    # (`../../../../var/lib/dpkg/status`); image paths are absolute.
    while path.startswith("../"):
        path = path[3:]
    return path if path.startswith("/") else "/" + path


def parse_osv(path):
    """osv-scanner `--format gh-annotations` (which it writes to stderr).

    One `::error file=<source>,line=1::<table>` line per source file; the table
    has one row per package and alias group, the same rows the JSON format has
    under `results[].packages[].groups[]`, and its CVSS column is that group's
    `max_severity`. A group with several IDs continues on lines whose PACKAGE
    cell is empty. There is no ecosystem column, so the last column of a
    finding carries the source file instead.
    """
    if not path or not os.path.exists(path):
        return []
    findings = []
    with open(path, errors="replace") as fh:
        for line in fh:
            if not line.startswith("::error file="):
                continue  # osv-scanner's own log lines share the stream
            data = line.rstrip("\n").split("::", 2)[2]
            lines = re.sub("%25|%0D|%0A", lambda m: _GH_UNESCAPE[m.group(0)], data).split("\n")
            source = _source_path(lines[0])
            header, current, ids = None, None, None
            for row in lines[1:]:
                if not row.startswith("|"):
                    continue  # +----+ borders
                cells = [c.strip() for c in row.strip().strip("|").split("|")]
                if header is None:
                    header = cells
                    if header == OSV_DEPRECATION_HEADER:
                        break
                    if header != OSV_HEADER:
                        raise OsvFormatError(f"unexpected osv-scanner table header {header}")
                    continue
                if len(cells) != len(OSV_HEADER):
                    raise OsvFormatError(f"unexpected osv-scanner table row {cells}")
                package, vid, cvss, version, _fixed = cells
                vid = vid.removeprefix("https://osv.dev/")
                if package:
                    try:
                        score = float(cvss) if cvss else None
                    except ValueError:
                        raise OsvFormatError(f"unexpected CVSS cell {cvss!r}") from None
                    ids = [vid] if vid else []
                    current = Finding("?", package, version, band(score), source, source)
                    findings.append(current)
                elif current is None:
                    raise OsvFormatError(f"continuation row before any package: {cells}")
                elif vid:  # a multi-line FIXED VERSION cell leaves the ID blank
                    ids.append(vid)
                current.vid = _preferred_id(ids)
                current.ids = ids or ["?"]
    return findings


def osv_check(args):
    """Fail unless osv-scanner exited cleanly and its output parses.

    Exit 0 means no vulnerabilities, 1 means some were found; anything else is
    an error. Exit 1 with nothing parsed means the output was not understood.
    """
    if args.exit_code not in (0, 1):
        print(f"osv-scanner failed (exit {args.exit_code})")
        return 1
    try:
        findings = parse_osv(args.file)
    except OsvFormatError as err:
        print(f"osv-scanner output not understood: {err}")
        return 1
    if args.exit_code == 1 and not findings:
        print("osv-scanner reported vulnerabilities but none were parsed")
        return 1
    print(f"osv-scanner: {len(findings)} finding(s)")
    return 0


def counts(findings):
    out = {"Critical": 0, "High": 0, "Medium": 0, "Low": 0, "Unknown": 0}
    for finding in findings:
        out[finding.severity if finding.severity in out else "Unknown"] += 1
    return out


def _covers(old, new):
    """The old finding is at least as severe as the new one, as far as anyone knows.

    An unknown severity only matches itself, or a Critical, which nothing exceeds.
    """
    return old.severity in (new.severity, "Critical")


def _place(finding):
    """The file, without version numbers, which change with every upgrade."""
    path = finding.place
    if len(finding.version) > 1:
        path = path.replace(finding.version, "#")
    return re.sub(r"\d+(\.\d+)+", "#", path)


def _is_go_code(package):
    return package == "stdlib" or package.startswith("golang.org/x/")


def new_findings(old, new):
    """Split the gating findings of `new`: (not in the old image, known Go copies).

    A finding is already in the old image when the same advisory was there for the
    same package in the same file, at least as severe. Each old finding accounts for
    one new finding, so an extra copy is new. A row with several advisory IDs is only
    known when the old image had every one of them.

    One exception, returned separately: the Go standard library contains copies of
    golang.org/x modules, and one GO- advisory covers both. The second match of that
    advisory in the same binary is the flaw the running binary already has.
    """
    available, go_code = defaultdict(list), defaultdict(list)
    for finding in old:
        for vid in finding.ids:
            available[vid, finding.package, _place(finding)].append(finding)
            if vid.startswith("GO-") and _is_go_code(finding.package):
                go_code[vid, _place(finding)].append(finding)

    introduced, copies = [], []
    gating = sorted((f for f in new if f.severity in GATING),
                    key=lambda f: GATING.index(f.severity))
    for finding in gating:
        place = _place(finding)
        matched = []
        for vid in finding.ids:
            candidates = available[vid, finding.package, place]
            # Prefer an equal severity, so a Critical is left for another Critical.
            match = min((o for o in candidates if _covers(o, finding)),
                        key=lambda o: o.severity != finding.severity, default=None)
            matched.append((candidates, match))
        if all(match for _, match in matched):
            for candidates, match in matched:
                candidates.remove(match)
        elif _is_go_code(finding.package) and all(
            any(o.package != finding.package and _covers(o, finding)
                for o in go_code[vid, place])
            for vid in finding.ids
        ):
            copies.append(finding)
        else:
            introduced.append(finding)
    return introduced, copies


def rows(findings):
    """Table rows, identical ones merged, worst first."""
    seen = Counter(tuple(f.as_row()) for f in findings)
    out = [[*row[:4], f"{row[4]} (x{n})" if n > 1 else row[4]] for row, n in seen.items()]
    return sorted(out, key=lambda r: (GATING.index(r[3]), r[2], r[0], r[4]))


def usable(path):
    """The scan left a result: grype JSON with a match list, or an osv file."""
    if path.endswith(".json"):
        return isinstance((load(path) or {}).get("matches"), list)
    return os.path.exists(path)


def analyze(args):
    scan_dir = args.dir
    has_baseline = bool(args.old)

    tools = {}
    failed = False

    for name, parser, new_file, old_file in (
        ("grype", parse_grype, "grype.json", "grype-old.json"),
        ("osv", parse_osv, "osv.gha", "osv-old.gha"),
    ):
        new_path, old_path = (os.path.join(scan_dir, f) for f in (new_file, old_file))
        if not usable(new_path):
            print(f"{name}: no usable result for {args.new}")
            return 1
        baseline_ok = has_baseline and usable(old_path)
        new = parser(new_path)
        old = parser(old_path) if baseline_ok else []

        introduced, copies, fixed = [], [], []
        if has_baseline:
            introduced, copies = new_findings(old, new)
            regressed = bool(introduced)
            remaining = {vid for f in new for vid in f.ids}
            fixed = [f for f in old if f.severity in GATING and not remaining & set(f.ids)]
        else:
            regressed = counts(new)["Critical"] > 0
        failed = failed or regressed

        tools[name] = {
            "counts": counts(new),
            "old_counts": counts(old),
            "introduced": rows(introduced),
            "copies": rows(copies),
            "fixed": rows(fixed),
            "baseline_failed": has_baseline and not baseline_ok,
            "regressed": regressed,
        }

    meta = {
        "new_image": args.new,
        "old_image": args.old,
        "file": args.file,
        "has_baseline": has_baseline,
        "is_major_bump": is_major_bump(args.old, args.new),
        "passed": not failed,
        "tools": tools,
    }

    with open(os.path.join(scan_dir, "meta.json"), "w") as fh:
        json.dump(meta, fh, indent=2)

    for name, tool in tools.items():
        print(
            f"{name}: {tool['old_counts']['Critical']}C/{tool['old_counts']['High']}H "
            f"-> {tool['counts']['Critical']}C/{tool['counts']['High']}H "
            f"({len(tool['fixed'])} fixed, {len(tool['introduced'])} introduced)"
            f"{'  BASELINE SCAN FAILED' if tool['baseline_failed'] else ''}"
            f"{'  REGRESSION' if tool['regressed'] else ''}"
        )
        for row in tool["introduced"]:
            print("  new: " + "  ".join(row))

    return 1 if failed else 0


def is_major_bump(old, new):
    if not old or not new:
        return False

    def major(ref):
        tag = ref.split("@", 1)[0].rpartition(":")[2]
        digits = "".join(c if c.isdigit() else " " for c in tag).split()
        return int(digits[0]) if digits else None

    old_major, new_major = major(old), major(new)
    return old_major is not None and new_major is not None and new_major > old_major


def changelog_url(image):
    repo = image.split("@", 1)[0].rpartition(":")[0]
    repo = repo[len("docker.io/"):] if repo.startswith("docker.io/") else repo
    if repo.startswith("ghcr.io/immich-app/immich-"):
        return "https://github.com/immich-app/immich/releases"
    if repo.startswith("ghcr.io/"):
        return f"https://github.com/{repo[len('ghcr.io/'):]}/releases"
    if repo.startswith("lscr.io/linuxserver/"):
        name = repo[len("lscr.io/linuxserver/"):]
        return f"https://github.com/linuxserver/docker-{name}/releases"
    if "/" in repo:
        return f"https://hub.docker.com/r/{repo}/tags"
    return f"https://hub.docker.com/_/{repo}/tags"


def delta_cell(before, after):
    diff = after - before
    if diff > 0:
        return f"+{diff}"
    if diff < 0:
        return f"{diff} ✅"
    return "0"


MAX_ROWS = 50


def render_table(out, rows, header):
    out.append(f"| {' | '.join(header)} |")
    out.append("|" + "|".join("---" for _ in header) + "|")
    for pkg, ver, vid, sev, eco in rows[:MAX_ROWS]:
        out.append(f"| `{pkg}` | {ver} | {vid} | **{sev}** | {eco} |")
    if len(rows) > MAX_ROWS:
        out.append(f"\n_{len(rows) - MAX_ROWS} more in the artifact's `meta.json`._")


def render_section(out, summary, rows, columns):
    out.append("<details>")
    out.append(f"<summary>{summary}</summary>\n")
    render_table(out, rows, columns)
    out.append("\n</details>\n")


def render_detail(out, tool, label, columns):
    what = "Critical/High/unknown finding(s)"
    if tool.get("baseline_failed"):
        out.append(
            f"**{label}: ⚠️ the running image could not be scanned**, so every finding "
            "counts as new. Re-run the checks; if the old tag is gone, this cannot clear.\n"
        )
    if tool["introduced"]:
        render_section(out, f"{label} — ❌ {len(tool['introduced'])} new {what}",
                       tool["introduced"], columns)
    else:
        out.append(f"**{label}:** no new {what}. ✅\n")
    if tool.get("copies"):
        render_section(
            out, f"{label} — ℹ️ {len(tool['copies'])} known Go advisory(ies) matched again in "
            "the same binary (not blocking)", tool["copies"], columns)
    if tool["fixed"]:
        render_section(out, f"{label} — ✅ {len(tool['fixed'])} {what} fixed by this upgrade",
                       tool["fixed"], [columns[0], "Was"] + columns[2:])


def comment(args):
    metas = []
    for path in sorted(glob.glob(os.path.join(args.artifacts, "*", "meta.json"))):
        data = load(path)
        if data:
            metas.append(data)

    # A scan job that dies (OOM, runner restart) uploads no meta.json, so the
    # matrix -- not the artifacts -- says which images should have a result.
    expected = []
    if args.matrix:
        expected = [e.get("new", "") for e in json.loads(args.matrix).get("include") or []]
    scanned = {m["new_image"] for m in metas}
    missing = [image for image in expected if image not in scanned]

    out = ["## 🔍 Image Security Scan Results", ""]

    if not metas and not missing:
        out.append("_No container image changes detected in this PR._")
        print("\n".join(out))
        return 0

    overall = all(m["passed"] for m in metas) and not missing

    for image in missing:
        out.append(f"### `{image}` — ❌ Scan failed")
        out.append(
            "_The scan job ended without a result, so this image was **not** "
            "checked. See the `Scan` job's log; re-run the checks once the cause "
            "is fixed._\n"
        )
        out.append("---\n")

    for meta in metas:
        new, old = meta["new_image"], meta["old_image"]
        badge = "✅ Pass" if meta["passed"] else "❌ Fail"
        grype, osv = meta["tools"]["grype"], meta["tools"]["osv"]

        if meta["has_baseline"]:
            old_tag = old.rpartition(":")[2]
            new_tag = new.rpartition(":")[2]
            out.append(f"### `{old_tag}` → `{new_tag}` — {badge}")
            out.append(f"_`{new}`_ · <sub>{meta['file']}</sub>\n")

            if meta["is_major_bump"]:
                out.append(
                    f"> ⚠️ **Major version bump** `{old_tag}` → `{new_tag}` — review the "
                    f"[upstream changelog]({changelog_url(new)}) for breaking changes and "
                    f"configuration migrations before merging.\n"
                )

            gc, go = grype["counts"], grype["old_counts"]
            oc, oo = osv["counts"], osv["old_counts"]
            out.append("| | Critical | High | Medium | Low |")
            out.append("|-|----------|------|--------|-----|")
            out.append(
                f"| grype before (`{old_tag}`) | {go['Critical']} | {go['High']} | "
                f"{go['Medium']} | {go['Low']} |"
            )
            out.append(
                f"| grype after (`{new_tag}`) | {gc['Critical']} | {gc['High']} | "
                f"{gc['Medium']} | {gc['Low']} |"
            )
            out.append(
                f"| grype delta | **{delta_cell(go['Critical'], gc['Critical'])}** | "
                f"**{delta_cell(go['High'], gc['High'])}** | "
                f"{delta_cell(go['Medium'], gc['Medium'])} | "
                f"{delta_cell(go['Low'], gc['Low'])} |"
            )
            out.append(
                f"| osv before (`{old_tag}`) | {oo['Critical']} | {oo['High']} | "
                f"{oo['Medium']} | {oo['Low']} |"
            )
            out.append(
                f"| osv after (`{new_tag}`) | {oc['Critical']} | {oc['High']} | "
                f"{oc['Medium']} | {oc['Low']} |"
            )
            out.append(
                f"| osv delta | **{delta_cell(oo['Critical'], oc['Critical'])}** | "
                f"**{delta_cell(oo['High'], oc['High'])}** | "
                f"{delta_cell(oo['Medium'], oc['Medium'])} | "
                f"{delta_cell(oo['Low'], oc['Low'])} |"
            )
            out.append("")

            render_detail(
                out, grype, "grype",
                ["Package", "Installed", "Vulnerability", "Severity", "Type"],
            )
            render_detail(
                out, osv, "osv-scanner",
                ["Package", "Installed", "Vulnerability", "Severity", "Source"],
            )
        else:
            out.append(f"### `{new}` — {badge} _(no baseline)_")
            out.append(f"<sub>{meta['file']}</sub>\n")
            out.append(
                "_No prior version to compare against. Absolute threshold applied "
                "(fail on Critical)._\n"
            )
            gc, oc = grype["counts"], osv["counts"]
            out.append("| Tool | Critical | High | Medium | Low |")
            out.append("|------|----------|------|--------|-----|")
            out.append(
                f"| grype | {gc['Critical']} | {gc['High']} | {gc['Medium']} | {gc['Low']} |"
            )
            out.append(
                f"| osv | {oc['Critical']} | {oc['High']} | {oc['Medium']} | {oc['Low']} |"
            )
            out.append("")

        out.append("---\n")

    if overall:
        out.append("**Result: ✅ All image scans passed.**")
    elif missing:
        out.append(
            f"**Result: ❌ {len(missing)} of {len(expected)} image scan(s) did not "
            "complete — merge blocked.**"
        )
    else:
        out.append(
            "**Result: ❌ One or more images introduced new vulnerabilities — "
            "merge blocked.**"
        )

    print("\n".join(out))
    return 0


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)

    a = sub.add_parser("analyze")
    a.add_argument("--dir", required=True)
    a.add_argument("--new", required=True)
    a.add_argument("--old", default="")
    a.add_argument("--file", default="")
    a.set_defaults(func=analyze)

    o = sub.add_parser("osv-check")
    o.add_argument("--file", required=True)
    o.add_argument("--exit-code", type=int, required=True)
    o.set_defaults(func=osv_check)

    c = sub.add_parser("comment")
    c.add_argument("--artifacts", default=".")
    c.add_argument(
        "--matrix", default="",
        help="the detect-images matrix JSON; a listed image with no meta.json "
             "is reported as a failed scan",
    )
    c.set_defaults(func=comment)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
