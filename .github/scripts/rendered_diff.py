#!/usr/bin/env python3
"""Render what a PR touches before and after it, and write the diff as a PR comment.

    rendered_diff.py --base origin/main --head HEAD --out comment.md

Each side is exported from git, built with `flux build kustomization --dry-run`,
and every HelmRelease in it is templated with `helm template`. Needs flux, helm
and the Go yq on PATH; never talks to a cluster.

A HelmRelease whose values changed while its rendered output did not gets an
explicit notice: that is how a setting the chart never reads shows up.

Secret values are removed in memory (redact) before anything is written or
printed, and tool errors are reduced to a known reason (explain): stderr can
quote the content it failed on.
"""
import argparse
import copy
import difflib
import functools
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import traceback
import unicodedata
from pathlib import Path

MARKER = "<!-- rendered-diff -->"
REPO_SOURCE = "home-kubernetes"
ROOT_FILE = "kubernetes/flux/config/cluster.yml"
VARS_DIR = "kubernetes/flux/vars"
PARENTS = ("cluster", "cluster-apps")
PLACEHOLDERS = {"CLUSTER_DOMAIN": "example.com"}
PLACEHOLDER = "placeholder"
HIDDEN = "<hidden>"
RANDOM = "<random>"
# CRD groups the cluster serves and charts test for with .Capabilities.APIVersions.
API_VERSIONS = (
    "monitoring.coreos.com/v1",
    "monitoring.coreos.com/v1/PodMonitor",
    "monitoring.coreos.com/v1/PrometheusRule",
    "monitoring.coreos.com/v1/ServiceMonitor",
    "operator.victoriametrics.com/v1beta1",
    "cert-manager.io/v1",
    "gateway.networking.k8s.io/v1",
    "gateway.networking.k8s.io/v1/GatewayClass",
    "gateway.networking.k8s.io/v1/HTTPRoute",
    "external-secrets.io/v1",
    "cilium.io/v2",
)

MAX_BODY = 60000
MAX_OBJECT_LINES = 120
MAX_LINE = 300

NOISE_LABELS = ("helm.sh/chart", "app.kubernetes.io/version")
FLUX_LABELS = "kustomize.toolkit.fluxcd.io/"
KUSTOMIZE_HASH = re.compile(r"-[2456789bcdfghkmt]{10}$")

CREDENTIAL = r"(?:passw(?:or)?d|passphrase|secret|token|api[-_]?key|access[-_]?key|private[-_]?key|credential)"
CREDENTIAL_KEY = re.compile(CREDENTIAL, re.I)
REFERENCE_KEY = re.compile(r"(?:name|ref|file|path|namespace)s?$", re.I)
CREDENTIAL_TEXT = re.compile(rf"([\w.-]*{CREDENTIAL}[\w.-]*[\"']?[ \t]*[:=][ \t]*)([\"']?)(?![\"'$<{{\s])([^\s\"',]+)", re.I)
URL_LOGIN = re.compile(r"(://[^\s:/@]*:)([^\s/@$]+)(@)")
PEM = re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\Z)", re.S)


# An empty home of its own for helm and flux, so no user configuration is read.
HOME = None


class RenderError(Exception):
    """A render that could not be done, with a message that is safe to publish."""


# ── Tools ───────────────────────────────────────────────────────────────────

ERROR_REASONS = (
    (r"values don't meet the specifications of the schema", "the values fail the chart's schema"),
    (r"no chart version found|chart .* not found|manifest unknown|not found in .* repository",
     "chart or chart version not found"),
    (r"no such host|connection refused|i/o timeout|TLS handshake|context deadline|50[0-9] |429", "a download failed"),
    (r"no matches for (Id|kind)|failed to find unique target|unable to find", "a patch has no matching target"),
    (r"may not add resource with an already registered id", "the same object is declared twice"),
    (r"no such file or directory|evalsymlink", "a referenced file is missing"),
    (r"YAML parse error|yaml: |error converting YAML|MalformedYAML", "invalid YAML"),
    (r"execution error|template: |parse error|nil pointer", "a template failed"),
)
TEMPLATE_POSITION = re.compile(r"\b([\w-]+(?:/[\w.-]+)+\.(?:ya?ml|tpl|txt)(?::\d+)?)")


