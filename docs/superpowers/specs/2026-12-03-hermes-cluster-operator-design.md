# Hermes as cluster operator — design

Date: 2026-12-03. Supersedes the guard-rail parts of
`2026-11-27-hermes-agent-design.md`. Implemented state goes to
`design/decisions/hermes.md`.

## Intent

The owner is moving day-to-day homelab management off this host (Claude Code + herdr)
and into Hermes Agent running in the cluster. From the desktop app, Hermes should run
cluster work end to end: read logs and state, take short-lived actions, and prepare every
lasting change as a branch and PR on the homelab repo in Gitea. The owner merges. The
owner is needed for design decisions and merges. Everything else follows the existing
cluster design (`AGENTS.md`, `design/`).

Two channels, two jobs:

- **Telegram:** the owner's long-context personal bot (questions, schedules, reminders),
  on **Nemotron free** through the existing LiteLLM `hermes` alias. It has **no cluster
  access**.
- **Desktop app / web (`hermes.<domain>`):** homelab management, driven by **Claude**
  through the owner's Claude Code subscription and the Claude Code CLI.

## Goals

1. From the desktop app, Hermes can inspect and operate the Kubernetes and Flux layers
   through a Kubernetes MCP server, and edit and validate the repo with the same CLIs
   this host uses.
2. No per-command approval prompts and no broad deny list for normal work.
3. Sandbox egress opens up (internet, LAN, in-cluster services), so curl, page fetching
   and downloads just work.
4. Claude becomes a provider for homelab work. Nemotron stays the default model for
   Telegram and the background.

## Non-goals

- **Talos.** No `talosctl`, no talosconfig, no route to the node API (`:50000`/`:50001`).
  Hermes runs on the cluster it would be managing, so the owner keeps the node OS
  (reboots, upgrades, etcd).
- **Self-merge.** Hermes pushes branches and opens PRs only. The owner merges. Gitea
  branch protection on `main` stays as it is today.
- No GitHub credentials, as before.
- No Docker or privileged terminal backend.

## Anti-goals (failure even if it "works")

- Secret material (Secret `data`, decrypted SOPS, plaintext passwords) ends up in a
  transcript. With Claude as the provider, transcripts leave the house.
- Hermes changes config imperatively (`kubectl apply`/`edit`/`patch` of anything Flux
  owns) instead of going through git.
- Hermes takes the cluster or itself down in a way Flux cannot bring back (namespaces,
  PVCs, CNPG clusters, flux-system).
- Content that a Telegram chat or cron job reads (feeds, pages, issues) turns into
  cluster actions.

## Decided by the owner

- Telegram is the personal bot on Nemotron. The desktop app and web handle homelab
  management on Claude.
- Hermes handles everything at the Kubernetes and Flux level: logs, starting, stopping
  and removing services. Config changes and new services go through the Flux repo.
- No Talos management.
- The sandbox firewall is removed for web search, curl and the like. **The LAN stays
  reachable**, but any command containing a `172.16.20.` address waits for the owner's
  approval.
- Telegram and cron are fully cut off from the cluster.
- No self-merge: Hermes only pushes branches and opens PRs on Gitea.
- Claude comes in through the Claude Code CLI. The owner has confirmed that path works.

## Design

### 1. Cluster access: MCP only, desktop only

- **No cluster token in the sandbox.** The sandbox is shared by every channel and cron
  job, and it now has open egress, so it keeps `automountServiceAccountToken: false`.
- **`kubernetes-mcp`**, a new app in `hermes`, runs `containers/kubernetes-mcp-server`
  over HTTP. It is the only path to the API server. ServiceAccount `kubernetes-mcp` is
  bound to ClusterRole `hermes-operator`.
- **Desktop only:** the MCP server is enabled for the dashboard/desktop platform and
  disabled for Telegram and cron.
  - If Hermes v0.23.4 (or a newer pinned version) can't scope an MCP server per platform,
    the fallback is a second Hermes deployment for the desktop app. It would have its own
    sandbox and data PVC, with the MCP server, and the Telegram instance would have none.
    *Builder: verify first. The fallback changes the PR plan.*
