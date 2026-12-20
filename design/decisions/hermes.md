# Hermes Agent

> **Status: Deprecated — 2026-12-20.** The owner deprecated Hermes Agent and it was
> removed from the cluster: `kubernetes/apps/hermes/` (gateway, sandbox, route, the
> four MCP servers, SearXNG, namespace `hermes`), `kubernetes/images/hermes-*`, the two
> GHCR build workflows, its Renovate rule and LiteLLM's `hermes` model alias are gone
> from git. Everything below is the **historical record** of what ran, not the
> implemented state; do not follow it to rebuild without a fresh owner decision.
>
> What survives outside git: the PVs behind `hermes-data` and `home-hermes-sandbox`
> (`nfs-client` reclaims with `Retain`, so they sit `Released` with their NFS data;
> find them with `kubectl get pv | grep hermes`); the `hermes` Keycloak/Gitea account and
> its Gitea token; the LiteLLM virtual key `hermes` (in LiteLLM's database); the
> Telegram bot; the public GHCR packages `lucid-void/hermes-agent` and
> `lucid-void/hermes-sandbox`. Hermes-only leftovers, the agent-sandbox controller and
> `litellm-openrouter-secret`, went in a follow-up PR; revoke the OpenRouter key by hand.
>
> Rollback: `git revert` the removal PR; Flux recreates everything, and the data comes
> back only if the `Released` PVs are rebound (clear their `claimRef`) or the NFS
> directories are copied into the new volumes.

**Was read before editing:** the paths above, now deleted, plus
`kubernetes/apps/agent-sandbox/`.

**Contents:** Current state · Owner setup · Rules · Verify

## Current state (historical, until 2026-12-20)

[Hermes Agent](https://hermes-agent.nousresearch.com) (Nous Research) runs in namespace
`hermes` as the owner's assistant and **cluster operator** (owner decision, 2026-12-03,
spec `docs/superpowers/specs/2026-12-03-hermes-cluster-operator-design.md`). It reads
the cluster through the Kubernetes, Flux and VictoriaMetrics MCP servers, takes
short-lived actions (restart, scale, delete a pod or Job, reconcile/suspend/resume Flux),
and lands every lasting change as a reviewed PR on `lucid-void/homelab`. It never
touches Talos. Every channel has the same tools (the owner revised an earlier
desktop-only split the same day):

- **Telegram** (a **dedicated** bot, not the alerts bot): the long-context personal
  assistant, on the default model (Nemotron free via LiteLLM).
- **Desktop app / `hermes.<domain>`**: the same agent, with the Claude provider picked
  for heavier homelab work.
- **Cron jobs**: the same tools, with no one there to approve anything (see Approvals).

It keeps memory, runs cron jobs, and writes code in **Gitea repos only**, by pushing
branches and opening PRs as the `hermes` user. The owner merges every PR. It has no
GitHub credentials. The homelab repo itself lives on Gitea now and reaches GitHub
only through Gitea's push mirror of `main` (`design/decisions/gitea.md`), so a Hermes
branch never leaves Gitea, but **a merged Hermes PR is public within seconds**.
A Hermes PR on `homelab` also runs its own workflow files on the Gitea Actions runner,
so Hermes can run commands there by editing `.gitea/workflows/` in a branch; the runner is
boxed for exactly that (unprivileged, no cluster credentials, egress only to Gitea and the
public internet, `design/decisions/gitea-actions.md`), and branch protection keeps the
job token from approving or merging.
GitHub access was designed (a machine-account PAT, a `main` ruleset and a domain tripwire
workflow, see the spec) and dropped before deploy.

Seven pods, split so that the one running commands holds nothing worth stealing and the
ones holding cluster power run no agent code:

| Pod | Holds | Reaches |
|---|---|---|
| `hermes` (gateway + desktop backend, app-template, image `ghcr.io/lucid-void/hermes-agent`) | Telegram token, LiteLLM key, Gitea token, sandbox SSH client key, dashboard login, Claude Code OAuth token | DNS, LiteLLM `:4000`, the four in-cluster MCP pods `:8080`, SearXNG `:8080`, sandbox `:2222`, `api.telegram.org`, `api.anthropic.com`, `mcp.context7.com`, Nous Portal (`portal`, `inference-api`, `welcome-api`.nousresearch.com), all `:443`; ingress `:9119` from the Gateway only |
| `hermes-sandbox` (`Sandbox` CR, agent-sandbox) | `hermes` Gitea token (git credential store), SSH host key | everything (`world`: internet and LAN; `cluster`: pods and Services) **except** the Kubernetes API and the Talos API (`egressDeny` on `:6443`, `:50000`, `:50001` to nodes, the API server and `172.16.20.10-.14`) |
| `gitea-mcp` (app-template) | nothing — HTTP mode passes the caller's bearer through to Gitea | DNS, Gitea `:3000` |
| `kubernetes-mcp` (app-template, kubernetes-mcp-server) | SA token `kubernetes-mcp` → ClusterRole `hermes-operator` | DNS, kube-apiserver |
| `flux-mcp` (app-template, flux-operator-mcp) | SA token `flux-mcp` → ClusterRole `hermes-operator` | DNS, kube-apiserver |
| `victoriametrics-mcp` (app-template, mcp-victoriametrics) | nothing | DNS, vmsingle `:8428` (it proxies alerts and rules to vmalert) |
| `searxng` (app-template) | its own cookie-signing key only | DNS, public internet `:80`/`:443` with private ranges (LAN, pod/service CIDRs) excluded; ingress `:8080` from Hermes only |

- **Cluster access** is the MCP servers only, never the sandbox. ClusterRole
  `hermes-operator` (`kubernetes/apps/hermes/kubernetes-mcp/app/rbac.yml`) reads every API
  group **except Secrets** (no verb at all) and may: delete pods and Jobs, evict pods,
  patch apps workloads and their `/scale`, patch Flux objects. Admission policy
  `hermes-operator-writes` holds those patches to restart/scale (`spec.replicas`, pod
  template annotations) and suspend/reconcile (`spec.suspend`, metadata). No exec, no
  port-forward, no Job create, no RBAC writes, no deletes of namespaces, PVs, PVCs or CNPG
  clusters. Lasting change is git.
- **Per channel:** `platform_toolsets` in `config.yaml`. Naming MCP servers there makes
  the list an allowlist. `cli` (the dashboard and Hermes Desktop), `telegram` and `cron`
  all list kubernetes, flux, victoriametrics, Context7 and gitea. Restricting a channel
  again takes more than dropping names from its list: a cron job's own
  `enabled_toolsets` may name a server, or by default inherits every enabled MCP server
  (`cron/scheduler.py`), so cron also needs a `pre_tool_call` block (git history has one in
  `lan-approval`, removed when the owner opened every channel).

- **Model:** `model.provider: custom` → LiteLLM `/v1`, model name **`hermes`**, an alias
  in LiteLLM's config pinned to an OpenRouter `<vendor>/<model>:free` id (zero price, so
  it cannot bill; key sealed in `litellm-openrouter-secret`). Keep the `:free` suffix —
  the bare id is the paid variant. Free models are rate-limited per day by OpenRouter.
  Hermes's network policy reaches no provider directly except **Nous Portal**, an
  opt-in second provider for one-off questions: sign in once from the desktop app
  (*Sign in with Nous Portal*), then `/model` to it per chat. Not `hermes login` over
  `kubectl exec`: that runs as root and leaves a root-owned `auth.json` the uid-10000
  gateway cannot rewrite. The OAuth tokens live in `/opt/data/auth.json` on the PVC, so
  they survive restarts; the default model stays `hermes` because `config.yaml` is
  re-rendered from git. Hermes sends its Nous token only to `inference-api` and
  `welcome-api` (its own allowlist), which with `portal` are the three FQDNs the policy
  opens. Hermes cannot read a context window for an alias and
  falls back to 256,000 (measured); set `model.context_length` once the model is chosen.
  Hermes refuses any model under 64,000 (`MINIMUM_CONTEXT_LENGTH`, enforced at startup),
  which is why the local CPU Qwen at 32K cannot drive it.