def explain(tool, stderr):
    """A reason from a fixed list plus a template position: never the raw stderr."""
    reason = next((text for pattern, text in ERROR_REASONS if re.search(pattern, stderr, re.I)), "unknown reason")
    where = TEMPLATE_POSITION.search(stderr) if "template" in reason or "YAML" in reason else None
    return f"{tool}: {reason}" + (f" ({where.group(1)})" if where else "")


@functools.cache
def go_yq():
    """The Go yq (mikefarah): the Python program of the same name can come first on PATH."""
    for folder in os.environ.get("PATH", "").split(os.pathsep):
        found = shutil.which("yq", path=folder) if folder else None
        if found and "mikefarah" in subprocess.run([found, "--version"], capture_output=True, text=True).stdout:
            return found
    return "yq"


def run(args, stdin=None, label=None):
    env = {k: os.environ[k] for k in ("PATH", "TMPDIR", "GOMEMLIMIT") if k in os.environ}
    env["HOME"] = HOME or tempfile.gettempdir()
    try:
        done = subprocess.run(args, input=stdin, capture_output=True, text=True, env=env, timeout=180)
    except subprocess.TimeoutExpired:
        raise RenderError(f"{label or args[0]}: timed out") from None
    if done.returncode:
        raise RenderError(explain(label or args[0], done.stderr))
    return done.stdout


def load_yaml(text):
    """Every object in a YAML stream; List objects are flattened."""
    if not text.strip():
        return []
    docs = [json.loads(line) for line in run([go_yq(), "-p=yaml", "-o=json", "-I=0", "explode(.)"], text, "yq").splitlines()]
    out = []
    for doc in docs:
        if isinstance(doc, dict):
            out += doc["items"] if doc.get("kind") == "List" and "items" in doc else [doc]
    return out


def dump_yaml(objects):
    """One YAML text per object. Callers pass redacted objects only."""
    if not objects:
        return []
    out = run([go_yq(), "-p=json", "-o=yaml", "-P", "sort_keys(..)"], "\n".join(map(json.dumps, objects)), "yq")
    return [part.strip("\n") for part in re.split(r"^---$", out, flags=re.M)]


# ── Hiding secret values ────────────────────────────────────────────────────

def redact(obj, sink):
    """A copy without secret values. Each removed value is appended to `sink`, in
    memory only, so a change that is hidden can still be reported as a change."""
    def hide(value):
        sink.append(json.dumps(value, sort_keys=True))
        return HIDDEN

    def hide_all(value):
        return {k: hide(v) for k, v in value.items()} if isinstance(value, dict) else hide(value)

    def text(value):
        value = PEM.sub(lambda m: hide(m.group(0)), value)
        value = URL_LOGIN.sub(lambda m: m.group(1) + hide(m.group(2)) + m.group(3), value)
        return CREDENTIAL_TEXT.sub(lambda m: m.group(1) + m.group(2) + hide(m.group(3)), value)

    def is_credential(key, value):
        return (isinstance(value, (str, int)) and not isinstance(value, bool) and value != ""
                and CREDENTIAL_KEY.search(key) and not REFERENCE_KEY.search(key)
                and not str(value).startswith("$"))

    def walk(node):
        if isinstance(node, list):
            return [walk(item) for item in node]
        if isinstance(node, str):
            return text(node)
        if not isinstance(node, dict):
            return node
        if node.get("kind") in ("Secret", "SealedSecret"):
            node = {k: v for k, v in node.items()}
            for field in ("data", "stringData"):
                if node.get(field):
                    node[field] = hide_all(node[field])
            spec = node.get("spec")
            if isinstance(spec, dict):
                spec = dict(spec)
                for field in ("encryptedData", "data"):
                    if spec.get(field):
                        spec[field] = hide_all(spec[field])
                template = spec.get("template")
                if isinstance(template, dict) and template.get("data"):
                    spec["template"] = {**template, "data": hide_all(template["data"])}
                node["spec"] = spec
            meta = node.get("metadata")
            if isinstance(meta, dict) and meta.get("annotations"):
                node["metadata"] = {**meta, "annotations": hide_all(meta["annotations"])}
        if isinstance(node.get("name"), str) and is_credential(node["name"], node.get("value")):
            node = {**node, "value": hide(node["value"])}
        return {k: hide(v) if is_credential(k, v) and v != HIDDEN else walk(v) for k, v in node.items()}

    return walk(obj)


