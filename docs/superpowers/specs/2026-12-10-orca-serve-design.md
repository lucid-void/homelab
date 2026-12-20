# Orca server in the cluster — design

> **Note, 2026-12-20: not deployed, and its premise is gone.** The in-cluster MCP servers
> this plan reuses (kubernetes-mcp, flux-mcp, gitea-mcp, victoriametrics-mcp in namespace
> `hermes`), the `hermes-operator` RBAC it copies, `hermes-claude-secret` and
> `kubernetes/apps/hermes/` were removed with Hermes Agent on 2026-12-20 (see
> `design/decisions/hermes.md`). Reviving this needs a new design for cluster access;
> the Hermes references below are history.


Date: 2026-12-10. Implemented state goes to a new `design/decisions/orca.md` (and a
routing line in `AGENTS.md`/`.claude/CLAUDE.md`).

## Intent

[Orca](https://github.com/stablyai/orca) (stablyai, MIT) is a desktop IDE for running
CLI coding agents (Claude Code and others) in parallel, one git worktree each. Its
headless mode, `orca serve`, runs the agents on a server; the desktop and mobile apps
pair with it.

The owner wants `orca serve` **in the cluster** so that it **keeps running** when the
laptop is off and is **reachable from the phone**. The agents work on Gitea repos,
mainly `lucid-void/homelab`, with every tool and MCP server available and no outbound
restrictions.

## Goals

1. A single always-on Orca server pod; sessions and worktrees survive a pod restart.
2. Desktop and mobile apps pair with it on the LAN and over Netbird.
3. Agents clone, branch, push and open PRs on Gitea as their own bot user; the owner
   merges.
4. Agents see the cluster through the existing Hermes MCP servers (operator powers) and
   through read-only `kubectl`/`flux` in the pod.
5. Unrestricted outbound internet and LAN.

## Non-goals

- Keycloak or any auth proxy in front of it — **owner decision**: it could break the
  app's pairing path.
- Public internet exposure (nothing in the cluster has it; remote access is Netbird).
- Talos access (`talosctl`, node API `:50000`/`:50001`).
- Self-merge, GitHub credentials.
- Other agents than Claude Code at first (others can be added to the image later).

## Anti-goals

- Secret material in a transcript: the in-pod ServiceAccount can never read Secrets.

## Accepted risk (owner decision)

One pod holds the Claude token, the `orca` Gitea token and the read-only cluster token,
reaches the operator MCP servers, runs agent shell and reads untrusted web content, with
open egress. A prompt-injected agent could exfiltrate those tokens or cluster state
(including the private domain). **Accepted.** Mitigation is narrow credentials only:
the Gitea token cannot merge, the cluster token is read-only without Secrets. The
Claude token is shared with Hermes (owner decision), so a leak rotates both.
- Agents changing config imperatively: the in-pod token is read-only; every write goes
  through the MCP servers' existing `hermes-operator` RBAC + admission policy, and
  lasting change through a PR.
- A wider blast radius for Hermes: opening the MCP servers to Orca must not change what
  Hermes can do or reach.

## Constraints

- **No official container image** — we build `kubernetes/images/orca/` like
  `hermes-agent` (GitHub workflow → `ghcr.io/lucid-void/orca`, `IMAGE_VERSION` env,
  pinned upstream release, `linux/amd64`).
- `orca serve` has **no auth of its own**: the pairing code is the only credential.
  Reachability is the boundary (LAN + Netbird).
- Known only from a vendor blog (Contabo), **unverified**: the Linux build is an
  Electron AppImage; headless serve runs under `xvfb-run` with `libfuse2` + GTK libs;
  `orca serve --port 6768 [--pairing-address <addr>]`; plain HTTP, pairing URL printed at
  startup; ~4 GB RAM per concurrent agent. Phase 0 verifies all of this.
- Repo rules apply: no `Ingress`, no raw Secrets (seal), `${CLUSTER_DOMAIN}`, pinned
  tags, validate every manifest, docs to the routing file.

## Approaches (cluster access)

- **A. Reuse Hermes's MCP servers.** Open `kubernetes-mcp`, `flux-mcp`,
  `victoriametrics-mcp`, `gitea-mcp` ingress to the Orca pod. Agents get Hermes's
  operator powers (read all but Secrets; restart, scale, delete pods/Jobs, reconcile/
  suspend Flux); the Orca pod holds no write-capable cluster token.
- **B. Own ServiceAccount with write access, CLI in the pod.** Rejected: a write token
  sitting beside agent-run shell and open internet; a second RBAC surface.
- **C. A plus a read-only ServiceAccount for `kubectl`/`flux` in the pod.**

**Owner picked: A for MCP, C for CLI** — i.e. both: MCP servers for actions, read-only
CLI for diagnosis.

## Design (decided)

**Namespace** `orca`, app at `kubernetes/apps/orca/orca/` (+ `route/` if the route needs
its own substituting Kustomization, as Hermes does).

**Image** `kubernetes/images/orca/Dockerfile`: Debian/Ubuntu base; Orca Linux AppImage
at a pinned release (extracted with `--appimage-extract` if FUSE is unavailable in the
pod, which is likely); `xvfb`; git; Node + pinned Claude Code CLI; pinned `kubectl` and
`flux` binaries; `kubeconform` + the repo's validation deps so
`.agents/scripts/validate-manifests.sh` runs. Runs as non-root.

**Workload** app-template HelmRelease, one replica, `Recreate` strategy, control-plane
nodes (not llm-1). PVC on `nfs-client` for Orca's state dir and the worktrees/clones
(path from Phase 0), plus `HOME` so Claude Code's config persists.

**Resources (owner decision):** up to **4 concurrent agents**; memory **request low**
(builder picks from Phase 0's idle figure, e.g. ~512Mi) and **limit `4.5Gi`** for the
whole pod. Four agents at the vendor's ~4 GB each would not fit; Hermes measured
~250 MB per Claude Code process, so the limit is a bet on that figure. Exceeding it
OOM-kills the pod (sessions on the PVC survive). Cap concurrency at 4 in Orca if it
has a setting. CPU sized from Phase 0 (not Goldilocks).

**Access** HTTPRoute `orca.${CLUSTER_DOMAIN}` on `shared`/`gateway`, TLS from the
wildcard cert, A record via external-dns like other routes. **Fallback** if the apps
need raw TCP or a non-HTTP protocol: a pool-b LoadBalancer at `172.16.20.55` (widen
the pool, pin with `lbipam.cilium.io/ips`, update `design/docs/networking.md`). No
Keycloak, no Gatus login check beyond reachability.

**Gitea** new bot user `orca` with a token scoped to write `lucid-void/homelab` (and
other repos the owner adds), push branches + open PRs only; branch protection on `main`
unchanged. Token sealed, provided as a git credential and as the bearer for
`gitea-mcp` (which passes the caller's token through, so PRs and API actions show as
`orca`).

**Claude** `CLAUDE_CODE_OAUTH_TOKEN` sealed in `orca-claude-secret`: the **same** token
Hermes uses (owner decision). A leak from either pod means rotating it for both; usage
limits are shared on one plan. The owner supplies the value at sealing time (never read
from `hermes-claude-secret`). Claude Code's own tools, skills and the repo's `CLAUDE.md` stay
**on** — unlike Hermes, Claude Code is the agent here.

**MCP wiring** Claude Code's MCP config (baked or rendered into `$HOME`) lists the four
in-cluster servers at their `hermes` Service URLs `:8080`. Each MCP pod's
`CiliumNetworkPolicy` gets one extra ingress rule from
`k8s:io.kubernetes.pod.namespace: orca, app.kubernetes.io/name: orca` on `:8080`.
`kubernetes-mcp`/`flux-mcp` act as their own SA, so the audit log won't distinguish
Orca from Hermes calls; accepted.

**Read-only RBAC** ServiceAccount `orca` → ClusterRole `orca-readonly`: get/list/watch on
the same resource set `hermes-operator` reads (all groups **except `secrets`**, listed
explicitly since RBAC can't subtract), plus `pods/log`. No exec, port-forward, proxy,
or any write verb. Mounted token is what `kubectl`/`flux` use in-pod.

**Network policy** `CiliumNetworkPolicy` for the Orca pod: ingress on the serve port from
the Gateway (or `world` for the pool-b fallback) and kubelet probes; egress open to
`world` + `cluster` + kube-apiserver `:6443`; `egressDeny` the Talos API
(`:50000`/`:50001`) to nodes and `172.16.20.10-.14`, as the Hermes sandbox does.

**Docs** `design/decisions/orca.md` (current state, rules, verify), routing line,
`design/docs/services.md` inventory, Homepage tile, Gatus check.

## Phases

0. **Spike (throwaway, local or a scratch pod):** confirm `orca serve` runs headless in
   a container; protocol (HTTP + WebSocket vs raw TCP) and port; where it keeps state
   and worktrees; how the pairing code is issued and whether it survives restarts;
   whether `--pairing-address` must be the public hostname; memory per agent. Outcome
   picks HTTPRoute vs pool-b and fixes the PVC paths. If pairing goes through a
   stablyai cloud relay, that is **acceptable** (owner decision): egress is open
   anyway; record it in the decision file.
1. Image + workflow.
2. Namespace, Gitea user/token, sealed secrets, RBAC, PVC, HelmRelease, network
   policies (Orca + the four MCP edits), route.
3. Pair desktop + phone (LAN and Netbird); run an agent that reads cluster state via
   MCP and `kubectl`, and opens a PR on `homelab` as `orca`.
4. Docs.

## Left to the builder

PVC size, resource limits (from Phase 0), base image choice, Renovate regex for the
Orca release and Claude Code version, exact Homepage/Gatus wiring, whether the route
lives in its own Kustomization.