- **Claude (desktop sessions):** Nous's official **Claude Subscription plugin**
  (`claude-subscription-directsdk-experimental`) runs each turn through the real Claude
  Code CLI on the owner's Pro/Max plan, as a bare model client. Its native tools, skills
  and CLAUDE.md are disabled, so every tool call still goes through Hermes and the
  sandbox. Both the CLI and the plugin are baked into `kubernetes/images/hermes-agent/`
  (pinned version, pinned plugin sha). The `config` initContainer copies the plugin into
  `/opt/data/plugins` on every start. Hermes's plugin auto-update (on by default since
  v1.0.4, `plugins.auto_apply`) only moves git and catalog installs, ones with a row in
  `/opt/data/plugins/.install-metadata.json`; this copy has neither a row nor a `.git`,
  so Hermes lists it as a manual drop and never touches it. Installing the plugin from
  the desktop app's Plugins tab would make it a catalog install that does auto-update.
  Auth is `CLAUDE_CODE_OAUTH_TOKEN` from
  `hermes-claude-secret` (`seal-secrets.sh claude`). Plugin settings in `config.yaml`:
  `max_concurrent: 2` (about 250 MB per Claude Code process, sized into the 3Gi limit) and
  `extra_usage: stop` (never bill paid extra usage). Hermes has no per-channel default
  model, so pick the Claude provider in the desktop app's model picker; a chat keeps its
  pick.