# ── Comparing ───────────────────────────────────────────────────────────────

def normalise(node):
    """Drop the labels that change on every chart bump, and the ones Flux adds."""
    if isinstance(node, list):
        return [normalise(item) for item in node]
    if not isinstance(node, dict):
        return node
    out = {}
    for key, value in node.items():
        if key in ("labels", "matchLabels") and isinstance(value, dict):
            value = {k: v for k, v in value.items() if k not in NOISE_LABELS and not k.startswith(FLUX_LABELS)}
            if not value:
                continue
        out[key] = normalise(value)
    return out


def index(objects):
    """Objects by (kind, namespace, name); a kustomize content hash is not part of the name."""
    out = {}
    for obj in objects:
        meta = obj.get("metadata") or {}
        kind, name = str(obj.get("kind")), str(meta.get("name"))
        if kind in ("ConfigMap", "Secret"):
            name = KUSTOMIZE_HASH.sub("", name)
        key = (kind, str(meta.get("namespace") or ""), name)
        while key in out:
            key = (key[0], key[1], key[2] + "+")
        out[key] = normalise(obj)
    return out


def changed_paths(before, after, prefix=()):
    """[(path, added|removed|changed)], at the highest level where the two sides split."""
    if isinstance(before, dict) and isinstance(after, dict):
        out = []
        for key in sorted({*before, *after}):
            path = (*prefix, key)
            if key not in before:
                out.append((path, "added"))
            elif key not in after:
                out.append((path, "removed"))
            else:
                out += changed_paths(before[key], after[key], path)
        return out
    return [] if before == after else [(prefix, "changed")]


def leaves(node, prefix=()):
    if isinstance(node, (dict, list)) and node:
        for key, value in node.items() if isinstance(node, dict) else enumerate(node):
            yield from leaves(value, (*prefix, key))
    else:
        yield prefix, node


def mask_random(objects, first, second):
    """Replace what differs between two renders of the same input: generated
    certificates, passwords, and the checksums over them."""
    for key in first.keys() & second.keys():
        one, two = dict(leaves(first[key])), dict(leaves(second[key]))
        for path in (p for p in one if one[p] != two.get(p, None)):
            node = objects.get(key)
            try:
                for step in path[:-1]:
                    node = node[step]
                if path and node[path[-1]] is not None:
                    node[path[-1]] = RANDOM
            except (KeyError, IndexError, TypeError):
                continue


def compare(before, after):
    """[(key, before or None, after or None, hidden)] for every object that differs."""
    out = []
    for key in sorted({*before, *after}):
        if before.get(key) == after.get(key):
            continue
        sinks, sides = ([], []), []
        for obj, sink in zip((before.get(key), after.get(key)), sinks):
            sides.append(None if obj is None else redact(obj, sink))
        hidden = None not in sides and sinks[0] != sinks[1]
        out.append((key, *sides, hidden))
    return out


# ── Rendering one side ──────────────────────────────────────────────────────

