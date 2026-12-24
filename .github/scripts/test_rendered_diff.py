import contextlib
import copy
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import rendered_diff as rd  # noqa: E402

DUMMY = "dummy-S3cret-value"
DUMMY_B64 = "ZHVtbXktUzNjcmV0LXZhbHVl"


def secret(value=DUMMY, encoded=DUMMY_B64):
    return {
        "apiVersion": "v1", "kind": "Secret",
        "metadata": {"name": "s", "namespace": "ns", "annotations": {"last-applied": value}},
        "data": {"a": encoded}, "stringData": {"b": value},
    }


def fake_dump(objects):
    return [json.dumps(o, indent=1, sort_keys=True) for o in objects]


def render(changes, status=rd.CHANGED, **kwargs):
    with mock.patch.object(rd, "dump_yaml", fake_dump):
        return rd.comment([rd.result("HelmRelease ns/app", status, "summary", ["note"], changes)], **kwargs)


class HidingTest(unittest.TestCase):
    def assertHidden(self, text):
        self.assertNotIn(DUMMY, text)
        self.assertNotIn(DUMMY_B64, text)

    def test_secret_data_and_string_data_never_reach_the_comment(self):
        for before, after in (({}, secret()), (secret(), {}), (secret("old", "b2xk"), secret())):
            changes = rd.compare(rd.index([before] if before else []), rd.index([after] if after else []))
            self.assertEqual(len(changes), 1)
            self.assertHidden(json.dumps(changes))
            self.assertHidden(render(changes))

    def test_a_change_inside_a_secret_is_still_reported(self):
        changes = rd.compare(rd.index([secret("old", "b2xk")]), rd.index([secret()]))
        self.assertIn("hidden values changed", render(changes))

    def test_sealed_secret_data_is_hidden(self):
        sealed = {"kind": "SealedSecret", "metadata": {"name": "s"},
                  "spec": {"encryptedData": {"k": DUMMY}, "template": {"data": {"k": DUMMY}}}}
        self.assertHidden(json.dumps(rd.redact(sealed, [])))

    def test_secret_nested_in_another_object_is_hidden(self):
        self.assertHidden(json.dumps(rd.redact({"kind": "Wrapper", "spec": {"manifests": [secret()]}}, [])))

    def test_credentials_in_env_config_and_arguments_are_hidden(self):
        for node in (
            {"env": [{"name": "GOTIFY_TOKEN", "value": DUMMY}]},
            {"data": {"adminPassword": DUMMY}},
            {"data": {"app.ini": f"[db]\nPASSWD = {DUMMY}\n"}},
            {"data": {"app.yaml": f"api_key: \"{DUMMY}\"\n"}},
            {"args": [f"--client-secret={DUMMY}"]},
            {"url": f"postgres://user:{DUMMY}@db/app"},
            {"data": {"k": f"-----BEGIN RSA PRIVATE KEY-----\n{DUMMY}\n-----END RSA PRIVATE KEY-----"}},
        ):
            self.assertHidden(json.dumps(rd.redact(node, [])))

    def test_references_to_secrets_stay_readable(self):
        node = {"env": [{"name": "GOTIFY_TOKEN", "valueFrom": {"secretKeyRef": {"name": "falco", "key": "GOTIFY_TOKEN"}}}],
                "secretName": "tls", "automountServiceAccountToken": False}
        self.assertEqual(rd.redact(node, []), node)

    def test_tool_errors_do_not_quote_the_content(self):
        for stderr in (f"YAML parse error on app/templates/secret.yaml: could not find {DUMMY}", DUMMY):
            self.assertHidden(rd.explain("helm template", stderr))
        self.assertIn("app/templates/secret.yaml", rd.explain("helm template", "YAML parse error on app/templates/secret.yaml"))

    def test_a_crash_does_not_print_or_write_its_message(self):
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(out), contextlib.redirect_stderr(out), \
                mock.patch.object(rd, "git", return_value=b"abc"), \
                mock.patch.object(rd, "diff", side_effect=ValueError(DUMMY)):
            file = Path(tmp, "c.md")
            self.assertEqual(rd.main(["--base", "x", "--out", str(file)]), 0)
            body = file.read_text()
        self.assertHidden(body + out.getvalue())
        self.assertIn("could not render", body)


class CompareTest(unittest.TestCase):
    def test_paths_name_the_highest_level_that_differs(self):
        paths = rd.changed_paths({"a": {"b": 1}}, {"a": {"b": 1, "extraEnv": [{"name": "X"}]}})
        self.assertEqual(rd.format_paths(paths), ["a.extraEnv (added)"])

    def test_chart_version_labels_are_not_a_change(self):
        objects = [{"kind": "Service", "metadata": {"name": "x", "labels": {"helm.sh/chart": v, "a": "b"}}} for v in ("1", "2")]
        self.assertEqual(rd.compare(rd.index(objects[:1]), rd.index(objects[1:])), [])

    def test_a_new_content_hash_is_the_same_config_map(self):
        old, new = ({"kind": "ConfigMap", "metadata": {"name": f"values-{h}"}} for h in ("2456789bcd", "kmtkmtkmt2"))
        self.assertEqual(rd.index([old]).keys(), rd.index([new]).keys())

    def test_generated_values_are_masked_and_real_changes_kept(self):
        def objects(cert, image):
            return rd.index([{"kind": "Pod", "metadata": {"name": "p"}, "cert": cert, "image": image}])
        before, after = objects("r1", "v1"), objects("r2", "v2")
        first = copy.deepcopy(after)
        for side in (before, after):
            rd.mask_random(side, first, objects("r3", "v2"))
        self.assertEqual([o["cert"] for o in (*before.values(), *after.values())], [rd.RANDOM] * 2)
        self.assertEqual(len(rd.compare(before, after)), 1)