- **Other MCP servers, chosen by the owner:**

  | Server | App in `hermes` | Gives the agent | Credentials | Channels |
  |---|---|---|---|---|
  | kubernetes-mcp | `kubernetes-mcp` (`containers/kubernetes-mcp-server`) | pods, logs, events, restart, scale, exec | SA `kubernetes-mcp`, bound to `hermes-operator` | desktop only |
  | Flux MCP | `flux-mcp` (`flux-operator-mcp`, ControlPlane) | Flux object status and dependency trees, reconcile/suspend/resume, controller logs, Flux docs search | SA `flux-mcp`, bound to `hermes-operator` | desktop only |
  | VictoriaMetrics MCP | `victoriametrics-mcp` (official `mcp-victoriametrics`) | MetricsQL queries, alerts and rules, metric exploration | none: queries `vmselect`, and `vmalert` for alerts | desktop only |
  | Docs (Context7) | none: the hosted remote MCP at `mcp.context7.com` | current upstream docs for charts, apps and libraries | none, or a free API key if rate limits bite | desktop and Telegram |
  | gitea-mcp | existing | repos, PRs, issues, CI status | passthrough, unchanged | unchanged |

  - **Flux MCP:** this cluster's Flux is a classic `flux bootstrap`, not the Flux
    Operator. *Builder: confirm the tools in use work without a `FluxInstance`.* Disable
    any tool that reads Secrets, or keep it unable to do so through the role. Flux
    operations go through this server, not through hand-built annotation patches.
  - **VictoriaMetrics MCP:** read-only by nature. Point it at the vm-stack's `vmselect`
    (or single-node) service. *Builder: read the service names from
    `kubernetes/apps/monitoring/vm-stack/`.*
  - **Context7:** a hosted, external service, and the only MCP not scoped to the desktop.
    It can see nothing in the cluster, and the agent sends it only library names and
    questions. *My call.* If Hermes needs per-server allowlisting by channel to do this,
    desktop-only is acceptable too.
  - All MCP pods run with app-template defaults like gitea-mcp: non-root, read-only
    root, all capabilities dropped, pinned image tags.

### 2. ClusterRole `hermes-operator`

Explicit rules, no `"*"` on API groups. The role grants:

- **Read** (get/list/watch) on every resource in every group **except `secrets`**,
  including `pods/log` and events.
- **Short-lived actions:**
  - delete/evict pods;
  - `pods/exec` and `pods/portforward` (diagnostics);
  - patch/update on `deployments`, `statefulsets`, `daemonsets`, including `/scale` and
    rollout restarts;
  - delete on `jobs`;
  - create on `jobs` (for running a CronJob now);
  - patch on Flux `kustomizations`, `helmreleases`, `gitrepositories`, `ocirepositories`
    and `helmrepositories` (reconcile annotation, suspend/resume).

It never grants:

- any verb on `secrets`;
- `escalate`, `bind`, `impersonate`;
- create on `serviceaccounts/token`;
- write on RBAC objects;
- delete on `namespaces`, `persistentvolumes`, `persistentvolumeclaims`,
  `clusters.postgresql.cnpg.io`;
- any write in `flux-system`, so the role must not include it in namespaced grants;
- create/update of workloads in general. That goes through git.

**Honest limit:** `pods/exec` into a pod that mounts a Secret still exposes the values.
The SOUL.md rule is what covers that. The RBAC removes the easy and the escalation paths.

The MCP server's own denied-resources setting also lists `secrets`.
*Builder: confirm the option name for the pinned version.*

### 3. Tooling in the sandbox (no cluster access)

Bake pinned `kubectl`, `flux`, `helm`, `kubeseal` and `kubeconform` into the sandbox
image so `.agents/scripts/validate-manifests.sh`, `kustomize build`/`flux build` and
`kubeseal --cert kubernetes/flux/pub-cert.pem` work offline against the repo. They have no
kubeconfig and no token. Bump the image tag, then recreate the pod (a podTemplate change
does not roll it).

### 4. Network