def git(*args):
    return subprocess.run(["git", *args], capture_output=True, check=True).stdout


class Side:
    """One exported tree of the repo, with its Flux objects."""

    def __init__(self, ref, work):
        self.work = Path(work)
        self.tree = self.work / "tree"
        self.tree.mkdir(parents=True)
        subprocess.run(["tar", "-x", "-C", str(self.tree)], input=git("archive", ref, "kubernetes"), check=True)
        self.charts = {}
        self.built = {}
        self.vars = self._variables()
        root = [o for o in load_yaml((self.tree / ROOT_FILE).read_text()) if o["kind"] == "Kustomization"]
        self.kustomizations = {o["metadata"]["name"]: o for o in root}
        self.sources = {}
        for parent in PARENTS:
            for obj in self.build(parent):
                api, meta = str(obj.get("apiVersion")), obj.get("metadata") or {}
                if api.startswith("kustomize.toolkit.fluxcd.io/"):
                    self.kustomizations[meta["name"]] = obj
                elif api.startswith("source.toolkit.fluxcd.io/"):
                    self.sources[(obj["kind"], meta.get("namespace") or "flux-system", meta["name"])] = obj

    def _variables(self):
        """The postBuild variables: real ones from ConfigMaps, placeholders for the
        names of the sealed ones."""
        out = {}
        for path in sorted((self.tree / VARS_DIR).glob("*.yml")):
            for obj in load_yaml(path.read_text()):
                name = obj["metadata"]["name"]
                if obj["kind"] == "ConfigMap":
                    out[name] = obj.get("data") or {}
                elif obj["kind"] == "SealedSecret":
                    out[name] = {k: PLACEHOLDERS.get(k, PLACEHOLDER) for k in obj["spec"]["encryptedData"]}
        return out

    def is_local(self, name):
        return self.kustomizations[name]["spec"]["sourceRef"]["name"] == REPO_SOURCE

    def path(self, name):
        return os.path.normpath(self.kustomizations[name]["spec"].get("path") or ".")

    def build(self, name):
        if name not in self.built:
            ks = copy.deepcopy(self.kustomizations[name])
            post = ks["spec"].get("postBuild")
            if post:
                values = {}
                for ref in post.pop("substituteFrom", []):
                    values.update(self.vars.get(ref["name"], {}))
                post["substitute"] = {**values, **post.get("substitute", {})}
            self.built[name] = self._flux_build(ks, self.tree / self.path(name))
        return self.built[name]

    def _flux_build(self, ks, path):
        if not path.is_dir():
            raise RenderError("flux build: the Kustomization's path does not exist")
        meta = ks["metadata"]
        with tempfile.NamedTemporaryFile("w", suffix=".yaml", dir=self.work) as f:
            f.write(json.dumps(ks))
            f.flush()
            return load_yaml(run(["flux", "build", "kustomization", meta["name"], "-n", meta.get("namespace", "flux-system"),
                                  "--path", str(path), "--kustomization-file", f.name, "--dry-run"], label="flux build"))

    def releases(self, name):
        return {(o["metadata"].get("namespace") or "", o["metadata"]["name"]): o
                for o in self.build(name) if o.get("kind") == "HelmRelease"}

    def values(self, release, ks_name):
        """Helm values files in Flux's merge order, and notes on what is missing."""
        files, notes = {}, []
        maps = {o["metadata"]["name"]: o for o in self.build(ks_name) if o.get("kind") == "ConfigMap"}
        for ref in release["spec"].get("valuesFrom", []):
            key, target = ref.get("valuesKey", "values.yaml"), ref.get("targetPath")
            label = f"{ref['kind']} {KUSTOMIZE_HASH.sub('', ref['name'])}"
            data = (maps.get(ref["name"], {}).get("data") or {}).get(key) if ref["kind"] == "ConfigMap" else None
            if data is None:
                notes.append(f"values from {label} are not available here" + (", a placeholder is used" if target else ""))
                if not target:
                    continue
                data = PLACEHOLDER
            if target:
                value = data
                for part in reversed(target.split(".")):
                    value = {part: value}
                files[label] = value
            else:
                files[label] = (load_yaml(data) or [{}])[0]
        files["values"] = release["spec"].get("values") or {}
        return files, notes

    def chart(self, release):
        spec = release["spec"]
        if "chartRef" in spec:
            ref, version = spec["chartRef"], None
        else:
            ref, version = spec["chart"]["spec"]["sourceRef"], spec["chart"]["spec"].get("version")
        namespace = ref.get("namespace") or release["metadata"].get("namespace") or "flux-system"
        source = self.sources.get((ref["kind"], namespace, ref["name"]))
        if source is None:
            raise RenderError(f"chart source {ref['kind']} {ref['name']} is not in the repo")
        url = source["spec"]["url"]
        if ref["kind"] == "OCIRepository":
            version, args = source["spec"].get("ref", {}).get("tag"), [url]
        elif ref["kind"] == "HelmRepository":
            chart = spec["chart"]["spec"]["chart"]
            args = [f"{url.rstrip('/')}/{chart}"] if url.startswith("oci://") else [chart, "--repo", url]
        else:
            raise RenderError(f"charts from a {ref['kind']} are not supported here")
        if not version:
            raise RenderError("the chart has no exact version or tag")
        return [*args, "--version", str(version)]

    def helm(self, release, ks_name, upgrade, charts, kube_version):
        """The objects the release renders to, postRenderers applied."""
        spec, meta = release["spec"], release["metadata"]
        pull = self.chart(release)
        target = charts / hashlib.sha256(json.dumps(pull).encode()).hexdigest()[:16]
        if not target.exists():
            partial = Path(tempfile.mkdtemp(dir=charts))
            run(["helm", "pull", *pull, "--destination", str(partial)], label="helm pull")
            partial.rename(target)
        namespace = spec.get("targetNamespace") or meta.get("namespace") or "default"
        name = spec.get("releaseName") or "-".join(filter(None, (spec.get("targetNamespace"), meta["name"])))
        args = ["helm", "template", name, str(next(target.glob("*.tgz"))), "-n", namespace, "--include-crds",
                "--skip-tests", "--kube-version", kube_version, "--api-versions", ",".join(API_VERSIONS)]
        if upgrade:
            args.append("--is-upgrade")
        with tempfile.TemporaryDirectory(dir=self.work) as tmp:
            for number, content in enumerate(self.values(release, ks_name)[0].values()):
                file = Path(tmp, f"{number}.json")
                file.write_text(json.dumps(content))
                args += ["-f", str(file)]
            objects = load_yaml(run(args, label="helm template"))
        return self._post_render(objects, spec.get("postRenderers") or [])

    def _post_render(self, objects, renderers):
        """Flux's own kustomize build applies the patches. It needs files, so Secrets
        stay out of it and are added back in memory."""
        for renderer in renderers:
            kustomize = renderer.get("kustomize") or {}
            secrets = [o for o in objects if o.get("kind") == "Secret"]
            with tempfile.TemporaryDirectory(dir=self.work) as tmp:
                Path(tmp, "all.yaml").write_text("\n---\n".join(json.dumps(o) for o in objects if o.get("kind") != "Secret"))
                objects = secrets + self._flux_build({
                    "apiVersion": "kustomize.toolkit.fluxcd.io/v1", "kind": "Kustomization",
                    "metadata": {"name": "post-render", "namespace": "flux-system"},
                    "spec": {"interval": "1h", "prune": False, "path": "./",
                             "sourceRef": {"kind": "GitRepository", "name": REPO_SOURCE},
                             **{k: kustomize[k] for k in ("patches", "images") if k in kustomize}},
                }, Path(tmp))
        return objects


