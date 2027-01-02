import argparse
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "scan_report", Path(__file__).resolve().parent / "scan-report.py"
)
scan_report = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(scan_report)

BORDER = "+---------+----------------------------+------+---------+---------------+"
HEADER = "| PACKAGE | VULNERABILITY ID           | CVSS | CURRENT VERSION | FIXED VERSION |"


def annotation(source, rows, header=HEADER):
    """One gh-annotations line as osv-scanner writes it (escaped, single line)."""
    table = "\n".join([BORDER, header, BORDER, *rows, BORDER])
    data = f"{source}\n{table}".replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    return f"::error file={source},line=1::{data}\n"


DPKG = annotation("../../../../var/lib/dpkg/status", [
    "| glibc   | https://osv.dev/USN-9730-1              | 7.8  | 2.39-0ubuntu8.12 |               |",
    "|         | https://osv.dev/UBUNTU-CVE-2026-100290  |      |                  |               |",
    "|         | https://osv.dev/UBUNTU-CVE-2026-136270  |      |                  |               |",
    "| glibc   | https://osv.dev/UBUNTU-CVE-2026-146838  |      | 2.39-0ubuntu8.12 |               |",
    "| perl    | https://osv.dev/UBUNTU-CVE-2026-148636  | 9.1  | 5.38.2-3.2ubuntu0.7 | 100%       |",
])
GOBIN = annotation("../../../../app/Tdarr_Node/Tdarr_Node", [
    "| stdlib  | https://osv.dev/GO-2026-4864            | 5.3  | 1.25.8  | 1.25.9        |",
    "|         |                                         |      |         | 1.26.2        |",
    "| pyjwt   | https://osv.dev/GHSA-752w-5fwx-jx9f     | 7.5  | 2.7.0   | 2.12.0        |",
    "|         | https://osv.dev/CVE-2026-32597          |      |         |               |",
])
LOG = (
    'Scanning local image tarball "/work/x/tmp/new.tar"\n'
    "Starting filesystem walk for root: \n"
    "Filtered 1 non container relevant package/s from the scan.\n"
)


def grype(*rows):
    """grype JSON for (id, severity, package, version, type, path) rows."""
    return json.dumps({"matches": [{
        "vulnerability": {"id": vid, "severity": severity},
        "artifact": {"name": package, "version": version, "type": kind, "locations": [
            {"path": path, "annotations": {"evidence": "primary"}},
            {"path": "/usr/share/doc/copyright", "annotations": {"evidence": "supporting"}}]},
    } for vid, severity, package, version, kind, path in rows]})


def write(directory, name, text):
    path = Path(directory) / name
    path.write_text(text)
    return str(path)


