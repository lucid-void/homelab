#!/usr/bin/env python3
"""Normalise grype + osv-scanner output, compute the CVE delta, render the PR comment.

Three subcommands:

    analyze    -- one image pair. Reads the raw scanner output from a scan
                  directory, writes meta.json, exits non-zero if the gate fails.
    osv-check  -- checks one osv-scanner run: its exit code and that its output
                  parses.
    comment    -- all image pairs. Reads every meta.json and renders the
                  markdown posted to the PR.

Gate: when a baseline exists, fail only if the NET Critical or High count
increases. An upgrade that introduces some CVEs while fixing more is a net
improvement and passes -- the introduced ones are still listed in the comment.
With no baseline (a brand-new image) there is nothing to compare against, so an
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

# Standard CVSS v3.1 qualitative severity ranges.
CVSS_BANDS = [(9.0, "Critical"), (7.0, "High"), (4.0, "Medium"), (0.0, "Low")]

GATING = ("Critical", "High")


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

    __slots__ = ("vid", "package", "version", "severity", "ecosystem")

    def __init__(self, vid, package, version, severity, ecosystem):
        self.vid = vid
        self.package = package
        self.version = version
        self.severity = severity
        self.ecosystem = ecosystem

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
        findings.append(
            Finding(
                vuln.get("id", "?"),
                artifact.get("name", "?"),
                artifact.get("version", "?"),
                (vuln.get("severity") or "Unknown").capitalize(),
                artifact.get("type", "?"),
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
                    current = Finding("?", package, version, band(score), source)
                    findings.append(current)
                elif current is None:
                    raise OsvFormatError(f"continuation row before any package: {cells}")
                elif vid:  # a multi-line FIXED VERSION cell leaves the ID blank
                    ids.append(vid)
                current.vid = _preferred_id(ids)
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


def delta(old, new):
    """Introduced / fixed detail rows, keyed on gating-severity vulnerability ID."""
    old_ids = {f.vid for f in old if f.severity in GATING}
    new_ids = {f.vid for f in new if f.severity in GATING}

    def rows(findings, ids):
        seen, out = set(), []
        for finding in findings:
            if finding.severity in GATING and finding.vid in ids and finding.vid not in seen:
                seen.add(finding.vid)
                out.append(finding.as_row())
        return sorted(out, key=lambda r: (r[3] != "Critical", r[2]))

    return rows(new, new_ids - old_ids), rows(old, old_ids - new_ids)


def analyze(args):
    scan_dir = args.dir
    has_baseline = bool(args.old)

    tools = {}
    failed = False

    for name, parser, new_file, old_file in (
        ("grype", parse_grype, "grype.json", "grype-old.json"),
        ("osv", parse_osv, "osv.gha", "osv-old.gha"),
    ):
        new = parser(os.path.join(scan_dir, new_file))
        old = parser(os.path.join(scan_dir, old_file)) if has_baseline else []
        new_counts, old_counts = counts(new), counts(old)
        introduced, fixed = delta(old, new) if has_baseline else ([], [])

        if has_baseline:
            regressed = any(new_counts[s] > old_counts[s] for s in GATING)
        else:
            regressed = new_counts["Critical"] > 0
        failed = failed or regressed

        tools[name] = {
            "counts": new_counts,
            "old_counts": old_counts,
            "introduced": introduced,
            "fixed": fixed,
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
            f"{'  REGRESSION' if tool['regressed'] else ''}"
        )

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
        return f"+{diff} ❌"
    if diff < 0:
        return f"{diff} ✅"
    return "0"


def render_table(out, rows, header):
    out.append(f"| {' | '.join(header)} |")
    out.append("|" + "|".join("---" for _ in header) + "|")
    for pkg, ver, vid, sev, eco in rows:
        out.append(f"| `{pkg}` | {ver} | {vid} | **{sev}** | {eco} |")


def render_detail(out, tool, label, columns):
    introduced, fixed = tool["introduced"], tool["fixed"]
    if introduced:
        icon = "❌" if tool["regressed"] else "⚠️"
        out.append("<details>")
        out.append(
            f"<summary>{label} — {icon} {len(introduced)} new Critical/High CVE(s) "
            f"introduced</summary>\n"
        )
        render_table(out, introduced, columns)
        out.append("\n</details>\n")
    else:
        out.append(f"**{label}:** no new Critical/High CVEs introduced. ✅\n")

    if fixed:
        out.append("<details>")
        out.append(
            f"<summary>{label} — ✅ {len(fixed)} Critical/High CVE(s) fixed by this "
            f"upgrade</summary>\n"
        )
        render_table(out, fixed, [columns[0], "Was"] + columns[2:])
        out.append("\n</details>\n")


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
                "_No prior version to compare against (new image, or the previous tag "
                "could not be pulled). Absolute threshold applied (fail on Critical)._\n"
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