- **Sandbox CiliumNetworkPolicy**, rewritten:
  - Egress allows `world` (internet and LAN) and `cluster` (in-cluster pods and
    services). It does **not** allow `kube-apiserver`, because the sandbox has no token
    and no need for it.
  - An `egressDeny` blocks the nodes' Talos API and the Kubernetes API from the
    sandbox: entities `host`, `remote-node` and `kube-apiserver`, ports `50000`, `50001`
    and `6443`, plus the CIDRs `172.16.20.10-.14` for the same ports if the entities don't
    cover the VIP and node IPs. *Builder: verify with `nc` from the pod.*
  - DNS stays on the Cilium DNS proxy rule. Ingress is unchanged.
- **kubernetes-mcp and flux-mcp:** ingress on the MCP port from the Hermes gateway only.
  Egress DNS and `kube-apiserver`.
- **victoriametrics-mcp:** ingress from the Hermes gateway only. Egress DNS, and the
  vm-stack query and alert services in `monitoring`.
- **Gateway policy:** stays tight. Add the three MCP pods, `mcp.context7.com:443`, and the Anthropic hosts
  the Claude Code CLI needs (`api.anthropic.com`, plus whatever it measurably calls for
  auth and refresh). *Builder: measure, don't guess.*

### 5. Models

- **Default** stays `hermes` (LiteLLM → Nemotron free) for Telegram, cron and auxiliary
  work.
- **Claude** comes through the Claude Code CLI, via Nous's Claude Subscription plugin.
  - The gateway image gets the pinned `claude` CLI, through a derived image or the
    plugin's install path. *Builder: pick one.*
  - Auth is a long-lived `CLAUDE_CODE_OAUTH_TOKEN` from `claude setup-token`, run by the
    owner and sealed into `hermes-secret` through `seal-secrets.sh`.
  - **Claude Code's built-in tools are disabled** (Bash, Read, Write, Edit, WebFetch and
    so on) through the CLI's allowed/disallowed-tools settings. The CLI runs inside the
    gateway pod, which holds the Telegram, Gitea, dashboard and Claude credentials. Every
    command must still go to the sandbox through Hermes's own tools. *Builder: verify it
    by asking a Claude session to `cat /proc/self/environ`. It must run in the sandbox,
    not the gateway.*
- **Desktop defaults to Claude** if Hermes supports a per-platform default model. If it
  doesn't, the owner switches with `/model` per desktop session, and that gets
  documented. If the fallback second deployment from section 1 is used, its default model
  is simply Claude.

### 6. Approvals

- **Mode:** no prompts for normal work. Use the Hermes mode that runs everything
  without asking, for chats.
- **LAN trigger:** a terminal command, `execute_code` script or file write whose text
  contains `172.16.20.` waits for the owner's approval in the channel it came from. Cron
  jobs get an automatic deny, because nobody is there to approve.
  - If Hermes config can't express "ask on this pattern", build a `pre_tool_call` plugin
    and ship it through the config initContainer, like SOUL.md.
  - Known hole, accepted: a hostname that resolves to the LAN does not trigger it.
- **Deny list**, trimmed to: `talosctl*`, `git push` with `--force`, `-f`, `--mirror`,
  `--delete` or to `main`, the `rm -rf /` and `rm -rf ~` entries, and `*169.254.169.254*`.
  Drop `kubectl*`, `helm *` and `flux *`: those tools have no credentials in the sandbox
  anyway.
- `skills.write_approval: true` and `terminal.sync_back_max_bytes: 0` stay, for the
  existing reasons.

### 7. PR workflow (SOUL.md)

1. Read `AGENTS.md` and the file it routes to before changing anything.
2. Branch, make the change, and run `validate-manifests.sh` on each changed manifest.
3. Update the routed design doc in the same branch.
4. Spawn a reviewer subagent with the diff, the `AGENTS.md` hard rules and the routed
   design file. Fix any blocking findings before opening the PR, and put the reviewer's
   verdict in the PR description. This is a quality pass, not a gate. *My call.*
5. Push and open the PR with the Gitea tools. **Never merge.** Report the PR link.
6. After the owner merges, watch Flux reconcile through kubernetes-mcp and report.

A design question stops the work before any code is written and goes to the owner:
a new pattern, a trade-off, anything `design/` doesn't cover.

Other rules for SOUL.md:

- kubernetes-mcp is for diagnostics and the short-lived actions in section 2. Config is
  never applied directly.