class ParseOsvTest(unittest.TestCase):
    def test_reads_rows_groups_and_scores(self):
        with tempfile.TemporaryDirectory() as d:
            findings = scan_report.parse_osv(write(d, "osv.gha", LOG + DPKG + GOBIN))
        rows = [f.as_row() for f in findings]
        self.assertEqual(rows, [
            ["glibc", "2.39-0ubuntu8.12", "USN-9730-1", "High", "/var/lib/dpkg/status"],
            ["glibc", "2.39-0ubuntu8.12", "UBUNTU-CVE-2026-146838", "Unknown", "/var/lib/dpkg/status"],
            ["perl", "5.38.2-3.2ubuntu0.7", "UBUNTU-CVE-2026-148636", "Critical", "/var/lib/dpkg/status"],
            ["stdlib", "1.25.8", "GO-2026-4864", "Medium", "/app/Tdarr_Node/Tdarr_Node"],
            ["pyjwt", "2.7.0", "CVE-2026-32597", "High", "/app/Tdarr_Node/Tdarr_Node"],
        ])

    def test_missing_or_empty_file_is_no_findings(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(scan_report.parse_osv(str(Path(d) / "absent.gha")), [])
            self.assertEqual(scan_report.parse_osv(write(d, "osv.gha", "")), [])

    def test_unknown_table_header_fails_loudly(self):
        changed = "| PACKAGE | VULNERABILITY ID | SEVERITY | CURRENT VERSION | FIXED VERSION |"
        with tempfile.TemporaryDirectory() as d:
            path = write(d, "osv.gha", annotation("/x", [], header=changed))
            with self.assertRaises(scan_report.OsvFormatError):
                scan_report.parse_osv(path)

    def test_deprecation_table_is_skipped(self):
        table = annotation("/x", ["| left-pad | 1.0.0 | true |"],
                           header="| PACKAGE | CURRENT VERSION | DEPRECATED |")
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(scan_report.parse_osv(write(d, "osv.gha", table)), [])


class OsvCheckTest(unittest.TestCase):
    def check(self, text, exit_code):
        with tempfile.TemporaryDirectory() as d:
            args = argparse.Namespace(file=write(d, "osv.gha", text), exit_code=exit_code)
            with contextlib.redirect_stdout(io.StringIO()):
                return scan_report.osv_check(args)

    def test_clean_and_vulnerable_runs_pass(self):
        self.assertEqual(self.check(LOG, 0), 0)
        self.assertEqual(self.check(LOG + DPKG, 1), 0)

    def test_scanner_error_fails(self):
        self.assertEqual(self.check(LOG, 127), 1)
        self.assertEqual(self.check(LOG, 255), 1)

    def test_vulnerabilities_reported_but_nothing_parsed_fails(self):
        self.assertEqual(self.check(LOG, 1), 1)

    def test_unparseable_output_fails(self):
        self.assertEqual(self.check(annotation("/x", [], header="| A | B |"), 1), 1)


class AnalyzeTest(unittest.TestCase):
    def test_new_high_in_osv_is_a_regression(self):
        with tempfile.TemporaryDirectory() as d:
            write(d, "osv-old.gha", GOBIN)
            write(d, "osv.gha", GOBIN + DPKG)
            write(d, "grype.json", grype())
            write(d, "grype-old.json", grype())
            args = argparse.Namespace(dir=d, new="img:2", old="img:1", file="f.yml")
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(scan_report.analyze(args), 1)
            osv = json.loads((Path(d) / "meta.json").read_text())["tools"]["osv"]
        self.assertTrue(osv["regressed"])
        self.assertEqual(osv["counts"]["Critical"], 1)
        self.assertEqual([r[2] for r in osv["introduced"]],
                         ["UBUNTU-CVE-2026-148636", "USN-9730-1", "UBUNTU-CVE-2026-146838"])


PEBBLE = "/usr/bin/pebble"
STDLIB = ("GO-2026-7051", "High", "stdlib", "go1.27.3", "go-module", PEBBLE)
STDLIB_NEW = ("GO-2026-7051", "High", "stdlib", "go1.27.4", "go-module", PEBBLE)
XNET = ("GO-2026-7051", "High", "golang.org/x/net", "v0.62.0", "go-module", PEBBLE)


def osv_perl(*rows):
    return annotation("../../../var/lib/dpkg/status", [f"| {r} | |" for r in rows])


def gate(new, old=(), osv_new="", osv_old="", baseline="img:1", skip=()):
    """Run the gate on fixture findings; returns (exit code, meta or None)."""
    with tempfile.TemporaryDirectory() as d:
        for name, text in {"grype.json": grype(*new), "grype-old.json": grype(*old),
                           "osv.gha": osv_new, "osv-old.gha": osv_old}.items():
            if name not in skip:
                write(d, name, text)
        args = argparse.Namespace(dir=d, new="img:2", old=baseline, file="f.yml")
        with contextlib.redirect_stdout(io.StringIO()):
            rc = scan_report.analyze(args)
        meta = Path(d) / "meta.json"
        return rc, json.loads(meta.read_text())["tools"] if meta.exists() else None


class KnownFindingsTest(unittest.TestCase):
    """Findings the running image already has do not block."""

    def test_pr_295_plex(self):
        rc, tools = gate(
            [STDLIB_NEW, XNET], [STDLIB],
            osv_perl("perl | https://osv.dev/USN-9884-1 | 9.8 | 5.40.1-7ubuntu0.6"),
            osv_perl("perl | https://osv.dev/USN-9806-1 | 9.8 | 5.40.1-7ubuntu0.5",
                     " | https://osv.dev/USN-9884-1 | | "))
        self.assertEqual(rc, 0)
        self.assertEqual([r[0] for r in tools["grype"]["copies"]], ["golang.org/x/net"])
        self.assertEqual(tools["osv"]["introduced"], [])

    def test_unchanged_unknown_severity(self):
        row = ("CVE-1", "Unknown", "curl", "8.1", "deb", "")
        self.assertEqual(gate([row], [row])[0], 0)

    def test_known_advisory_that_lost_its_score(self):
        for before in ("Low", "Medium", "High", "Critical"):
            with self.subTest(before=before):
                self.assertEqual(gate([("CVE-1", "Unknown", "a", "1", "deb", "")],
                                      [("CVE-1", before, "a", "1", "deb", "")])[0], 0)

    def test_pr_409_plex(self):
        row = "openssl | https://osv.dev/UBUNTU-CVE-2026-107495 | {} | 3.5.5-1ubuntu3.8"
        rc, tools = gate([], osv_new=osv_perl(*[row.format("")] * 3),
                         osv_old=osv_perl(*[row.format("5.9")] * 3))
        self.assertEqual(rc, 0)
        self.assertEqual(tools["osv"]["introduced"], [])

    def test_version_in_the_path(self):
        old = ("CVE-1", "High", "foo", "1.2.3", "python", "/usr/lib/python3.13/foo-1.2.3.dist-info")
        new = ("CVE-1", "High", "foo", "1.3.0", "python", "/usr/lib/python3.14/foo-1.3.0.dist-info")
        self.assertEqual(gate([new], [old])[0], 0)

    def test_package_version_inside_another_version(self):
        path = "/usr/share/mc-image-helper-{}/lib/bcprov-jdk18on-1.84.jar"
        old, new = (("CVE-1", "High", "bcprov-jdk18on", "1.84", "java-archive", path.format(v))
                    for v in ("1.84.0", "1.82.0"))
        self.assertEqual(gate([new], [old])[0], 0)
        self.assertEqual(gate([old], [new])[0], 0)

    def test_new_medium_low_and_negligible(self):
        self.assertEqual(gate([(f"CVE-{s}", s, "a", "1", "deb", "")
                               for s in ("Medium", "Low", "Negligible")])[0], 0)


class StillBlocksTest(unittest.TestCase):
    def blocks(self, *args, **kwargs):
        rc, tools = gate(*args, **kwargs)
        self.assertEqual(rc, 1)
        return tools

    def test_new_advisory_even_when_more_are_fixed(self):
        old = [(f"CVE-{n}", "Critical", "a", "1", "deb", "") for n in range(5)]
        self.blocks([("CVE-9", "High", "a", "2", "deb", "")], old)

    def test_known_advisory_in_another_package(self):
        self.blocks([("CVE-1", "High", "passwd", "1", "deb", "")],
                    [("CVE-1", "High", "login.defs", "1", "deb", "")])

    def test_known_advisory_in_another_binary(self):
        self.blocks([(*STDLIB_NEW[:5], "/usr/bin/other")], [STDLIB])

    def test_go_copy_in_another_binary(self):
        self.blocks([STDLIB_NEW, (*XNET[:5], "/usr/bin/other")], [STDLIB])

    def test_go_module_that_is_no_stdlib_copy(self):
        self.blocks([STDLIB_NEW, ("GO-2026-7051", "High", "example.com/x", "v1", "go-module", PEBBLE)],
                    [STDLIB])

    def test_new_finding_with_package_version_inside_another_version(self):
        path = "/usr/share/{}-{}/lib/bcprov-jdk18on-1.84.jar"
        old = ("CVE-1", "High", "bcprov-jdk18on", "1.84", "java-archive",
               path.format("mc-image-helper", "1.84.0"))
        for vid, folder in (("CVE-2", "mc-image-helper"), ("CVE-1", "other-tool")):
            with self.subTest(vid=vid, folder=folder):
                new = (vid, *old[1:5], path.format(folder, "1.82.0"))
                self.blocks([new], [old])
                self.blocks([old, new], [old])

    def test_second_copy_in_the_same_place(self):
        self.blocks([STDLIB_NEW, STDLIB_NEW], [STDLIB])

    def test_severity_rise(self):
        for before, after in (("Medium", "High"), ("High", "Critical"), ("Unknown", "High"),
                              ("Medium", "Unknown"), ("High", "Unknown")):
            with self.subTest(before=before, after=after):
                self.blocks([("CVE-1", after, "a", "2", "deb", "")],
                            [("CVE-1", before, "a", "1", "deb", "")])

    def test_severity_rise_in_the_same_version(self):
        for before, after in (("Medium", "High"), ("High", "Critical"), ("Unknown", "High")):
            with self.subTest(before=before, after=after):
                self.blocks([("CVE-1", after, "a", "1", "deb", "")],
                            [("CVE-1", before, "a", "1", "deb", "")])

    def test_unknown_severity_that_differs_from_the_baseline(self):
        old = ("CVE-1", "Medium", "a", "1", "deb", "")
        for case, new in (("advisory", ("CVE-2", "Unknown", "a", "1", "deb", "")),
                          ("package", ("CVE-1", "Unknown", "b", "1", "deb", "")),
                          ("version", ("CVE-1", "Unknown", "a", "2", "deb", ""))):
            with self.subTest(case=case):
                self.blocks([new], [old])

    def test_unknown_severity_in_another_go_module_of_the_same_version(self):
        net, crypto = (("GO-1", severity, f"golang.org/x/{name}", "v0.62.0", "go-module", PEBBLE)
                       for name, severity in (("net", "Medium"), ("crypto", "Unknown")))
        self.blocks([crypto], [net])

    def test_second_unknown_copy_of_a_scored_finding(self):
        new = ("CVE-1", "Unknown", "a", "1", "deb", "")
        self.blocks([new, new], [("CVE-1", "Medium", "a", "1", "deb", "")])

    def test_new_unknown_severity(self):
        self.blocks([("CVE-1", "Unknown", "a", "1", "deb", "")])
        self.blocks([], osv_new=osv_perl("perl | https://osv.dev/USN-1 | | 1"))

    def test_osv_group_with_one_new_id(self):
        self.blocks([], osv_new=osv_perl("perl | https://osv.dev/USN-1 | 9.8 | 2",
                                         " | https://osv.dev/USN-2 | | "),
                    osv_old=osv_perl("perl | https://osv.dev/USN-1 | 9.8 | 1"))

    def test_failed_baseline_scan(self):
        tools = self.blocks([STDLIB_NEW], [STDLIB], skip=("grype-old.json",))
        self.assertTrue(tools["grype"]["baseline_failed"])
        row = osv_perl("perl | https://osv.dev/USN-1 | 7.0 | 1")
        tools = self.blocks([], osv_new=row, osv_old=row, skip=("osv-old.gha",))
        self.assertTrue(tools["osv"]["baseline_failed"])

    def test_brand_new_image_with_a_critical(self):
        self.blocks([("CVE-1", "Critical", "a", "1", "deb", "")], baseline="")

    def test_missing_result_for_the_new_image(self):
        for name in ("grype.json", "osv.gha"):
            self.assertEqual(gate([], skip=(name,))[0], 1)


def step_script(name):
    """The `run: |` script of a workflow step, dedented."""
    lines = (Path(__file__).parents[2] / ".gitea/workflows/image-scan.yml").read_text().split("\n")
    at = lines.index(f"      - name: {name}")
    at = next(i for i in range(at, len(lines)) if lines[i] == "        run: |") + 1
    end = next((i for i in range(at, len(lines))
                if lines[i].strip() and not lines[i].startswith(" " * 10)), len(lines))
    return "\n".join(line[10:] for line in lines[at:end])


class WorkflowExitCodeTest(unittest.TestCase):
    """The steps as written, in the runner's shell (`bash -e`, no pipefail)."""

    def run_step(self, script, **env):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "scan-x").mkdir()
            (Path(d) / ".github").symlink_to(Path(__file__).parents[1])
            for name, text in env.pop("files", {}).items():
                write(d, f"scan-x/{name}", text)
            return subprocess.run(["bash", "-e", "-c", script], cwd=d, capture_output=True,
                                  text=True, env={**os.environ, **env})

    def analyze(self, new):
        return self.run_step(
            step_script("Analyze delta"), SAFE="x", NEW_IMAGE="img:2", OLD_IMAGE="img:1",
            MANIFEST="f.yml", files={"grype.json": grype(*new), "grype-old.json": grype(STDLIB),
                                     "osv.gha": "", "osv-old.gha": ""})

    def test_analyze_step(self):
        self.assertEqual(self.analyze([STDLIB_NEW]).returncode, 0)
        result = self.analyze([("CVE-9", "High", "a", "2", "deb", "")])
        self.assertEqual(result.returncode, 1)
        self.assertIn("REGRESSION", result.stdout)

    def test_gate_step(self):
        for detect, scan, rc in (("success", "success", 0), ("success", "skipped", 0),
                                 ("failure", "skipped", 1), ("success", "failure", 1),
                                 ("success", "cancelled", 1)):
            script = step_script("Gate check")
            script = script.replace("${{ needs.detect-images.result }}", detect)
            script = script.replace("${{ needs.scan.result }}", scan)
            self.assertNotIn("${{", script)
            with self.subTest(detect=detect, scan=scan):
                self.assertEqual(self.run_step(script).returncode, rc)


