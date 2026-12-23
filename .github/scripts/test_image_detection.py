import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import image_evidence

extractor = image_evidence.load_extractor()

RELEASE = "kind: HelmRelease\nmetadata:\n  name: app\nspec:\n  values:\n"
COMMENT = "      # a long comment\n" * 12


def refs(text, image=""):
    return [ref for ref, _ in extractor.extract(text, image)]


def missed(text, found=None):
    found = extractor.extract(text) if found is None else found
    return [(rule, what) for rule, _, what in image_evidence.missed(text, found)]


class ExtractTest(unittest.TestCase):
    def test_forms(self):
        self.assertEqual(refs("image: a/b:1\n- image: 'c:2'\n"), ["a/b:1", "c:2"])
        self.assertEqual(refs("image:\n  repository: a/b\n" + COMMENT + '  tag: "1"\n'), ["a/b:1"])
        self.assertEqual(refs("image:\n  registry: r.io\n  repository: a/b\n  tag: v1\n"), ["r.io/a/b:v1"])

    def test_tag_only_chart(self):
        self.assertEqual(refs("image:\n  tag: v1\n"), [])
        self.assertEqual(refs("image:\n  tag: v1\n", "r.io/a:{tag}-rootless"), ["r.io/a:v1-rootless"])

    def test_same_repository_with_two_tags(self):
        self.assertEqual(extractor.pair(["a:1", "a:2"], ["a:1", "a:3"]), [("a:2", "a:3")])
        self.assertEqual(extractor.pair(["a:1"], ["a:1", "b:1"]), [("", "b:1")])


class EvidenceTest(unittest.TestCase):
    def test_what_the_extractor_finds_is_not_flagged(self):
        for text in ("kind: Pod\nimage: a/b:1  # note\n",
                     RELEASE + "    image:\n      repository: a/b\n" + COMMENT + "      tag: 1\n",
                     RELEASE + "    image: &i\n      repository: a/b\n      tag: 1\n    c:\n      image: *i\n"):
            self.assertEqual(missed(text), [])

    def test_image_the_extractor_misses(self):
        for text, rule in (
            ("image:\n  a/b:1\n", "image"),
            ("image: ${REPO}:1\n", "image"),
            ("image: nginx\n", "image"),
            ("env:\n  - name: SIDECAR\n    value: quay.io/a/b:v1\n", "reference"),
            ("args: [--sidecar-image=alpine:3.2]\n", "image"),
            ('{"image":"a/b:1"}\n', "image"),
            ("image: {repository: a/b, tag: v1}\n", "tag"),
            ("image:\n  tag: v1\n", "tag"),
            ("image:\n  repository: a/b\n", "repository"),
            ("images:\n  - name: x\n    newTag: v1\n", "tag"),
            ("x: a/b@sha256:" + "0" * 64 + "\n", "reference"),
            ("kind: Deployment\nmetadata:\n  name: x\n", "no-image"),
            (RELEASE + "    replicas: 1\n", "no-image"),
        ):
            with self.subTest(text=text):
                self.assertIn(rule, [r for r, _ in missed(text)])

    def test_a_broken_extractor_cannot_hide_an_image(self):
        # The bug fixed in PR 304: a tag below a long comment was not found.
        text = RELEASE + "    image:\n      repository: a/b\n" + COMMENT + '      tag: "1.2"\n'
        self.assertEqual(missed(text, found=[]), [("tag", "1.2"), ("repository", "a/b")])

    def test_second_image_beside_a_found_one(self):
        text = "kind: Pod\nimage: a/b:1\nother:\n  tag: v1\n"
        self.assertEqual(missed(text), [("tag", "v1")])

    def test_not_images(self):
        for text in ("# image: a/b:1\n", "imagePullPolicy: Always\n", "url: https://a.io/b:80/c\n",
                     "kind: OCIRepository\nspec:\n  ref:\n    tag: 0.1.0\n",
                     "RESTIC_REPOSITORY: AgA5\n", "image: {}\n", 'image: ""\n'):
            with self.subTest(text=text):
                self.assertEqual(missed(text), [])


class AllowlistTest(unittest.TestCase):
    CHART = RELEASE + "    replicas: 1\n"

    def check(self, text, *allow):
        return image_evidence.check("f.yml", text, extractor.extract(text), list(allow))

    def entry(self, rule="no-image", **extra):
        return {"file": "f.yml", "rule": rule, "reason": "r", **extra}

    def test_error_names_the_file_and_the_ways_out(self):
        [(path, _, message)] = self.check(self.CHART)
        self.assertEqual(path, "f.yml")
        for text in ("Fix:", "[[allow]]", image_evidence.CONFIG, "HelmRelease/app"):
            self.assertIn(text, message)

    def test_entry_allows_only_its_own_rule_and_count(self):
        self.assertEqual(self.check(self.CHART, self.entry()), [])
        self.assertTrue(self.check(self.CHART, {**self.entry(), "file": "other.yml"}))
        tag = RELEASE + "    image:\n      tag: v1\n"
        self.assertEqual(self.check(tag, self.entry("tag")), [])
        self.assertTrue(self.check(tag, self.entry()))
        self.assertTrue(self.check(tag + "    b:\n      tag: v2\n", self.entry("tag")))

    def test_stale_entry_fails(self):
        self.assertTrue(self.check("kind: Pod\nimage: a:1\n", self.entry()))

    def test_reason_is_required(self):
        with self.assertRaises(ValueError):
            image_evidence.validate({"allow": [{"file": "f", "rule": "tag", "reason": " "}]})


class RepositoryTest(unittest.TestCase):
    def test_every_manifest_in_the_repository_passes(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), mock.patch.object(sys, "argv", ["x", "--all"]), \
                contextlib.chdir(image_evidence.HERE.parents[1]):
            code = image_evidence.main()
        self.assertEqual(code, 0, out.getvalue())

    def test_exit_code_on_a_real_diff(self):
        script = image_evidence.HERE / "image_evidence.py"
        with tempfile.TemporaryDirectory() as d:
            def git(*args):
                subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com",
                                "-c", "commit.gpgsign=false", *args], cwd=d, check=True,
                               capture_output=True, env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull})

            def commit(text):
                (Path(d) / "kubernetes" / "a.yml").write_text(text)
                git("add", "-A")
                git("commit", "-qm", "x")

            def run():
                return subprocess.run([sys.executable, script, "--base", "HEAD~1"], cwd=d,
                                      capture_output=True, text=True)
            git("init", "-q")
            (Path(d) / "kubernetes").mkdir()
            commit("kind: Pod\nimage: a/b:1\n")
            commit("kind: Pod\nimage: a/b:2\n")
            self.assertEqual(run().returncode, 0)
            commit("kind: Pod\nimage:\n  a/b:3\n")
            result = run()
            self.assertEqual(result.returncode, 1)
            self.assertIn("::error file=kubernetes/a.yml,line=3::", result.stdout)


if __name__ == "__main__":
    unittest.main()