# ── What a PR touches ───────────────────────────────────────────────────────

def owners(side, files):
    """The Kustomizations a changed file belongs to: those with the longest path above it."""
    paths = {name: side.path(name) for name in side.kustomizations if side.is_local(name)}
    out = set()
    for file in files:
        above = {name: path for name, path in paths.items() if file.startswith(path + "/")}
        longest = max(map(len, above.values()), default=0)
        out |= {name for name, path in above.items() if len(path) == longest}
    return out


def users_of(side, names):
    """Files holding a HelmRelease that names one of these chart sources."""
    if not names:
        return []
    pattern = re.compile(rf"^\s+name:\s*[\"']?(?:{'|'.join(map(re.escape, names))})[\"']?\s*$", re.M)
    return [str(p.relative_to(side.tree)) for p in (side.tree / "kubernetes/apps").rglob("*.y*ml")
            if "kind: HelmRelease" in (text := p.read_text()) and pattern.search(text)]


def touched(before, after, files):
    out = owners(before, files) | owners(after, files)
    for name in {*before.kustomizations, *after.kustomizations}:
        if before.kustomizations.get(name) != after.kustomizations.get(name):
            out.add(name)
    sources = {key[2] for key in {*before.sources, *after.sources} if before.sources.get(key) != after.sources.get(key)}
    return out | owners(before, users_of(before, sources)) | owners(after, users_of(after, sources))