class FakeSide:
    """One HelmRelease whose chart reads only `used`."""

    def __init__(self, values, fail=False):
        self.kustomizations, self.fail = {"app": {}}, fail
        self.release = {"metadata": {"name": "app"}, "spec": {"values": values}}

    def releases(self, _):
        return {("", "app"): self.release}

    def values(self, release, _):
        return {"values": release["spec"]["values"]}, []

    def helm(self, release, *_):
        if self.fail:
            raise rd.RenderError("helm template: a template failed")
        return [{"kind": "ConfigMap", "metadata": {"name": "c"}, "used": release["spec"]["values"].get("used")}]


class ReleaseTest(unittest.TestCase):
    def diff(self, before, after):
        return rd.diff_release(("", "app"), "app", before, after, None, "1")

    def test_a_value_the_chart_ignores_gets_the_notice(self):
        item = self.diff(FakeSide({"used": 1}), FakeSide({"used": 1, "ignored": 2}))
        self.assertEqual(item["status"], rd.NO_EFFECT)
        body = rd.comment([item])
        self.assertIn("HelmRelease values changed, rendered output did not", body)
        self.assertIn("values.ignored (added)", body)

    def test_an_effective_value_is_a_plain_change(self):
        self.assertEqual(self.diff(FakeSide({"used": 1}), FakeSide({"used": 2}))["status"], rd.CHANGED)

    def test_a_failed_render_is_not_no_change(self):
        for sides in ((FakeSide({}), FakeSide({}, fail=True)), (FakeSide({}, fail=True), FakeSide({}))):
            item = self.diff(*sides)
            self.assertEqual(item["status"], rd.FAILED)
            self.assertIn("could not render", rd.comment([item]))
            self.assertNotIn("did not change", rd.comment([item]))


class CommentTest(unittest.TestCase):
    def changes(self, text, name="c"):
        return [(("ConfigMap", "ns", name), None, {"data": text}, False)]

    def test_content_cannot_close_the_code_block(self):
        fence = rd.fenced("a\n````\n<script>", "diff").splitlines()
        self.assertEqual((fence[0], fence[-1]), ("`````diff", "`````"))

    def test_names_cannot_inject_markup(self):
        body = render(self.changes("x", name="</summary><img src=x> @admin `"))
        self.assertNotIn("<img", body)
        self.assertNotIn("@admin", body)
        self.assertNotIn("`", rd.inline("a`b|c\nd")[1:-1])

    def test_other_workflows_markers_and_hidden_characters_are_defused(self):
        text = rd.clean("<!-- image-scan-result --> \u202e\x1b[31m")
        self.assertNotIn("<!--", text)
        self.assertNotIn("\u202e", text)
        self.assertNotIn("\x1b", text)

    def test_long_output_is_cut_says_so_and_keeps_the_notice(self):
        changes = [c for n in range(50) for c in self.changes("x" * 200, name=f"c{n}")]
        with mock.patch.object(rd, "dump_yaml", fake_dump):
            body = rd.comment([rd.result("HelmRelease big", rd.CHANGED, "s", [], changes),
                               rd.result("HelmRelease dead", rd.NO_EFFECT, "no effect here")], limit=5000)
        self.assertLessEqual(len(body), 5000)
        self.assertIn("not the full diff", body)
        self.assertIn("no effect here", body)
        self.assertEqual(body.count("<details>"), body.count("</details>"))


@unittest.skipUnless(shutil.which("flux") and shutil.which("yq"), "needs flux and yq")
class EndToEndTest(unittest.TestCase):
    KUSTOMIZATION = """
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {{name: {name}, namespace: flux-system}}
spec: {{interval: 1h, prune: true, path: {path}, sourceRef: {{kind: GitRepository, name: home-kubernetes}}}}
"""

    def test_plain_secret_in_a_pr(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.chdir(tmp):
            def write(path, text):
                Path(path).parent.mkdir(parents=True, exist_ok=True)
                Path(path).write_text(text)

            def commit():
                for args in (["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"]):
                    subprocess.run(["git", *args], check=True)

            subprocess.run(["git", "init", "-qb", "main"], check=True)
            write("kubernetes/flux/config/cluster.yml", self.KUSTOMIZATION.format(name="cluster", path="./kubernetes/flux"))
            write("kubernetes/flux/apps.yml", self.KUSTOMIZATION.format(name="cluster-apps", path="./kubernetes/apps"))
            write("kubernetes/apps/kustomization.yml", "resources: [./app/ks.yml]\n")
            write("kubernetes/apps/app/ks.yml", self.KUSTOMIZATION.format(name="app", path="./kubernetes/apps/app/app"))
            write("kubernetes/apps/app/app/secret.yml", json.dumps(secret("old", "b2xk")))
            commit()
            write("kubernetes/apps/app/app/secret.yml", json.dumps(secret()))
            commit()

            def run():
                script = str(Path(rd.__file__).resolve())
                done = subprocess.run([sys.executable, script, "--base", "HEAD^", "--out", "out.md"], capture_output=True,
                                      text=True, env=os.environ)
                return done, Path("out.md").read_text() + done.stdout + done.stderr

            done, everything = run()
            self.assertEqual(done.returncode, 0, "the script failed")
            self.assertIn("hidden values changed", everything)
            self.assertNotIn(DUMMY, everything)
            self.assertNotIn(DUMMY_B64, everything)

            write("kubernetes/apps/app/app/secret.yml", f"kind: Secret\nstringData: {{a: {DUMMY}\n")
            commit()
            done, everything = run()
            self.assertEqual(done.returncode, 0, "the script failed")
            self.assertIn("could not render", everything)
            self.assertNotIn(DUMMY, everything)


if __name__ == "__main__":
    unittest.main()