- **Desktop app:** `HERMES_DASHBOARD=1` makes the image's s6 `dashboard` service run
  `hermes dashboard` on `:9119` beside the Telegram gateway, same `/opt/data`, same
  sandbox. It is what Hermes Desktop's *Remote gateway* talks to (REST plus the `/api/ws`
  chat socket). Route `hermes.<domain>` lives in its own `hermes-route` Kustomization so
  it can substitute the domain. Auth is the **password** provider
  (`hermes-dashboard-secret`: username, password, a stable session secret so restarts
  keep you signed in). Keycloak cannot gate it: the only OAuth provider Hermes ships is
  Nous Portal. A non-loopback bind refuses to start without a provider, and every API
  path answers 401 before sign-in (measured). Anyone signed in has the agent's full
  power, including reading its env, so the password is as sensitive as the Telegram
  account. Settings changed in the app are lost on restart, like `/model`.
- **Web search:** `web_search` → bare SearXNG (`SEARXNG_URL`, JSON format on, limiter
  off — no Valkey, one client). `web.search_backend: searxng` is **pinned**: autodetect
  ranks the Nous Firecrawl gateway (live whenever a Nous Portal login exists) above
  SearXNG, and `firecrawl-gateway.nousresearch.com` is not in the policy, so an
  unpinned search hangs. `keyless_fallback: false` for the same reason (it retries on
  public free tiers). No page reading: `web_extract` has no backend this pod can reach,
  and the `native` extractor would need internet egress from the gateway. Results are
  unfiltered — no prompt-injection scrubbing; manual approvals are the guard.
