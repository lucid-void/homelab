# Orca server

**Read before editing:** `kubernetes/apps/orca/`, `kubernetes/images/orca/`,
`.github/workflows/orca.yml`, the four `kubernetes/apps/hermes/*-mcp/app/networkpolicy.yml`

**Contents:** Current state · Owner setup · Rules · Verify

## Current state

[Orca](https://github.com/stablyai/orca) (stablyai, MIT) runs coding agents in parallel,
one git worktree each. Its headless runtime, `orca-ide serve`, runs in namespace `orca`
so agents keep working with the laptop off and the owner can drive them from the desktop
and mobile apps (owner decision 2026-12-10, spec
`docs/superpowers/specs/2026-12-10-orca-serve-design.md`, Phase 0 findings beside it).

- **Image** `ghcr.io/lucid-void/orca` (`kubernetes/images/orca/`, built by GitHub Actions
  on `main`): upstream's **server-only** release tarball (orcad, its own bundled Node, the
  `orca-ide` CLI; no GTK/X11/xvfb), plus Claude Code, git, kubectl, flux, kubeconform and
  mise. The entrypoint rebuilds the git credential (`orca` Gitea user) and Claude Code's
  user-scope MCP servers from the pod env on every start, then runs
  `orca-ide serve --port 6768 --bind 0.0.0.0 --pairing-address wss://orca.<domain> --no-pairing`.
