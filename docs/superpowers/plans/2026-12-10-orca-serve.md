# Orca server in the cluster — Implementation Plan

> **Note, 2026-12-20: not deployed, and its premise is gone.** The in-cluster MCP servers
> this plan reuses (kubernetes-mcp, flux-mcp, gitea-mcp, victoriametrics-mcp in namespace
> `hermes`), the `hermes-operator` RBAC it copies, `hermes-claude-secret` and
> `kubernetes/apps/hermes/` were removed with Hermes Agent on 2026-12-20 (see
> `design/decisions/hermes.md`). Reviving this needs a new design for cluster access;
> the Hermes references below are history.


> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run `orca serve` as an always-on pod in namespace `orca`, paired from the desktop and mobile apps over LAN/Netbird, with Claude Code agents that push PRs to Gitea as `orca`, act on the cluster through the Hermes MCP servers, and read it with in-pod read-only `kubectl`/`flux`.

**Architecture:** A custom image (`ghcr.io/lucid-void/orca`) wraps the Orca Linux AppImage under `xvfb` with Claude Code, git, `kubectl`, `flux`. One app-template HelmRelease, an `nfs-client` PVC for state + worktrees, a read-only ServiceAccount, a CiliumNetworkPolicy (open egress, Talos API denied), an HTTPRoute in its own substituting Kustomization. The four Hermes MCP pods' policies gain one ingress rule from the Orca pod.

**Tech Stack:** FluxCD, bjw-s app-template `3.7.3`, Cilium (CiliumNetworkPolicy, Gateway API), Sealed Secrets, GitHub Actions image build, Gitea.

**Spec:** `docs/superpowers/specs/2026-12-10-orca-serve-design.md`

## Global Constraints

- Namespace `orca`; app label `app.kubernetes.io/name: orca`.
- Memory: request low (from Task 1 idle figure, ~512Mi), **limit `4.5Gi`**; up to **4** concurrent agents.
- Runs on control-plane nodes only — no llm-1 toleration.
- Claude token: the **same** value as Hermes's, re-pasted by the owner; never read from `hermes-claude-secret`.
- Gitea bot user `orca`: write on `lucid-void/homelab`, cannot merge (branch protection unchanged).
- Read-only SA: same read set as `hermes-operator` (no `secrets`), no exec/port-forward/proxy/write.
- Egress open (`world`, `cluster`, kube-apiserver `:6443`); `egressDeny` Talos `:50000`/`:50001` to nodes and `172.16.20.10-.14`.
- No Keycloak/auth proxy; HTTPRoute `orca.${CLUSTER_DOMAIN}` on `shared`/`gateway`; fallback pool-b `172.16.20.55`.
- Pinned image tags only; no raw Secrets; no hardcoded domain; no `Ingress`; validate every manifest with `.agents/scripts/validate-manifests.sh <file>` (one file per call; `SKIPPED:` = not validated).
- No secret material read or printed; never `kubectl get secret -o yaml`.
- Branch + PR on Gitea (`gitea` remote); owner merges. No Claude trailers in commits.

## Review Focus

1. **Pod restart mid-session** → worktrees and Orca sessions survive (state on PVC); pairing still valid or re-pairing is documented. Pinned by Task 1 spike finding + Task 6 step "restart and re-check".
2. **OOM at 4.5Gi with several agents** → pod restarts cleanly, PVC state intact, no stale lock prevents start. Task 6 step runs 4 agents and records peak memory.
3. **`kubectl` in the pod tries a write / `get secret`** → Forbidden. Task 3 `auth can-i` checks.
4. **Hermes unaffected** by the MCP policy edits → Hermes still reaches all four MCP servers; nothing else newly can. Task 4 checks.
5. **Pairing from phone over Netbird** (not just LAN) works, including through any relay. Task 6.

---

### Task 1: Spike — does `orca serve` run headless in a container? (throwaway)

**Files:**
- Create: `/tmp/claude-1001/s/222828777298/scratchpad/orca-spike/Dockerfile` (scratch, not committed)
- Create: `docs/superpowers/specs/2026-12-10-orca-serve-findings.md` (committed with Task 2)

**Interfaces:**
- Produces: the findings file with exact values later tasks consume: `ORCA_VERSION` (release tag) and AppImage asset URL + sha256; serve command line; listen port; protocol (HTTP/WebSocket vs raw TCP); state dir path(s) and worktree dir; env/flags for pairing address; whether pairing survives restart; whether a vendor relay is used (hostnames); idle RSS and per-agent RSS; concurrency setting name (if any); whether `--appimage-extract` is needed (no FUSE).