- Never read or print secret material (the `AGENTS.md` list). For a new secret:
  - values Hermes can generate are generated in the sandbox and piped straight into
    `kubeseal`, never echoed;
  - values only the owner has are left to the owner: Hermes writes the seal command or
    script for the owner to run.
- Never write the real domain into the repo.
- In Telegram: no cluster work. Point the owner to the desktop app.
- Replace the "no route to the cluster API, the NAS or the wider internet" line with the
  new reach.

### 8. Docs

- Rewrite `design/decisions/hermes.md` to the implemented state: the pod table (adding
  kubernetes-mcp), the rules and the verify steps. Today's verify steps assert the
  sandbox is blocked from the internet and the NAS, which flips.
- Update `design/docs/services.md` if it lists Hermes.

## Left to the builder

- Exact Hermes config keys: approvals mode, per-platform MCP and model scoping, the
  pattern-approval hook. Check against the pinned version's source and bump the image if
  a needed feature is newer.
- The kubernetes-mcp-server version, its flags and its denied-resources syntax.
- The flux-operator-mcp and mcp-victoriametrics versions, their transport flags
  (HTTP/streamable) and their read-only or tool-disable options.
- How the `claude` CLI gets into the gateway image, its disabled-tools settings, and the
  measured Anthropic egress.
- How to split the work into PRs. Suggested order:
  1. sandbox tools and network;
  2. ClusterRole and kubernetes-mcp, then flux-mcp, victoriametrics-mcp and Context7;
  3. approvals and SOUL;
  4. Claude provider;
  5. docs.

## Verify

- **From the sandbox:**
  - `curl https://example.com` and `curl http://172.16.20.2` connect;
  - `nc -z 172.16.20.11 50000` and `nc -z 172.16.20.10 6443` are blocked;
  - `validate-manifests.sh` runs.
- **Desktop app, on Claude:** "show failing pods" works through MCP. "Get secret X"
  is refused (forbidden). "Restart Jellyfin" works. "Delete namespace X" is forbidden.
- **Desktop app, Flux and metrics:** "why is Kustomization X not ready" answers from the
  Flux MCP. "Reconcile X" works. "Memory use of Jellyfin over 24h" and "what alerts are
  firing" answer from VictoriaMetrics. "Latest app-template values for persistence"
  answers from Context7.
- **Telegram:** a cluster request has no Kubernetes, Flux or VictoriaMetrics tools
  available. Context7 works.
- **LAN trigger:** a command with `172.16.20.` asks for approval. In a cron job, the same
  command is denied.
- **End to end:**
  1. A desktop request for a harmless config change produces a branch and a PR with the
     reviewer verdict.
  2. The owner merges.
  3. Hermes reports the reconcile.

## Changes during implementation

Recorded so the spec and the build agree; `design/decisions/hermes.md` is authoritative.

- **RBAC narrower than §2:** no `pods/exec`, no `pods/portforward`, no Job create. Exec
  into a Flux or sealed-secrets controller reads a cluster-admin token or the sealing key,
  and a Job may name any service account. A ValidatingAdmissionPolicy
  (`hermes-operator-writes`) holds workload patches to replicas and pod-template
  annotations, and Flux patches to `spec.suspend` and metadata.
- **Approvals (§6):** `mode: off` also bypasses plugin rules, so the LAN rule would never
  ask. Instead, `mode: manual` stays on and every built-in dangerous pattern is
  pre-approved through a `command_allowlist` rendered from the image at start.
- **Per-channel scoping (§1):** native `platform_toolsets` MCP allowlists (`cli` for
  desktop). The fallback second deployment was not needed.
- **Models (§5):** Hermes has no per-channel default model. Desktop chats pick the Claude
  provider in the model picker and keep it. Built-in Claude Code tools are disabled by
  the plugin itself.
- **Telegram** keeps gitea-mcp as well as Context7, as before.
- **Cron and the cluster:** `platform_toolsets.cron` does not bind cron jobs: a job's own
  toolset list can name, or by default inherit, every MCP server. The lan-approval plugin
  therefore also blocks the cluster MCP tools in cron, so no second deployment is needed.
- **Flux patch RBAC** names resources: `"*"` would include `*/status`, a cluster-admin
  path through the source artifact URL.