# ── One result per Kustomization and HelmRelease ────────────────────────────

CRD = "CustomResourceDefinition"
NO_EFFECT, FAILED, CHANGED, SAME = "no effect", "failed", "changed", "same"


def result(title, status, summary, notes=(), changes=()):
    return {"title": title, "status": status, "summary": summary, "notes": list(notes), "changes": list(changes)}


def attempt(render):
    try:
        return render(), None
    except RenderError as error:
        return None, str(error)


def failure(title, errors):
    sides = "; ".join(f"{side}: {error}" for side, error in zip(("before", "after"), errors) if error)
    return result(title, FAILED, f"could not render ({sides})")


def format_paths(paths):
    return [f"{'.'.join(map(str, path)) or '(all)'} ({what})" for path, what in paths]


def diff_release(key, ks_name, before, after, charts, kube_version):
    title = f"HelmRelease {'/'.join(filter(None, key))}"
    sides = [(side, side.releases(ks_name).get(key) if side and ks_name in side.kustomizations else None)
             for side in (before, after)]
    old, new = sides[0][1], sides[1][1]
    both = old is not None and new is not None

    def render(side, release):
        return index(side.helm(release, ks_name, both, charts, kube_version)) if release else {}

    inputs, errors = [], []
    for side, release in sides:
        value, error = attempt(lambda: side.values(release, ks_name) if release else ({}, []))
        inputs.append(value)
        errors.append(error)
    if any(errors):
        return failure(title, errors)
    notes = list(dict.fromkeys(inputs[0][1] + inputs[1][1]))
    settings = changed_paths(inputs[0][0], inputs[1][0]) if both else []
    others = changed_paths({k: v for k, v in old["spec"].items() if k not in ("values", "valuesFrom")},
                           {k: v for k, v in new["spec"].items() if k not in ("values", "valuesFrom")}) if both else []

    outputs = [attempt(lambda: render(side, release)) for side, release in sides]
    if any(error for _, error in outputs):
        return failure(title, [error for _, error in outputs])
    first, second = outputs[0][0], outputs[1][0]
    if both and first != second:
        again, error = attempt(lambda: render(after, new))
        if error:
            return failure(title, [None, error])
        reference = copy.deepcopy(second)
        mask_random(first, reference, again)
        mask_random(second, reference, again)
    changes = compare(first, second)

    if others:
        notes.append("changed outside values: " + ", ".join(format_paths(others)))
    if settings:
        notes.append("changed values: " + ", ".join(format_paths(settings)))
    if both and settings and not changes:
        return result(title, NO_EFFECT, "HelmRelease values changed, rendered output did not", notes)
    if not changes:
        return result(title, SAME, "rendered output did not change", notes)
    if settings:
        notes.append("the output changed, but not every changed value has to be part of that: look for each one in the diff")
    if not both:
        notes.append("nothing to compare a new or removed release with: a value the chart ignores is not reported")
    return result(title, CHANGED, count(changes), notes, changes)


