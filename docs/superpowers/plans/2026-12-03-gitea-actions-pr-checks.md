# Gitea Actions PR Checks Implementation Plan

> **Note, 2026-12-20:** Hermes Agent, its `hermes` namespace and the `hermes-sandbox`
> image were removed (see `design/decisions/hermes.md`). The Hermes PRs, the `hermes` Gitea
> merge test and the `hermes-sandbox.yml` workflow below are history; the runner, its
> egress limits and the merge restrictions still stand for any PR author.


> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run `manifest-scan` and `image-scan` on Gitea PRs from an unprivileged in-cluster runner, as required checks only the owner can get past.

**Architecture:** A `gitea-runner` (formerly `act_runner`) Deployment in host mode, from a Debian image built on GitHub Actions. It is registered on `lucid-void/homelab` only and boxed by a CiliumNetworkPolicy to Gitea plus the public internet. The two workflows are ported to `.gitea/workflows/`, and their `gh` comment steps are replaced by one Python helper that talks to Gitea's API.

**Tech Stack:** gitea-runner v6.1.0, Gitea 28.4 Actions, Flux, Sealed Secrets, Cilium, Python 3 stdlib.

**Spec:** `docs/superpowers/specs/2026-12-03-gitea-actions-pr-checks-design.md`

## Global Constraints

