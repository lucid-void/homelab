# Hermes as cluster operator: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Turn Hermes into the homelab's cluster operator, for desktop sessions only. It gets
MCP access to Kubernetes, Flux and VictoriaMetrics, the Context7 docs server, an open
sandbox, no approval prompts except for raw LAN IPs, and Claude through the Claude Code
CLI.

**Architecture:**
- Three new MCP apps in namespace `hermes`. Two of them (kubernetes-mcp, flux-mcp) run
  under one limited ClusterRole that never touches Secrets. The third
  (victoriametrics-mcp) needs no cluster role.
- Hermes's `platform_toolsets` allowlists the cluster MCPs for `cli` (the desktop app)
  only.
- The gateway runs a derived image that adds the `claude` CLI and Nous's Claude
  Subscription plugin.
- Approvals stay `manual`, but every built-in dangerous pattern is pre-approved through
  `command_allowlist`. A small `pre_tool_call` plugin escalates text containing
  `172.16.20.`. `mode: off` would bypass plugin escalations too (verified in
  `tools/approval.py`, `_run_approval_gate`).

**Tech Stack:** Flux, app-template 3.7.3, Cilium CNP, Hermes Agent v0.23.4, GitHub Actions
image builds (GHCR), Python (the Hermes plugin).

**Spec:** `docs/superpowers/specs/2026-12-03-hermes-cluster-operator-design.md`

## Global Constraints

- Never write the real domain anywhere. Never hardcode secrets; new secrets go through
  `kubernetes/apps/hermes/seal-secrets.sh`, run by the owner.
- No rolling tags. The pins are:
  - CLIs: kubectl `1.36.2`, flux `2.9.2`, helm `4.2.3`, kubeseal `0.38.4`,
    kubeconform `0.8.0`, kustomize `5.8.1`;
  - claude-code `2.1.336`;
  - kubernetes-mcp-server `v0.1.3`, flux-operator-mcp `v0.64.0`,
    mcp-victoriametrics `v1.22.0`;
  - hermes-official-plugins sha `3324bf63c7ac534128c842f2bfbe1d24f73fa8db`.
- No `postBuild.substituteFrom` on the `hermes` Kustomization.
- After every manifest edit: `.agents/scripts/validate-manifests.sh <file>`, one file at a
  time. A `SKIPPED:` line means not validated.
- Never put Python at 0-indent inside a YAML `|` block. Ship scripts as ConfigMap files.
- `terminal.sync_back_max_bytes: 0` and `skills.write_approval: true` stay.
- The sandbox keeps `automountServiceAccountToken: false`.

## Review Focus

1. **A Telegram or cron turn calling a cluster tool.** It must find no `kubernetes`,
   `flux` or `victoriametrics` tools. Verified in Task 6 through each platform's
   resolved toolsets.
2. **A command that pipes or chains (`a | b`, `a && b`) and matches a dangerous
   pattern.** It must still run without a prompt. Pattern-key allowlisting covers this;
   glob allowlisting would not (`_has_allowlist_shell_operator`). Tested in Task 6.
3. **LAN text inside `execute_code` scripts or `write_file` content, not only terminal
   commands.** It must prompt. Tested in Task 6.
4. **A cron job hitting the LAN rule.** It must be blocked, not auto-approved by
   `cron_mode: approve`. Tested in Task 6.
5. **Reading a Secret through any MCP** (`resources_get` kind Secret, a Flux tool
   reading substituteFrom). It must be refused by RBAC. Tested in Task 3.

---

### Task 1: Images (PR A, merged first)

**Files:**
- Modify: `kubernetes/images/hermes-sandbox/Dockerfile` (install the CLIs as pinned,
  checksummed release binaries into `/usr/local/bin`)
- Modify: `.github/workflows/hermes-sandbox.yml` (`IMAGE_VERSION: "1.1.0"`)
- Create: `kubernetes/images/hermes-agent/Dockerfile`:
  - `FROM nousresearch/hermes-agent:v0.23.4`;
  - `npm install -g @anthropic-ai/claude-code@2.1.336`;
  - the plugin `claude-subscription-directsdk` at the pinned sha, copied to
    `/opt/hermes-plugins/claude-subscription-directsdk`.