- [ ] **Step 1:** Read the stablyai/orca README, releases page and any `serve` docs; record the latest stable release tag and Linux asset.
- [ ] **Step 2:** Build a scratch image (Debian slim + `xvfb`, GTK/NSS/Electron libs, git, Node + Claude Code) with the AppImage extracted, run `orca serve` under `xvfb-run` locally with Docker/Podman.
  Expected: process stays up, prints a pairing URL/code.
- [ ] **Step 3:** Pair the desktop app to it; start one Claude Code agent on a scratch repo; capture `ss -tlnp`, protocol (browser devtools / `curl -v`), files written under `$HOME`, RSS idle and with 1 and 2 agents.
- [ ] **Step 4:** Restart the container with the state dir on a volume; confirm sessions/pairing behaviour.
- [ ] **Step 5:** Write the findings file. **Stop and report to the owner** if serve cannot run headless at all; otherwise pick: HTTPRoute (HTTP/WS) or pool-b `.55` (raw TCP).

### Task 2: Image and build workflow

**Files:**
- Create: `kubernetes/images/orca/Dockerfile`
- Create: `.github/workflows/orca.yml` (copy of `hermes-agent.yml`: paths `kubernetes/images/orca/**`, `IMAGE_NAME: lucid-void/orca`, `IMAGE_VERSION: "<ORCA_VERSION>-1"`, context `kubernetes/images/orca`)
- Modify: `.github/renovate.json` — packageRules/customManagers for `ORCA_VERSION` (github-releases `stablyai/orca`), `CLAUDE_CODE_VERSION` (npm), kubectl/flux versions (github-releases), with a description that each bump also bumps `IMAGE_VERSION` and the HelmRelease tag.
- Commit: `docs/superpowers/specs/2026-12-10-orca-serve-findings.md`

**Interfaces:**
- Consumes: Task 1 findings.
- Produces: image `ghcr.io/lucid-void/orca:v<ORCA_VERSION>-1`; container user uid `10000`; entrypoint runs `xvfb-run -a <orca> serve --port <PORT>` with `HOME=/data/home`, state under `/data`; binaries `claude`, `git`, `kubectl`, `flux`, `kubeconform` on `PATH`.

- [ ] **Step 1:** Write the Dockerfile with `ARG ORCA_VERSION`, `ARG ORCA_SHA256`, `ARG CLAUDE_CODE_VERSION`, `ARG KUBECTL_VERSION`, `ARG FLUX_VERSION`, `ARG KUBECONFORM_VERSION`; verify every download by sha256; `USER 10000`. Header comment points at `design/decisions/orca.md`.
- [ ] **Step 2:** `docker build kubernetes/images/orca` locally (or via the scratch tool from Task 1).
  Expected: build succeeds; `docker run --rm <img> sh -c 'claude --version && kubectl version --client && flux version --client && git --version'` prints all four.
- [ ] **Step 3:** `docker run` the image with a volume on `/data`; expected: serve starts as uid 10000 and prints the pairing URL.
- [ ] **Step 4:** Commit on branch `feat/orca` (`feat(orca): image and build workflow`).

### Task 3: Orca namespace, secrets, RBAC, workload

**Files:**
- Create: `kubernetes/apps/orca/{namespace.yml,kustomization.yml}` (lists `./namespace.yml`, `./orca/ks.yml`, `./route/ks.yml`)
- Create: `kubernetes/apps/orca/orca/ks.yml` — name `orca`, `targetNamespace: orca`, `dependsOn: [sealed-secrets, hermes-kubernetes-mcp, hermes-flux-mcp, hermes-victoriametrics-mcp, hermes-gitea-mcp]`, **no** `postBuild` substitution unless a manifest needs the domain.
- Create: `kubernetes/apps/orca/orca/app/{kustomization.yml,helmrelease.yml,pvc.yml,rbac.yml,networkpolicy.yml,mcp.json,orca-sealed.yml,orca-claude-sealed.yml}`
- Create: `kubernetes/apps/orca/seal-secrets.sh` (modelled on `kubernetes/apps/hermes/seal-secrets.sh`)

**Interfaces:**
- Consumes: Task 2 image + paths; Hermes MCP Service names `kubernetes-mcp`, `flux-mcp`, `victoriametrics-mcp`, `gitea-mcp` in `hermes`, port `8080`.
- Produces: Service `orca` in `orca` on the serve port (name `http`); pod label `app.kubernetes.io/name: orca`; ServiceAccount `orca`; ClusterRole `orca-readonly`; PVC `orca-data`; Secrets `orca-secret` (keys `GITEA_TOKEN`, `git-credentials`) and `orca-claude-secret` (key `token`).