def count(changes):
    kinds = [("added", sum(b is None for _, b, _, _ in changes)), ("removed", sum(a is None for _, _, a, _ in changes))]
    kinds.append(("changed", len(changes) - sum(n for _, n in kinds)))
    return "objects: " + ", ".join(f"{n} {what}" for what, n in kinds if n)


def diff_kustomization(name, before, after):
    """The plain objects of a Kustomization; its HelmReleases have their own results."""
    title, notes = f"Kustomization {name}", []

    def build(side):
        if name not in side.kustomizations:
            return {}
        if not side.is_local(name):
            notes.append("built from another repository, which is not rendered here")
            return {}
        return index(o for o in side.build(name) if o.get("kind") != "HelmRelease")

    outputs = [attempt(lambda: build(side)) for side in (before, after)]
    if any(error for _, error in outputs):
        return failure(title, [error for _, error in outputs])
    changes = compare(outputs[0][0], outputs[1][0])
    notes = list(dict.fromkeys(notes))
    return result(title, CHANGED if changes else SAME, count(changes) if changes else "rendered output did not change",
                  notes, changes)


def diff(base, head, work, kube_version):
    global HOME
    HOME = str(Path(work, "home"))
    files = git("diff", "--name-only", "--no-renames", base, head, "--", "kubernetes").decode().splitlines()
    if not files:
        return []
    charts = Path(work, "charts")
    charts.mkdir(parents=True)
    sides, errors = [], []
    for name, ref in (("before", base), ("after", head)):
        side, error = attempt(lambda: Side(ref, Path(work, name)))
        sides.append(side)
        errors.append(error)
    if any(errors):
        return [failure("All of kubernetes/", errors)]
    before, after = sides
    results = []
    for name in sorted(touched(before, after, files)):
        item = diff_kustomization(name, before, after)
        keys = set()
        if item["status"] != FAILED:
            for side in sides:
                if name in side.kustomizations and side.is_local(name):
                    keys |= side.releases(name).keys()
        if item["status"] != SAME or item["notes"] or not keys:
            results.append(item)
        for key in sorted(keys):
            results.append(diff_release(key, name, before, after, charts, kube_version))
    return results


# ── The comment ─────────────────────────────────────────────────────────────

def clean(text):
    """No control, bidi or other invisible characters, and no HTML comment that
    another workflow could take for its own marker."""
    text = "".join(c if c in "\n\t" or unicodedata.category(c) not in ("Cc", "Cf", "Co", "Cs") else "?" for c in text)
    return text.replace("<!--", "<!- -")


def fenced(text, language=""):
    text = clean(text)
    longest = max((len(run_) for run_ in re.findall(r"`+", text)), default=0)
    fence = "`" * max(3, longest + 1)
    return f"{fence}{language}\n{text}\n{fence}"


def inline(text, limit=400):
    text = re.sub(r"\s+", " ", clean(text)).replace("`", "'").replace("|", "/")
    return f"`{text[:limit]}{'…' if len(text) > limit else ''}`"