- Create: `.github/workflows/hermes-agent.yml`, a copy of hermes-sandbox.yml with
  `IMAGE_NAME: lucid-void/hermes-agent` and `IMAGE_VERSION: "0.23.4-claude.1"`.

**Produces:** `ghcr.io/lucid-void/hermes-sandbox:v1.1.0` and
`ghcr.io/lucid-void/hermes-agent:v0.23.4-claude.1`.

- [ ] Build the hermes-agent image locally if docker/podman exists. Then run
  `claude --version` = `2.1.336` and check that `/opt/hermes-plugins/claude-subscription-directsdk/plugin.yaml`
  exists. Without a container runtime, record "not built locally".
- [ ] Build the sandbox image the same way. Then run `kubectl version --client`,
  `flux version --client`, `helm version`, `kubeseal --version` and
  `kubeconform -v`, all at the pinned versions.
- [ ] Commit, push the branch to `gitea`, and open PR A.
  - **Owner:** merge PR A, wait for both GitHub builds, then make the
    `hermes-agent` GHCR package public.

### Task 2: Sandbox (tools, open network)

**Files:**
- Modify: `kubernetes/apps/hermes/sandbox/app/sandbox.yml` (image `v1.1.0`)
- Modify: `kubernetes/apps/hermes/sandbox/app/networkpolicy.yml`:
  - egress: DNS rule unchanged, plus `toEntities: [world, cluster]`;
  - `egressDeny`: `toEntities: [host, remote-node, kube-apiserver]` and
    `toCIDR: 172.16.20.10/32 … .14/32`, on ports 50000, 50001, 6443 TCP.
  - Delete the FQDN list and its comment block; rewrite the header comment.

- [ ] Validate both files.
- [ ] Commit `feat(hermes): open the sandbox and give it the repo CLIs`.

### Task 3: ClusterRole + kubernetes-mcp

**Files (new app `kubernetes/apps/hermes/kubernetes-mcp/`):**
- `ks.yml`, the gitea-mcp pattern: name `hermes-kubernetes-mcp`, `targetNamespace: hermes`.
  All resources must be namespaced to `hermes` or cluster-scoped, which holds.
- `app/rbac.yml`:
  - ClusterRole `hermes-operator`, rules as in spec §2:
    - read: explicit core resources minus `secrets`, plus `apiGroups` listed one by one
      with `resources: ["*"]`, `verbs: [get, list, watch]`, for every non-core group in
      the cluster (from `kubectl api-resources`);
    - writes: pods delete, `pods/exec` create, `pods/portforward` create,
      `pods/eviction` create; `apps` deployments/statefulsets/daemonsets plus `/scale`
      get/patch/update; `batch` jobs create/delete; Flux groups
      `kustomize.toolkit.fluxcd.io`, `helm.toolkit.fluxcd.io`,
      `source.toolkit.fluxcd.io` patch.
  - ServiceAccounts `kubernetes-mcp` and `flux-mcp`, each with a
    ClusterRoleBinding to `hermes-operator`.
  - **Note:** a non-core group never contains `secrets`, but `rbac.authorization.k8s.io`
    must be read-only, and no `serviceaccounts/token`, `impersonate`, `escalate` or
    `bind` may appear.
- `app/config.toml` (configMapGenerator, hash disabled): `port = "8080"`,
  `read_only = false`, `disable_destructive = false`,
  `toolsets = ["core", "config", "helm"]`, and
  `[[denied_resources]] group="" version="v1" kind="Secret"`.
- `app/helmrelease.yml`:
  - app-template, image `quay.io/containers/kubernetes_mcp_server:v0.1.3` (check the
    exact repo name on quay or ghcr first);
  - args `--config /config/config.toml`;
  - `serviceAccount: {name: kubernetes-mcp}`, `automountServiceAccountToken: true`;
  - probes on the HTTP port;
  - non-root, read-only root fs.
- `app/networkpolicy.yml`: ingress `8080` from `app.kubernetes.io/name: hermes`, plus host
  for probes. Egress DNS + `toEntities: [kube-apiserver]`.
- Modify `kubernetes/apps/hermes/kustomization.yml`: add `./kubernetes-mcp/ks.yml`.