- [ ] **Step 1 (owner):** Create Gitea user `orca`, add it as a collaborator with **write** on `lucid-void/homelab`, create a token (scopes: repository read/write, issue/PR write). Confirm `main` branch protection does not list `orca` as a merger.
- [ ] **Step 2:** Write `seal-secrets.sh`: default mode prompts for `GITEA_TOKEN` and writes `orca-secret` with `GITEA_TOKEN` and `git-credentials` (`http://orca:<token>@gitea-http.gitea.svc.cluster.local:3000`); `claude` mode prompts for the token (owner pastes the same one Hermes uses) and writes `orca-claude-secret`. Same mktemp/shred pattern; namespace `orca`.
- [ ] **Step 3 (owner):** run `kubernetes/apps/orca/seal-secrets.sh` and `... claude`. Expected: the two `*-sealed.yml` files exist; agent never sees values.
- [ ] **Step 4:** `pvc.yml` — `orca-data`, `nfs-client`, RWO, `20Gi` (builder's call; worktrees of `homelab` ×4 plus state).
- [ ] **Step 5:** `rbac.yml` — ServiceAccount `orca`; ClusterRole `orca-readonly` whose rules are **exactly** the `# --- read ---` rules of `kubernetes/apps/hermes/kubernetes-mcp/app/rbac.yml` (core list incl. `pods/log`, the API-group list with `resources: ["*"]`), header comment saying the two lists must stay identical; ClusterRoleBinding `orca-readonly`.
- [ ] **Step 6:** Parity check:
  Run: `diff <(yq '.rules[0:2]' <(yq 'select(.kind=="ClusterRole")' kubernetes/apps/hermes/kubernetes-mcp/app/rbac.yml)) <(yq '.rules' <(yq 'select(.kind=="ClusterRole")' kubernetes/apps/orca/orca/app/rbac.yml))`
  Expected: no output.
- [ ] **Step 7:** `mcp.json` — Claude Code MCP config (format per Claude Code docs, `type: http`) with the four servers at `http://<svc>.hermes.svc.cluster.local:8080/mcp` (as in `kubernetes/apps/hermes/hermes/app/config/config.yaml`), plus Context7 `https://mcp.context7.com/mcp`; `gitea` server sends `Authorization: Bearer ${GITEA_TOKEN}`. Shipped as a ConfigMap (`configMapGenerator`, `disableNameSuffixHash: true`) and copied by an initContainer to `/data/home/.claude.json` scope or `~/.claude/` per Claude Code's user-scope MCP location.
- [ ] **Step 8:** `helmrelease.yml` — app-template `3.7.3`, one replica, `strategy: Recreate`, Reloader annotation on the controller, `serviceAccount` `orca` with token automount **on**, `nodeSelector: node-role.kubernetes.io/control-plane: ""` plus the control-plane toleration if CPs are tainted (check another workload), image from Task 2, env `CLAUDE_CODE_OAUTH_TOKEN` (from `orca-claude-secret`/`token`), `GITEA_TOKEN`, `TZ: Europe/Brussels`, git credential file mounted read-only and `git config credential.helper store --file`, resources `requests.memory` from Task 1 idle, `limits.memory: 4.5Gi`, probes `tcpSocket` on the serve port, `seccompProfile: RuntimeDefault`, `runAsNonRoot`, drop ALL caps. PVC `orca-data` at `/data`. Service `orca` port name `http`.
- [ ] **Step 9:** `networkpolicy.yml` — CiliumNetworkPolicy `orca`: ingress serve port from `fromEntities: [ingress]` (Gateway; switch to `world` only for the pool-b fallback) and `host` (probes); egress `toEntities: [world, cluster, kube-apiserver]` + DNS; `egressDeny` copied from `kubernetes/apps/hermes/sandbox/app/networkpolicy.yml` but **only** ports `50000`/`50001` (6443 stays allowed).
- [ ] **Step 10:** Validate:
  Run: `for f in $(git ls-files -mo --exclude-standard kubernetes/apps/orca | grep '\.ya\?ml$'); do .agents/scripts/validate-manifests.sh "$f"; done; mise exec -- kubectl kustomize kubernetes/apps/orca/orca/app >/dev/null`
  Expected: no errors; any `SKIPPED:` line justified (CRDs) or fixed.
- [ ] **Step 11:** Commit `feat(orca): namespace, RBAC, workload`.

### Task 4: Open the Hermes MCP servers to Orca

**Files:**
- Modify: `kubernetes/apps/hermes/{kubernetes-mcp,flux-mcp,victoriametrics-mcp,gitea-mcp}/app/networkpolicy.yml`

**Interfaces:**
- Consumes: Orca pod label + namespace from Task 3.

- [ ] **Step 1:** In each, add one ingress rule `fromEndpoints: [{k8s:io.kubernetes.pod.namespace: orca, app.kubernetes.io/name: orca}]` → `8080/TCP`, and extend the file's header comment ("reachable from Hermes and the Orca pod").
- [ ] **Step 2:** Validate each of the four files with `.agents/scripts/validate-manifests.sh`. Expected: pass.
- [ ] **Step 3:** Commit `feat(hermes): let the orca pod reach the MCP servers`.

### Task 5: Route, Gatus, Homepage

**Files:**
- Create: `kubernetes/apps/orca/route/ks.yml` (copy of `kubernetes/apps/hermes/route/ks.yml`, names `orca-route`/`orca`, path `./kubernetes/apps/orca/route/app`)
- Create: `kubernetes/apps/orca/route/app/{kustomization.yml,route.yml}` — HTTPRoute `orca`, `sectionName: https`, host `orca.${CLUSTER_DOMAIN}`, backend `orca` on the serve port, `external-dns.alpha.kubernetes.io/enabled: "true"`.
  - *Pool-b fallback instead (only if Task 1 found raw TCP):* a `LoadBalancer` Service with `lbpool: pool-b`, `lbipam.cilium.io/ips: 172.16.20.55`; widen pool-b in `kubernetes/apps/kube-system/cilium/config/cilium-l2.yml` to `.55`; update the pool table in `design/docs/networking.md`.
- Modify: `kubernetes/apps/monitoring/gatus/app/configmap.yml` — endpoint `Orca`, group `apps`, the path Task 1 found returns a stable status, conditions from a real curl.
- Modify: `kubernetes/apps/homepage/homepage/app/helm-values.yml` — `Development` group tile `Orca`, icon `mdi-console` (or a dashboard-icons match).

- [ ] **Step 1:** Write the files; validate each with `.agents/scripts/validate-manifests.sh`.
- [ ] **Step 2:** Commit `feat(orca): route, uptime check, homepage tile`.

### Task 6: Docs, PR, deploy and verify

**Files:**
- Create: `design/decisions/orca.md` — Contents · Current state · Owner setup · Rules · Verify. Includes: the accepted single-pod risk, shared Claude token (rotate both on leak), memory bet (4.5Gi, 4 agents), relay finding, re-pairing procedure, RBAC parity rule.
- Modify: `.claude/CLAUDE.md` (and `AGENTS.md` if it is a separate file) — routing line `- Orca server, its agents, pairing: orca.md`.
- Modify: `design/docs/services.md` — inventory row.
- Modify: `design/decisions/hermes.md` — MCP pods table "Reaches"/ingress note: also the Orca pod.

- [ ] **Step 1:** Write the docs; commit `docs(orca): decision file and routing`.
- [ ] **Step 2:** Push `feat/orca` to `gitea`; the owner opens the PR in the Gitea UI. Expected: Gitea checks green, including `Image Security Scan` (new image: no Critical allowed — fix base image if it fails).
- [ ] **Step 3 (owner):** merge. Then wait for the GitHub image build to publish the tag.
  Run: `mise exec -- flux get kustomizations | grep -E 'orca|hermes'` → all `Ready True`; `mise exec -- kubectl -n orca get pods` → `Running`.
- [ ] **Step 4:** RBAC checks:
  Run: `for v in "get pods -A" "get kustomizations -A" "get pods/log -n orca"; do mise exec -- kubectl auth can-i $v --as=system:serviceaccount:orca:orca; done` → `yes` ×3;
  `for v in "get secrets -A" "create pods/exec -n hermes" "delete pods -n orca" "patch deployments -A"; do mise exec -- kubectl auth can-i $v --as=system:serviceaccount:orca:orca; done` → `no` ×4.
- [ ] **Step 5 (owner):** pair desktop on LAN and phone over Netbird; in one agent: list pods via MCP, `kubectl get pods -n orca`, `flux get ks`; open a test PR on `homelab` → author `orca`; try to merge as `orca` → refused.
- [ ] **Step 6:** Hermes still works: ask Hermes (desktop) to list pods and Flux kustomizations → succeeds.
- [ ] **Step 7:** Run 4 agents at once; record peak memory (`kubectl top` is unavailable — read the container's `memory.peak` cgroup file via the agent, or VictoriaMetrics `container_memory_working_set_bytes{namespace="orca"}`); restart the pod and confirm sessions/worktrees and pairing (or the documented re-pair). Write the figures into `orca.md`; commit to `main` as a docs-only change.