class CommentTest(unittest.TestCase):
    MATRIX = json.dumps({"include": [
        {"new": "ghcr.io/a/tdarr:3.12.00", "old": "ghcr.io/a/tdarr:3.11.00", "file": "f.yml"},
        {"new": "ghcr.io/a/tdarr_node:3.12.00", "old": "ghcr.io/a/tdarr_node:3.11.00", "file": "f.yml"},
    ]})

    def render(self, artifacts, matrix):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            scan_report.comment(argparse.Namespace(artifacts=artifacts, matrix=matrix))
        return out.getvalue()

    def test_scan_jobs_that_died_are_reported_as_failed(self):
        with tempfile.TemporaryDirectory() as d:
            text = self.render(d, self.MATRIX)
        self.assertNotIn("No container image changes", text)
        self.assertIn("`ghcr.io/a/tdarr:3.12.00` — ❌ Scan failed", text)
        self.assertIn("`ghcr.io/a/tdarr_node:3.12.00` — ❌ Scan failed", text)
        self.assertIn("2 of 2 image scan(s) did not complete", text)

    def test_one_missing_result_fails_the_verdict(self):
        tools = {"counts": dict.fromkeys(("Critical", "High", "Medium", "Low", "Unknown"), 0)}
        tools["old_counts"] = tools["counts"]
        tools.update(introduced=[], fixed=[], regressed=False)
        meta = {
            "new_image": "ghcr.io/a/tdarr:3.12.00", "old_image": "ghcr.io/a/tdarr:3.11.00",
            "file": "f.yml", "has_baseline": True, "is_major_bump": False, "passed": True,
            "tools": {"grype": tools, "osv": tools},
        }
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "scan-a").mkdir()
            (Path(d) / "scan-a" / "meta.json").write_text(json.dumps(meta))
            text = self.render(d, self.MATRIX)
        self.assertIn("`ghcr.io/a/tdarr_node:3.12.00` — ❌ Scan failed", text)
        self.assertNotIn("`ghcr.io/a/tdarr:3.12.00` — ❌ Scan failed", text)
        self.assertIn("1 of 2 image scan(s) did not complete", text)
        self.assertNotIn("All image scans passed", text)

    def test_no_images_still_says_no_changes(self):
        with tempfile.TemporaryDirectory() as d:
            text = self.render(d, json.dumps({"include": []}))
        self.assertIn("No container image changes detected", text)


if __name__ == "__main__":
    unittest.main()