def object_diffs(changes):
    """[(heading, diff text)] from redacted objects."""
    before = iter(dump_yaml([b for _, b, _, _ in changes if b is not None]))
    after = iter(dump_yaml([a for _, _, a, _ in changes if a is not None]))
    out = []
    for key, old, new, hidden in changes:
        name = " ".join((key[0], "/".join(filter(None, key[1:]))))
        texts = [next(side).splitlines() if obj is not None else [] for obj, side in ((old, before), (new, after))]
        lines = list(difflib.unified_diff(*texts, lineterm="", n=3))[2:]
        lines = [line if len(line) <= MAX_LINE else line[:MAX_LINE] + "… (line cut)" for line in lines]
        if len(lines) > MAX_OBJECT_LINES:
            lines = lines[:MAX_OBJECT_LINES] + [f"… {len(lines) - MAX_OBJECT_LINES} more lines cut"]
        if hidden:
            lines.append("(hidden values changed)")
        what = "added" if old is None else "removed" if new is None else "changed"
        out.append((f"{name} ({what})", "\n".join(lines)))
    return out


ICONS = {NO_EFFECT: "⚠️", FAILED: "❌", CHANGED: "📝", SAME: "➖"}
ORDER = [NO_EFFECT, FAILED, CHANGED, SAME]
FOOTER = ("\n<sub>Information only, never a required check. Secret values, chart version labels and generated values are "
          "left out. `CLUSTER_DOMAIN` is `example.com`. What this cannot show: "
          "`design/decisions/gitea-actions.md`.</sub>\n")


def comment(results, commit="", limit=MAX_BODY):
    parts = [f"{MARKER}\n## Rendered diff\n" + (f"\nFor commit {inline(commit)}\n" if commit else "")]
    if not results:
        return parts[0] + "\nNothing under `kubernetes/` that Flux renders changed.\n" + FOOTER
    results = sorted(results, key=lambda r: ORDER.index(r["status"]))
    used, cut = len(parts[0]) + len(FOOTER) + 300, 0

    def add(text):
        nonlocal used, cut
        if used + len(text) > limit:
            cut += 1
            return False
        parts.append(text)
        used += len(text)
        return True

    for item in results:
        text = f"\n### {ICONS[item['status']]} {inline(item['title'])}\n\n"
        text += f"**{inline(item['summary'])}**\n" if item["status"] in (NO_EFFECT, FAILED) else f"{inline(item['summary'])}\n"
        text += "".join(f"- {inline(note, 1500)}\n" for note in item["notes"])
        add(text)
    for item in results:
        if not item["changes"]:
            continue
        add(f"\n---\n**{inline(item['title'])}**\n")
        crds = [key[2] for key, *_ in item["changes"] if key[0] == CRD]
        if crds:
            add(f"\nCRDs that differ, contents left out: {inline(', '.join(crds), 1500)}\n")
        diffs = object_diffs([c for c in item["changes"] if c[0][0] != CRD])
        for heading, body in diffs:
            add(f"\n<details><summary>{html(heading)}</summary>\n\n{fenced(body, 'diff')}\n\n</details>\n")
    if cut:
        parts.insert(1, f"\n> ✂️ Cut to fit in a comment: {cut} part(s) are left out, so this is not the full diff.\n")
    return "".join(parts) + FOOTER


def html(text):
    text = re.sub(r"\s+", " ", clean(text))[:200]
    for char, entity in (("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("`", "&#96;"), ("@", "&#64;")):
        text = text.replace(char, entity)
    return text


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--out", required=True)
    parser.add_argument("--kube-version", default="1.36.0")
    args = parser.parse_args(argv)
    base = git("merge-base", args.base, args.head).decode().strip()
    commit = git("rev-parse", "--short", args.head).decode().strip()
    with tempfile.TemporaryDirectory() as work:
        try:
            results = diff(base, args.head, work, args.kube_version)
            body = comment(results, commit)
        except Exception as error:  # its message can quote manifest content
            steps = " > ".join(frame.name for frame in traceback.extract_tb(error.__traceback__))
            results = [result("the whole PR", FAILED, f"could not render ({type(error).__name__} in {steps})")]
            body = comment(results, commit)
        Path(args.out).write_text(body, encoding="utf-8")
    for item in results:
        print(f"{item['status']}: {clean(item['title'])}: {clean(item['summary'])}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