**Produces:**
- the URL `http://kubernetes-mcp.hermes.svc.cluster.local:8080/mcp`;
- SA `flux-mcp`, used in Task 4.

- [ ] Validate every file.
- [ ] Server-side dry run of `rbac.yml` (`kubectl apply --dry-run=server -f`). This is
  diagnostic: nothing persists.
- [ ] After merge, as the review-focus test: run
  `kubectl auth can-i --as=system:serviceaccount:hermes:kubernetes-mcp` for each of:
  - `get secrets -A` → `no`
  - `delete namespace x` → `no`
  - `delete pvc -n default` → `no`
  - `create serviceaccounts/token -n flux-system` → `no`
  - `patch deployments -n media` → `yes`
  - `get pods/log -n media` → `yes`
- [ ] Commit `feat(hermes): kubernetes-mcp and the hermes-operator role`.

### Task 4: flux-mcp + victoriametrics-mcp

**Files:**
- `kubernetes/apps/hermes/flux-mcp/`, same shape as Task 3:
  - image `ghcr.io/controlplaneio-fluxcd/flux-operator-mcp:v0.64.0`;
  - args `serve --transport http --port 8080` (`--mask-secrets` defaults to true; keep
    it);
  - SA `flux-mcp`;
  - CNP: Hermes ingress, egress DNS + kube-apiserver.
- `kubernetes/apps/hermes/victoriametrics-mcp/`:
  - image `ghcr.io/victoriametrics/mcp-victoriametrics:v1.22.0`;
  - env: `MCP_SERVER_MODE=http`, `MCP_LISTEN_ADDR=:8080`,
    `VM_INSTANCE_TYPE=single`, and `VM_INSTANCE_ENTRYPOINT` = the vmsingle Service
    (read its name live: `kubectl -n monitoring get svc | grep vmsingle`);
  - probes `/health/liveness` and `/health/readiness`;
  - no SA token;
  - CNP: Hermes ingress, egress DNS + the vmsingle pod port and the vmalert pod port in
    `monitoring`.
- Modify `kubernetes/apps/hermes/kustomization.yml` for both.

- [ ] Validate the files.
- [ ] Commit `feat(hermes): flux and victoriametrics MCP servers`.

### Task 5: Gateway (image, Claude, network)

**Files:**
- `kubernetes/apps/hermes/hermes/app/helmrelease.yml`:
  - image → `ghcr.io/lucid-void/hermes-agent:v0.23.4-claude.1`, for both the
    initContainer and the app container;
  - initContainer also runs `cp -a /opt/hermes-plugins/. /opt/data/plugins/` (owned by
    10000);
  - env `CLAUDE_CODE_OAUTH_TOKEN` from secret `hermes-claude-secret`, key `token`.
    Not `optional` (app-template strips it), so the owner seals it before merging PR B.
- `kubernetes/apps/hermes/hermes/app/kustomization.yml`: add `./hermes-claude-sealed.yml`.
- `kubernetes/apps/hermes/seal-secrets.sh`: new `claude` mode that prompts for the
  `claude setup-token` value and writes
  `kubernetes/apps/hermes/hermes/app/hermes-claude-sealed.yml`. It touches nothing else.
- `kubernetes/apps/hermes/hermes/app/networkpolicy.yml`, egress additions:
  - kubernetes-mcp, flux-mcp and victoriametrics-mcp `:8080`;
  - `toFQDNs` `mcp.context7.com`, `api.anthropic.com`, `console.anthropic.com`,
    `claude.ai` on 443 (re-measure after rollout: `hubble observe` drops from the pod).

- [ ] Validate the files.
- [ ] `bash -n seal-secrets.sh`.
- [ ] Commit `feat(hermes): claude-code image and provider wiring`.

### Task 6: config.yaml, approvals, LAN plugin, SOUL.md

**Files:**
- `kubernetes/apps/hermes/hermes/app/config/config.yaml`:
  - `platform_toolsets`:
    - `cli: [hermes-cli, kubernetes, flux, victoriametrics, context7, gitea]`
    - `telegram: [hermes-telegram, gitea, context7]`
    - `cron: [hermes-cron, gitea, context7]`
  - `mcp_servers`: `kubernetes`, `flux` and `victoriametrics` with their URLs plus
    `/mcp`; `context7` `https://mcp.context7.com/mcp`;
  - `plugins.enabled: [lan-approval, claude-subscription-directsdk]`;
  - approvals: `mode: manual`, `cron_mode: approve`;
  - `deny` trimmed per spec §6;
  - `command_allowlist` is filled at render time (below).