- **Access** HTTPRoute `orca.<domain>` on the shared Gateway, TLS at the Gateway, the
  runtime is a WebSocket on `:6768` (plain `GET /` → `404` from orcad, the Gatus check's
  healthy code). LAN and Netbird only, like everything. **No Keycloak** (owner decision:
  an auth proxy would break the apps' pairing). Each paired device gets its own revocable
  token; a pairing link is the only credential. A hostname pairing address makes orcad
  accept any source address — reachability is the boundary.
- **Agents** the Claude Code CLI with its own tools, skills and the repo's `CLAUDE.md`
  (Hermes runs the same CLI but with those disabled, every tool call going through
  Hermes). Auth is the subscription OAuth token from `claude setup-token`, not an API key,
  in `CLAUDE_CODE_OAUTH_TOKEN` from `orca-claude-secret`: **the same token Hermes uses**
  (owner decision), so a leak means rotating it for both and usage limits are shared on
  one plan.
- **Cluster access, two paths** (owner decision):
  - **MCP** (actions): Hermes's `kubernetes`, `flux`, `victoriametrics` and `gitea` MCP
    servers, whose policies admit the Orca pod on `:8080`, plus hosted Context7. Writes
    are exactly Hermes's: ClusterRole `hermes-operator` + admission policy
    `hermes-operator-writes` (restart, scale, delete pods/Jobs, Flux
    reconcile/suspend/resume). The MCP pods act as their own SAs, so the audit log does
    not tell Orca's calls from Hermes's. `gitea` takes the `orca` user's token as bearer.
  - **CLI** (diagnosis): ServiceAccount `orca` → ClusterRole `orca-readonly`, the same
    read rules as `hermes-operator` (no Secrets, no exec/port-forward, no writes), used by
    in-pod `kubectl`/`flux`.
- **Gitea** bot user `orca`, write on `lucid-void/homelab`; pushes branches and opens PRs,
  cannot merge (branch protection). Merging into `main` publishes to GitHub within seconds.
- **Storage** `orca-data`, `openebs-hostpath`, mounted as `$HOME` (`/home/orca`): Orca's
  state under `~/.config/orca/` (SQLite in WAL mode — why not NFS), Claude Code's config,
  mise tools, clones under `~/work`. Node-local, so the pod stays on its node. Not backed
  up (coverage-audit exemption): recovery is a re-pair and re-clone; work lives in Gitea.
  orcad seals stored credentials with a key kept beside them, so the PVC is as sensitive
  as the tokens.
- **Resources** (owner decision): up to **4 concurrent agents**, request `768Mi` (orcad +
  terminal daemon idle at ~700 MiB, measured), limit **`4.5Gi`** for the pod. Over the
  limit the pod is OOM-killed and restarts with its state intact. Control-plane nodes
  (llm-1's taint keeps it off).
- **Network** Ingress `:6768` from the Gateway (`ingress` identity) and kubelet probes.
  Egress open: `world`, `cluster`, kube-apiserver. `egressDeny` the Talos API
  (`:50000`/`:50001`) to nodes and `172.16.20.10-.14`.

### Accepted risk

One pod holds the Claude token, the `orca` Gitea token and the read token, reaches the
operator MCP servers, runs agent shell and reads untrusted web content, with open egress.
A prompt-injected agent could exfiltrate those tokens or cluster state, the private
domain included. **Accepted by the owner (2026-12-10).** Mitigation is narrow
credentials: the Gitea token cannot merge, the cluster token reads no Secrets, writes go
through the admission-gated MCP servers.

## Owner setup

1. **Gitea user** `orca` (Site Administration → User Accounts), collaborator with
   **Write** on `lucid-void/homelab`. Not in the branch protection's merge or approve
   lists. Token (Settings → Applications, signed in as `orca`) with scopes
   `write:repository`, `write:issue`, `read:user`.
2. **Seal:** `kubernetes/apps/orca/seal-secrets.sh` (Gitea token) and
   `kubernetes/apps/orca/seal-secrets.sh claude` (the Claude Code OAuth token Hermes
   uses, from `claude setup-token`); commit both `*-sealed.yml`.
3. **Image first, app second.** The required `Image Scans Passed` check pulls every
   image a PR references, and `ghcr.io/lucid-void/orca` only exists once GitHub builds
   it from `main`. Merge the image-only PR (Dockerfile, entrypoint, build workflow,
   Renovate rule) first, wait for the GitHub build, then make the image public:
   GitHub → Packages → `orca` → Package settings → Change visibility → Public. New GHCR
   packages start private and nothing has a pull secret, so both the scan and the pod
   fail until then (same as `hermes-sandbox`). Then re-run the checks on the app PR and
   merge it. Every later image change follows the same two steps (Rules).
4. **Pair** once the pod runs (as the pod's own user; the link is a credential — do not
   paste it anywhere else):
   - desktop: `mise exec -- kubectl -n orca exec -it deploy/orca -- orca-ide pair --address wss://orca.<domain>`
     → Orca desktop: Settings → Remote Orca Servers → Add server → paste the link.
   - phone: `... -- orca-ide pair --mobile --address wss://orca.<domain>` → Orca Mobile →
     Pair → scan the QR (phone on LAN or Netbird).
   - list/revoke: `... -- orca-ide pair devices --environment local`,
     `... -- orca-ide pair revoke <id> --environment local`.

## Rules

- **Never start serve without `--no-pairing`** — otherwise every start prints a live
  pairing link into the pod log. Create links with `orca-ide pair` over exec.
- **Keep `orca-readonly`'s rules identical to `hermes-operator`'s read rules** — a new CRD
  group goes into both. Check:
  `diff <(yq 'select(.kind=="ClusterRole") | .rules[0:2]' kubernetes/apps/hermes/kubernetes-mcp/app/rbac.yml) <(yq 'select(.kind=="ClusterRole") | .rules' kubernetes/apps/orca/orca/app/rbac.yml)` → empty.
- **Every image change bumps `IMAGE_VERSION`** (`<orca version>-<n>`) in
  `.github/workflows/orca.yml` and the HelmRelease tag — otherwise the build re-pushes an
  existing tag. Renovate bumps `ORCA_VERSION` and `IMAGE_VERSION` together (one PR), and
  the HelmRelease tag in a second PR once the image is published. Claude Code, kubectl,
  flux, kubeconform and mise are bumped by hand: raise the `-<n>` suffix.
- **Agents clone and push via the in-cluster URL**
  `http://gitea-http.gitea.svc.cluster.local:3000/lucid-void/homelab.git` — the git
  credential is stored for that URL only; a clone over `https://git.<domain>` gets no
  credential and its push fails.
- **Never put the state on `nfs-client`** — SQLite WAL (storage.md).
- **Never add an auth proxy in front of the route** — owner decision; pairing tokens are
  the auth.
- **If pairing through the Gateway ever fails** (a client that needs raw TCP), the
  fallback is a pool-b LoadBalancer at `172.16.20.55` (widen the pool,
  `design/docs/networking.md`), with `--pairing-address` set to that IP.
- **Per-terminal memory caps (`ORCA_TERMINAL_MEMORY_MAX`) do not work here** — they need
  systemd user scopes, which the container lacks; the pod limit is the only cap.

## Verify

```bash
mise exec -- flux get kustomizations | grep -E 'orca|hermes'          # all Ready True
mise exec -- kubectl -n orca get pods                                  # Running, 0 restarts
mise exec -- kubectl -n orca logs deploy/orca | grep -E 'ready|Pairing' # "Orca server ready", "disabled_by_operator"
curl -s -o /dev/null -w '%{http_code}\n' https://orca.<domain>         # 404 (orcad), not 503
# RBAC: yes ×3, then no ×4
for v in "get pods -A" "get kustomizations -A" "get pods/log -n orca"; do mise exec -- kubectl auth can-i $v --as=system:serviceaccount:orca:orca; done
for v in "get secrets -A" "create pods/exec -n hermes" "delete pods -n orca" "patch deployments -A"; do mise exec -- kubectl auth can-i $v --as=system:serviceaccount:orca:orca; done
# MCP from the pod
mise exec -- kubectl -n orca exec deploy/orca -- claude mcp list       # kubernetes/flux/victoriametrics/gitea/context7 ✓
```

Measured before deploy (local container, same volume): SIGKILL then restart of the same
container (same hostname, orcad got the same PID 32 as the stale lock) starts cleanly
three times out of three — no stale-lock refusal after an OOM kill.

Measured after deploy (fill in): peak memory with 4 agents ___; pod restart keeps
sessions and pairing ___.