- The runner pod is never privileged: `runAsNonRoot`, `capabilities.drop: [ALL]`, `allowPrivilegeEscalation: false`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`; namespace label `pod-security.kubernetes.io/enforce: restricted`.
- `capacity: 2`. Label `ubuntu-latest:host`. Repository-level registration on `lucid-void/homelab` only.
- `.gitea/workflows/` lands on `main` **before** the runner registers (otherwise Gitea runs `.github/workflows/` image builds).
- Image builds stay on GitHub Actions and ghcr.io; only the two scan workflows move.
- Repo hard rules apply (`AGENTS.md`): sealed secrets only, full pinned tags, `${CLUSTER_DOMAIN}` never hardcoded, validate every manifest with `.agents/scripts/validate-manifests.sh <file>`, no `kubectl apply` of config.
- Gitea `main` merges are rebase or fast-forward only; nothing here may add a URL with the domain to a commit message.

## Review Focus

1. **A PR that touches no `kubernetes/**` file** must still get both verdict statuses as success. Required checks that never report block the merge forever, so the workflows drop their `paths:` filter and skip inside the jobs instead (Task 2).
2. **A Hermes PR that edits a workflow** to `curl` the kube-apiserver, `172.16.20.2` or another Service must fail to connect (Task 4, negative egress tests).
3. **A PR pushed twice** must leave exactly one comment per marker, not two (Task 2, helper unit test).
4. **A runner pod restart** must not register a second runner (Task 3: `.runner` on the PVC; Task 4 restarts the pod and checks the runner list).
5. **A Renovate PR whose old image no longer pulls** keeps today's no-baseline fallback (any Critical fails); the port must not change `scan-report.py` behaviour (Task 2 keeps the scripts byte-identical).

---

### Task 1: Runner image, built on GitHub

**Files:**
- Create: `kubernetes/images/gitea-runner/Dockerfile`
- Create: `.github/workflows/gitea-runner.yml` (copy of `hermes-sandbox.yml`: `IMAGE_VERSION: "1.0.0"`, `IMAGE_NAME: lucid-void/gitea-runner`, paths `kubernetes/images/gitea-runner/**`)
- Modify: `.github/renovate.json` (customManager for `GITEA_RUNNER_VERSION`, datasource `gitea-releases`, `registryUrlTemplate: https://gitea.com`, `depNameTemplate: gitea/act_runner`, `extractVersionTemplate: ^v(?<version>.*)$`)

**Interfaces:**
- Produces: image `ghcr.io/lucid-void/gitea-runner:v1.0.0`; binary `/usr/local/bin/gitea-runner`; user `runner` uid/gid `1000`, home `/home/runner`; no `ENTRYPOINT` beyond `["gitea-runner"]`.

- [ ] **Step 1: Write the Dockerfile.** Base `debian:trixie-20261020-slim` (same pin as hermes-sandbox). `ARG GITEA_RUNNER_VERSION=6.1.0`; download `https://gitea.com/gitea/act_runner/releases/download/v${GITEA_RUNNER_VERSION}/gitea-runner-${GITEA_RUNNER_VERSION}-linux-amd64` and verify it against the release's `.sha256` asset. apt: `bash ca-certificates curl git jq python3 tar xz-utils unzip` (no nodejs: v6.1 downloads its own pinned Node 24 into its cache). `useradd --uid 1000 runner`; `USER 1000`.
- [ ] **Step 2: Build and smoke-test locally.** Run: `docker build -t gitea-runner:test kubernetes/images/gitea-runner && docker run --rm gitea-runner:test --version`. Expected: prints `6.1.0`. Then `docker run --rm --entrypoint id gitea-runner:test` → `uid=1000(runner)`.
- [ ] **Step 3: Validate Renovate config.** Run: `npx --yes --package renovate@44.261.2 renovate-config-validator .github/renovate.json`. Expected: `Config validated successfully`.
- [ ] **Step 4: Commit.** `feat(gitea-runner): runner image, built on GitHub`. Owner merges; check the GitHub Actions run is green and `docker pull ghcr.io/lucid-void/gitea-runner:v1.0.0` works (make the package public if the pull returns 401/403, as with the other images).

### Task 2: Port the two workflows and the comment helper

**Files:**
- Create: `.github/scripts/gitea_comment.py`, `.github/scripts/test_gitea_comment.py`
- Create: `.gitea/workflows/manifest-scan.yml`, `.gitea/workflows/image-scan.yml`
- Delete: `.github/workflows/manifest-scan.yml`, `.github/workflows/image-scan.yml`
- Unchanged: `.github/scripts/extract-images.py`, `.github/scripts/scan-report.py`, `.github/kube-linter-*`

**Interfaces:**
- Produces: `gitea_comment.py upsert --marker <html-comment> --body-file <path>`. It reads env `GITEA_TOKEN`, `GITHUB_API_URL` (Gitea sets it to `<server>/api/v1`), `GITHUB_REPOSITORY`, and `PR_NUMBER`; it deletes every existing comment whose body contains the marker, then posts the body. Pure function `find_marker_comments(comments: list[dict], marker: str) -> list[int]` returns the ids.
- Status contexts (recorded in Task 4): the verdict jobs keep their names, `Manifest Scan Passed` and `Image Scans Passed`.

- [ ] **Step 1: Write the failing test** `test_find_marker_comments`: given `[{"id":1,"body":"x <!-- m -->"},{"id":2,"body":"y"},{"id":3,"body":"<!-- m -->"}]` and marker `<!-- m -->`, the function returns `[1, 3]`; given `[]`, it returns `[]`.
- [ ] **Step 2: Run it.** `python3 -I -m unittest .github/scripts/test_gitea_comment.py` → FAIL (module missing).
- [ ] **Step 3: Implement `gitea_comment.py`** with `urllib.request` only (the runner image has no pip packages). Endpoints: `GET/POST /repos/{repo}/issues/{n}/comments`, `DELETE /repos/{repo}/issues/comments/{id}`; header `Authorization: token $GITEA_TOKEN`.
- [ ] **Step 4: Run it.** Same command → PASS.
- [ ] **Step 5: Port the workflows.**
  - Copy them from `.github/workflows/`.
  - Remove the `on.pull_request.paths` filter. Add a first step to each scan job that sets `skip=true` when `git diff --name-only origin/$GITHUB_BASE_REF...HEAD` has no `^kubernetes/` or workflow/script path, and guard later steps with it; the verdict jobs then pass.
  - Replace the `gh` comment blocks with `python3 .github/scripts/gitea_comment.py upsert` (markers: `<!-- manifest-scan-result -->`, and `<!-- image-scan-result -->`, which `scan-report.py comment` output must start with: prepend it in the workflow, not the script).
  - Pass `GITEA_TOKEN: ${{ secrets.GITHUB_TOKEN }}`.
  - Drop the "Free disk space" step and `permissions:` blocks (Gitea ignores them).
  - Keep `actions/checkout@v4` and `upload/download-artifact@v4`; if Task 4 shows v4 artifacts unsupported on Gitea 28.4, switch both to `christopherhx/gitea-upload-artifact@v4`/`christopherhx/gitea-download-artifact@v4`.
- [ ] **Step 6: Static check.** `python3 -c "import yaml,sys;[yaml.safe_load(open(f)) for f in sys.argv[1:]]" .gitea/workflows/*.yml` exits 0, and `grep -rn "gh \(pr\|api\)" .gitea/` prints nothing.
- [ ] **Step 7: Commit and merge before Task 3.** `feat(ci): run the manifest and image scans on Gitea Actions`. Check: Gitea's repo **Actions** tab lists both workflows (waiting, no runner) and does **not** list the three build workflows.

### Task 3: Runner deployment

**Files (all under `kubernetes/apps/gitea-runner/`):**
- `namespace.yml` (label `pod-security.kubernetes.io/enforce: restricted`), `kustomization.yml`
- `runner/ks.yml` (dependsOn `sealed-secrets`, `gitea`; `wait: false`)
- `runner/app/{kustomization.yml,configmap.yml,pvc.yml,deployment.yml,networkpolicy.yml,gitea-runner-sealed.yml}`
- `seal-secrets.sh` (hidden prompt for `GITEA_RUNNER_REGISTRATION_TOKEN`, writes `runner/app/gitea-runner-sealed.yml`, same shape as `kubernetes/apps/renovate/seal-secrets.sh`)
- Modify: `kubernetes/apps/monitoring/coverage-audit/app/exemptions.json` → `"gitea-runner/gitea-runner-data": "only the runner registration; recovery is re-registering"`

**Interfaces:**
- Consumes: the Task 1 image; the Task 2 workflows already on `main`.
- Produces: one online runner named `gitea-runner` with label `ubuntu-latest:host`.

- [ ] **Step 1: configmap.yml** with `config.yaml`: `runner.file: /data/.runner`, `runner.capacity: 2`, `runner.labels: ["ubuntu-latest:host"]`, `cache.enabled: false`, `host.workdir_parent: /work`.
- [ ] **Step 2: deployment.yml.**
  - Replicas 1, `strategy: Recreate`.
  - Container args: `daemon --config /etc/gitea-runner/config.yaml`.
  - Env: `GITEA_INSTANCE_URL=http://gitea-http.gitea.svc.cluster.local:3000`, `GITEA_RUNNER_REGISTRATION_TOKEN` from `gitea-runner-secret`, `GITEA_RUNNER_NAME=gitea-runner`. v6 registers on start only when `/data/.runner` is missing; check that in the v6.1.0 README, and if the env-var registration was removed, add an initContainer `gitea-runner register --no-interactive ...` guarded by `[ -f /data/.runner ]`.
  - Volumes: PVC `gitea-runner-data` (`nfs-client`, 100Mi) at `/data`; `emptyDir` at `/work`, `/tmp` and `/home/runner/.cache` (sizeLimit 10Gi on `/work`).
  - `readOnlyRootFilesystem: true`.
  - Requests `500m`/`1Gi`, limit memory `6Gi` (grype holds whole images).
- [ ] **Step 3: networkpolicy.yml** (CiliumNetworkPolicy, endpointSelector `app.kubernetes.io/name: gitea-runner`).
  - No ingress rules.
  - Egress:
    - kube-dns UDP/TCP 53
    - `gitea` namespace pods with `app.kubernetes.io/name: gitea` on port 3000
    - `toCIDR 172.16.20.50/32` port 443
    - `toCIDRSet 0.0.0.0/0` except `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`
  - Header comment states the trust model (a PR = arbitrary code here).
- [ ] **Step 4: Validate.** Run `.agents/scripts/validate-manifests.sh <file>` for each manifest above. Expected: exit 0, no `SKIPPED:` line.
- [ ] **Step 5: Owner seals the token.** Owner runs `! kubernetes/apps/gitea-runner/seal-secrets.sh`, with the token from repo Settings → Actions → Runners → Create new runner. Then commit `feat(gitea-runner): in-cluster runner for the PR checks` and push the branch; the owner merges.

### Task 4: Live verification and branch protection

**Files:**
- Modify: `docs/superpowers/plans/2026-12-03-gitea-actions-pr-checks.md` (tick boxes only)

- [ ] **Step 1: Runner online.** `kubectl -n gitea-runner logs deploy/gitea-runner` shows `declare successfully`; repo Settings → Actions → Runners lists `gitea-runner` Idle with `ubuntu-latest`.
- [ ] **Step 2: Restart survives.** `kubectl -n gitea-runner rollout restart deploy/gitea-runner`; the runner list still shows exactly one runner.
- [ ] **Step 3: Test PR, image bump.** Open a PR changing one image tag (pick an open Renovate PR, or bump a tag in a throwaway branch). Expected: both workflows run; one "Image Scan" comment and one "Manifest Scan" comment; push an empty commit (`git commit --allow-empty`) and confirm the comments were replaced, not duplicated.
- [ ] **Step 4: Test PR, docs only.** A PR touching only `design/`. Expected: both verdict jobs report success.
- [ ] **Step 5: Egress negative tests.**
  - Add a throwaway workflow on a test branch that runs these, each with `--max-time 5`:
    - `curl -k https://kubernetes.default.svc`
    - `curl http://172.16.20.2:5000`
    - `curl http://victoria-metrics-k8s-stack-grafana.monitoring.svc`
    - `curl https://github.com`
  - Expected: the first three time out or fail to connect; GitHub answers.
  - Close the PR and delete the branch.
- [ ] **Step 6: Record the status contexts** Gitea shows on the test PR; write them into `design/decisions/gitea-actions.md` (Task 5).
- [ ] **Step 7: Owner sets branch protection on `main`.**
  - Required status checks: the two recorded contexts.
  - Merge whitelist: `lucid-void`.
  - "Restrict approvals to whitelisted users": `lucid-void`.
  - Check: as `hermes`, the merge button on a test PR is disabled.

### Task 5: Docs

**Files:**
- Create: `design/decisions/gitea-actions.md` (Current state: runner, trust model, egress, status contexts; Rules: host mode only, never privileged / no DinD, `.gitea/workflows/` must exist, no `paths:` filter on required workflows, re-register = delete `/data/.runner`; Verify: the commands from Task 4)
- Modify: `AGENTS.md` routing (`- Gitea Actions runner, the PR checks on Gitea: gitea-actions.md`), `design/docs/gitops.md` "Drift Detection and Validation" (workflows now in `.gitea/workflows/`, run on Gitea), `design/decisions/images.md` (image-scan section: Gitea, comment helper), `design/decisions/hermes.md` (its PRs run code on the runner; the runner's limits), `design/TODO.md` (delete "Run the PR checks on Gitea")

- [ ] **Step 1: Write and edit the files above.**
- [ ] **Step 2: Check.** `grep -rn "Run the PR checks on Gitea" design/TODO.md` prints nothing; `git diff | grep -ci "<the real domain>"` is 0.
- [ ] **Step 3: Commit straight to `main`** (docs-only): `docs: Gitea Actions runner and the PR checks on Gitea`.