- `kubernetes/apps/hermes/hermes/app/config/render_allowlist.py`, run by the
  initContainer with the image's Python. It loads `/opt/data/config.yaml`, sets
  `command_allowlist` to the sorted descriptions from
  `tools.approval_detection.DANGEROUS_PATTERNS`, and writes the file back. This keeps
  the list in step with image bumps.
- `kubernetes/apps/hermes/hermes/app/config/lan-approval/plugin.yaml` and `__init__.py`:
  - `provides_hooks: [pre_tool_call]`;
  - the hook flattens every string in the tool args (`command`, `code`, `content`,
    `new_string`, `patch`, `url`) and, if `172.16.20.` occurs, returns:
    - `{"action": "block", "message": …}` on platform `cron` (read from the hook kwargs;
      check the kwargs `invoke_hook("pre_tool_call", …)` passes);
    - otherwise `{"action": "approve", "reason": "touches LAN address 172.16.20.x"}`.
  - The initContainer installs it to `/opt/data/plugins/lan-approval/`.
- `kubernetes/apps/hermes/hermes/app/kustomization.yml`: add the new files to the
  `hermes-config` configMapGenerator.
- `kubernetes/apps/hermes/hermes/app/config/SOUL.md`: rewrite the repo section as in spec
  §7 (PR workflow, reviewer subagent, never merge, MCP-only cluster ops, secrets rule,
  Telegram = no cluster work, new sandbox reach).

- [ ] Write a local test `lan-approval/test_lan_approval.py` (pytest, not shipped in the
  ConfigMap). Cases:
  - `terminal {"command":"curl http://172.16.20.2"}` on `cli` → `approve`;
  - same on `cron` → `block`;
  - `execute_code {"code":"requests.get('http://172.16.20.11')"}` → `approve`;
  - `write_file {"content":"host: 172.16.20.50"}` → `approve`;
  - `terminal {"command":"kubectl get pods | grep x && echo ok"}` → `None`.
- [ ] Run it, expect FAIL. Implement. Run it, expect PASS.
- [ ] Inside the live gateway pod, check that the `hermes-src` copy matches the image.
  Then run `render_allowlist.py` against a temp copy of config.yaml and check that
  `command_allowlist` is non-empty and includes "recursive delete".
- [ ] Validate the kustomization (`kustomize build kubernetes/apps/hermes/hermes/app`).
- [ ] Commit `feat(hermes): per-channel tools, LAN approval rule, operator SOUL`.

### Task 7: Docs

- `design/decisions/hermes.md`: rewrite to the implemented state.
  - Pod table: add the three MCP pods and the sandbox's new reach.
  - Rules: drop the obsolete ones (FQDN allowlist, "no route to the API").
  - Add: `mode: off` bypasses plugin rules; `command_allowlist` is rendered; the
    `platform_toolsets` allowlist; Claude via the derived image; owner steps
    (`seal-secrets.sh claude`, GHCR package public).
  - Verify section per spec.
- `design/docs/services.md`: Hermes row, if present.

- [ ] Commit `docs(hermes): cluster-operator state`. Push and open PR B.

### Task 8: Rollout and verification (after the owner merges PR B)

- [ ] `flux get ks -A | grep hermes`: all Ready.
- [ ] Run the Task 3 `auth can-i` checks.
- [ ] Sandbox: `curl -sm5 https://example.com` → OK. `nc -zw3 172.16.20.11 50000` and
  `nc -zw3 172.16.20.10 6443` → fail.
- [ ] Gateway log: MCP servers `kubernetes`, `flux`, `victoriametrics`, `context7`
  connected, no `parking`. The `claude-subscription` provider loaded.
- [ ] Owner, in the desktop app: pick the Claude provider, ask "show failing pods" and
  "get secret X". Restart a harmless deployment. Run a LAN curl, which must prompt.
- [ ] Owner, on Telegram: ask for pods. It must have no cluster tools.