- **Terminal:** `terminal.backend: ssh` to `hermes-sandbox.hermes.svc:2222` (the
  `Sandbox`'s headless Service). Shell commands, file tools **and `execute_code` scripts**
  all run there (checked in v0.23.4's `code_execution_tool.py`). The sandbox image is
  Debian slim with a **non-root sshd** on 2222 (key-only, `AllowUsers agent`, no
  forwarding), git, mise, Python, Node, and pinned kubectl, flux, helm, kubeseal,
  kubeconform and kustomize for offline repo work (render, validate, seal); read-only
  root, all capabilities dropped, no cluster token.
- **Approvals:** no prompts for normal work (owner decision). The mechanism:
  - `mode: manual` stays, because `mode: off` (and `/yolo`) bypasses **plugin** approval
    rules too (`tools/approval.py` `_run_approval_gate`), which would kill the LAN rule.
  - Every built-in dangerous pattern is pre-approved instead: the `config`
    initContainer appends a `command_allowlist` of every `DANGEROUS_PATTERNS`
    description, read from the image (`config/render_allowlist.py`), to
    `/opt/data/config.yaml`. Pattern keys match whole commands, pipes and chains
    included; command-text globs would not.
  - The `lan-approval` plugin (`config/lan-approval/`, a `pre_tool_call` hook) scans
    every string in a tool call's arguments. A `172.16.20.x` address asks the owner, with
    an "always" grain per address. In cron it **blocks** instead, because
    `cron_mode: approve` would otherwise wave it through. A hostname that resolves to
    the LAN does not match; the owner accepted that.
  - What still prompts: that LAN rule, a command Hermes's scanner could not fully read,
    and skill writes. Hardline floors (`rm -rf /` and the like) and the short
    `approvals.deny` list (Talos, metadata IP, force/mirror/delete pushes, pushes to
    `main`) block in every mode.
  - `approvers: []` (the Telegram allowlist admits only the owner). Memory writes are
    automatic.
- **Config is rendered from git on every start:** the `config` initContainer installs
  `config/config.yaml` into `/opt/data`, so `/model`,
  "Always Approve" and `hermes config set` are lost on restart — edit the file in git.
  It installs `config/SOUL.md` the same way: the stock Nous persona, where the repos
  live (Gitea, clone into `/home/agent/<repo>` over the in-cluster URL, PRs through the
  Gitea tools, no domain in `homelab`), and the operator workflow:
  1. look at live state first;
  2. take short-lived actions only through MCP;
  3. land every lasting change as a branch;
  4. have a reviewer subagent check it against `AGENTS.md` and the routed design file;
  5. open a PR the owner merges;
  6. watch the reconcile.

  Design questions go to the owner before any code is written. No secret material; short
  cluster replies on Telegram; cron jobs report rather than fix. Without SOUL.md the agent never clones anything (nothing
  is pre-cloned in the sandbox), and small models answer "no repo found". Edit it in git;
  a change made from the app is lost on restart.
- **State:** `hermes-data` PVC (`nfs-client`) at `/opt/data`: memories, `state.db`
  (journal mode pinned `delete` for NFS), sessions, cron jobs, skills.
- **Server-side gates (configured by hand, the real enforcement):** the `hermes` Gitea
  user is a non-admin SSO account, a *Write* collaborator only on the repos chosen for it,
  and branch protection on each one's `main` keeps it out of `main`.

## Owner setup

Done by hand, once, before the first deploy. Everything sealed goes through
`kubernetes/apps/hermes/seal-secrets.sh`, which prompts with hidden input.

1. **Telegram:** create a new bot with @BotFather; note your numeric user id.
2. **LiteLLM:** add a `model_name: hermes` entry to
   `kubernetes/apps/ai/litellm/app/config-configmap.yml` pointing at the external model
   (provider key sealed into `litellm-secret`), then mint a virtual key allowed only
   `hermes`: `POST /key/generate` with `{"models": ["hermes"], "key_alias": "hermes"}`.
3. **Gitea, through Keycloak:** the `hermes` Gitea account is an SSO account like every
   other (Gitea allows only external registration).
   1. Keycloak `homelab` realm → Users → Add user: username **`hermes`** (fixed in
      `seal-secrets.sh`), an email address you own that no other Gitea account uses,
      *Email verified* on. Credentials → set a long password, *Temporary* off; keep it
      in your password manager. Hermes never gets this password.
   2. Groups → join **`/gitea/user` only**. Not `/gitea/admin` (the admin flag follows
      `gitea_roles` at each login), and no other group: every other client's
      browser-flow gate then refuses it.
   3. In a private window, sign in to Gitea with Keycloak as `hermes`. If Keycloak asks
      for OTP setup, do it and store the seed with the password. If Gitea offers a
      registration form, keep the username `hermes`.
   4. As `hermes`: Settings → Applications → generate a token with
      `write:repository`, `write:issue`, `read:user`. That token is `GITEA_TOKEN`.
   5. As yourself: add `hermes` as a *Write* collaborator on the chosen repos only, and
      protect `main` on each (no direct push, PR required, 1 approval, `hermes` not in
      the push/merge whitelist).
4. **Seal:** `kubernetes/apps/hermes/seal-secrets.sh`, commit both `*-sealed.yml`. Then
   `kubernetes/apps/hermes/seal-secrets.sh dashboard` for the desktop-app login; it
   writes only `hermes-dashboard-sealed.yml` and rotates nothing.
5. **Image:** push `.github/workflows/hermes-sandbox.yml` yourself (agent sessions have
   no `workflow` scope), run the image build, and make the
   `ghcr.io/lucid-void/hermes-sandbox` package **public** (new GHCR packages start
   private and the cluster has no pull secret). Do the same for
   `.github/workflows/hermes-agent.yml` and the `ghcr.io/lucid-void/hermes-agent` package.
6. **Claude:** on your own machine, `claude setup-token` (Pro/Max login), then
   `kubernetes/apps/hermes/seal-secrets.sh claude` and paste the token; commit
   `hermes-claude-sealed.yml`. It writes only that file. The gateway does not start
   without it (app-template strips `optional`). In the desktop app, pick the *Claude
   Subscription DirectSDK* provider for operator chats.

## Rules

- **Never give the sandbox anything from the Hermes pod's secret** — the split is the
  whole design. The sandbox may hold only credentials whose reach is capped server-side.
- **Never set `terminal.sync_back_max_bytes` above 0** — Hermes pushes its skills into
  the sandbox and by default syncs changed files back into `/opt/data`; that would let
  anything running in the sandbox rewrite a skill the agent then follows. At 0 every
  sync-back logs `cap 0 … skipping extraction` and applies nothing.
- **Never add `postBuild.substituteFrom` to the `hermes` Kustomization** — `config.yaml`
  carries `${GITEA_TOKEN}`-style references that Hermes expands itself; Flux would
  substitute them with empty strings.
- **Never use the Docker terminal backend** — Talos has no Docker socket, a DinD sidecar
  needs `privileged`, and Hermes skips approvals on every container backend.
- **Never give gitea-mcp a token** — HTTP mode is credential passthrough; a static
  `GITEA_ACCESS_TOKEN` would let anything that reaches the pod act as that user.
- **`GITEA_TOOLS` is the tool allowlist, enforced server-side** — add a tool there, not in
  Hermes. `pull_request_write` includes `merge`; branch protection is what stops it.
- **The Hermes image must start as root** — s6-overlay remaps and chowns `/opt/data`,
  then runs the gateway as uid 10000. Starting as 10000 or any other uid fails in
  `stage2-hook.sh`. The capability set in the HelmRelease is the measured minimum
  (`CHOWN DAC_OVERRIDE FOWNER SETUID SETGID KILL`, `allowPrivilegeEscalation: false`).
- **A `Sandbox` podTemplate change does not roll the pod** — after bumping the sandbox
  image, delete the pod (`kubectl -n hermes delete pod hermes-sandbox`); the controller
  recreates it and the `home` PVC survives.
- **A Hermes bump is an image rebuild** — the gateway runs
  `ghcr.io/lucid-void/hermes-agent`, not `nousresearch/hermes-agent`. Bump
  `HERMES_VERSION` in `kubernetes/images/hermes-agent/Dockerfile` and `IMAGE_VERSION` in
  `.github/workflows/hermes-agent.yml`, merge, wait for the build, then bump the tag in
  the HelmRelease. Re-check the plugin's `requires_hermes` and the Claude Code version
  floor for the model aliases (README) at the same time. A Renovate PR that moves only
  `HERMES_VERSION` rebuilds and overwrites the **live** tag on merge (v0.23.5 and v0.23.6
  both did), so add the `IMAGE_VERSION` bump to its branch before merging.
- **`render_allowlist.py` imports Hermes internals** — `DANGEROUS_PATTERNS` moved from
  `tools/approval_detection.py` to `approval/detection/patterns.py` in v0.23.6. The
  initContainer runs under `sh -e`, so a failed import there stops the pod from starting.
  On a bump, run the script once against the new upstream image
  (`docker run --rm --entrypoint /opt/hermes/.venv/bin/python -v <config dir>:/config:ro
  nousresearch/hermes-agent:<tag> /config/render_allowlist.py`).
- **On a Hermes image bump, copy `_config_version`** — boot the new image once, read
  `_config_version` from `/opt/data/config.yaml`, put it in `config/config.yaml`; otherwise
  Hermes migrates (rewrites) the rendered file on every boot.
- **Never set `approvals.mode: off`, and never toggle "Approvals: off" or `/yolo` in the
  app** — that bypasses plugin approval rules, and with them the LAN rule. "No prompts"
  comes from the rendered `command_allowlist`.
- **Never put `command_allowlist` in git's `config.yaml`** — the initContainer appends it;
  a second key makes the rendered YAML invalid or one silently wins.
- **Never give the sandbox a cluster token** — Telegram and cron share it, and its egress
  is open. Cluster access stays with the MCP pods, bounded by `hermes-operator` and
  `hermes-operator-writes`.
- **Never grant `hermes-operator` exec, port-forward, Job create or Secret reads** — exec
  into a Flux or sealed-secrets controller pod reads a cluster-admin token or the sealing
  key; a Job may run as any service account in its namespace. Widening a patch rule
  means widening `hermes-operator-writes` deliberately, too.
- **A new CRD API group is invisible to Hermes until it is added to `hermes-operator`** —
  the read rule lists groups one by one, because `apiGroups: ["*"]` would include core
  Secrets.
- **A new MCP server goes into every channel's `platform_toolsets` list** — the lists are
  allowlists, so a server missing from one is missing in that channel. Each runs in its
  own pod with its own NetworkPolicy, never as a stdio subprocess of the gateway.
- **Flux RBAC names resources, never `"*"`** — in RBAC, `"*"` also matches `*/status`, and
  a patched source `status.artifact.url` makes a Flux controller fetch and apply anything
  as cluster-admin. For the same reason the admission policy matches Flux `*/*` and
  refuses subresources.
- **Rotating the sandbox host key breaks the gateway's `known_hosts`** — Hermes uses
  `StrictHostKeyChecking=accept-new` with `~/.ssh/known_hosts` on `hermes-data`. After
  re-running `seal-secrets.sh`, delete `/opt/data/.ssh/known_hosts` in the gateway pod.
- **"Unrelated to the task" is not enforced for cron jobs** — Hermes's `cron_mode` is
  binary. The stand-ins are each job's prompt stating its scope, every job delivering to
  Telegram, lan-approval blocking LAN addresses, branch protection, and the cluster
  role's limits. A job reading untrusted input (feeds, issues, pages) can be
  prompt-injected into any command inside the sandbox, which has open egress, and into
  any short-lived cluster action the role allows (restart, scale, delete a pod,
  suspend a Flux object). Nothing it can do there outlives a Flux reconcile, but a
  suspend stays until someone resumes it.
- **The sandbox's network is open by owner decision** — `world` and `cluster`, with only
  the Kubernetes and Talos APIs denied. Keep the `egressDeny` entries: they are what
  keeps Talos out of reach.
- **gitea-mcp needs `command: ["/app/gitea-mcp"]`** — the image sets only `CMD`, no
  `ENTRYPOINT`, so `args` alone replace the binary and the pod fails with
  `exec: "-t": executable file not found`.
- **Hermes parks an MCP server it cannot reach at boot** — `failed initial connection
  after 3 attempts, parking` in `/opt/data/logs/errors.log`, and the Gitea tools stay
  missing until the gateway restarts (`kubectl -n hermes rollout restart deploy/hermes`).
  Expect it on a cold start, when an MCP pod comes up after Hermes.
- **`TERMINAL_CWD does not exist: /home/agent` in the gateway log is harmless** — Hermes
  checks the path on its own filesystem; with the SSH backend commands still run in
  `/home/agent` on the sandbox.
- **Never give the sandbox a GitHub token** — this repo is public and the domain is
  private; one pushed commit containing it is public at once. Re-adding GitHub means the
  spec's machine account, `main` ruleset and domain tripwire together, not a PAT alone.
- **Review a Hermes PR on the homelab repo for the domain before merging** — merging into
  Gitea `main` is publishing to GitHub, and no scan runs between the two.

## Verify

```sh
# gateway connected and its policy loaded
kubectl -n hermes logs deploy/hermes | grep -E "telegram|Gateway"
kubectl -n hermes get cnp
# desktop backend: gated, password provider offered
curl -s https://hermes.<domain>/api/status | jq '.auth_required, .auth_providers'
# the sandbox: Ready; internet and LAN open; Kubernetes and Talos APIs closed
kubectl -n hermes get sandbox hermes-sandbox
kubectl -n hermes exec hermes-sandbox -- sh -c 'curl -sm5 -o /dev/null -w "%{http_code}\n" https://example.com'
kubectl -n hermes exec hermes-sandbox -- sh -c 'curl -sm5 -o /dev/null -w "%{http_code}\n" http://172.16.20.2:5000'
kubectl -n hermes exec hermes-sandbox -- sh -c 'curl -sm5 -k https://172.16.20.10:6443 || echo blocked'
kubectl -n hermes exec hermes-sandbox -- sh -c 'curl -sm5 -k https://172.16.20.11:50000 || echo blocked'
kubectl -n hermes exec hermes-sandbox -- sh -c 'git ls-remote http://gitea-http.gitea.svc.cluster.local:3000/<owner>/<repo>.git HEAD'
# the operator role: reads all but Secrets, no exec, no namespace deletes
for v in "get secrets -A" "create pods/exec -n media" "delete namespace media" \
         "create jobs -n flux-system" "patch deployments -n media" "get pods/log -n media"; do
  echo "$v: $(kubectl auth can-i $v --as=system:serviceaccount:hermes:kubernetes-mcp)"
done   # expect no, no, no, no, yes, yes
# MCP pods up and connected; plugins loaded
kubectl -n hermes get pods
kubectl -n hermes exec deploy/hermes -c app -- grep -iE "mcp|plugin" /opt/data/logs/errors.log | tail
```

Desktop app: Settings → Gateways → Remote gateway → `https://hermes.<domain>` → Sign in →
Save and reconnect; **Test** must pass both the HTTP and the WebSocket leg. Then, on the
Claude provider:
- "show failing pods" answers from the Kubernetes MCP;
- "get secret X" is refused;
- "restart <harmless deployment>" works, and "change its image" is refused by the
  admission policy;
- `curl http://172.16.20.2` asks for approval.

In Telegram: a plain question gets an answer; asking about failing pods answers from the
Kubernetes MCP; `rm -rf ~/x` runs without asking; asking it to push to a protected `main` in Gitea
fails.
