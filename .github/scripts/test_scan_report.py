import argparse
import contextlib
import importlib.util
import io
import json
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


# Real shapes from osv-scanner 2.7.1: a USN group continuing on rows whose
# PACKAGE cell is empty, a group whose blank continuation row only carries a
# second fixed version, an unscored advisory, and osv-scanner's log lines.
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
            # a CVE ID in the group wins, so the row lines up with grype's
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
            args = argparse.Namespace(dir=d, new="img:2", old="img:1", file="f.yml")
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(scan_report.analyze(args), 1)
            osv = json.loads((Path(d) / "meta.json").read_text())["tools"]["osv"]
        self.assertTrue(osv["regressed"])
        self.assertEqual(osv["counts"]["Critical"], 1)
        self.assertEqual([r[2] for r in osv["introduced"]],
                         ["UBUNTU-CVE-2026-148636", "USN-9730-1"])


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
