# Local LLM

**Contents:** Current state · Clef (decision model) · Rules · Verify

**Read before editing:** `kubernetes/apps/ai/`, `kubernetes/apps/monitoring/ai-monitoring/`

## Current state

`Qwen3.6-35B-A3B` Q8_0 (**34.4 GiB**, effectively lossless) served by `llama.cpp` behind
`llama-swap`, on the dedicated worker `llm-1`, tainted `workload=llm:NoSchedule`. Runs
with `--threads 6`, matching the host's 6 P-cores. `LiteLLM` routes requests at
`llm.<domain>`; `Open WebUI` is the chat UI at `chat.<domain>`. Namespace `ai`,
no PSA label (cluster-default `baseline`).

Served as two LiteLLM model names on one process, one copy of the resident weights:
`local-smart` (thinking on) and `local-fast` (`enable_thinking: false` pushed into the
chat template via `extra_body`). Neither is a separate model or uses extra memory.

Measured decode: **8.4–8.9 tok/s**. Thinking cost on the same trivial prompt: `local-smart`
572 chars / 152 reasoning tokens (~18s) vs `local-fast` 0 / 2 (~0.2s) — the overhead is
per turn, so it compounds across a tool-calling loop. **Coding agents use `local-fast`.**

Vision is not deployed. The model is itself multimodal, so adding it later is one
`--mmproj` flag, not another model.

**Inkling 2 Mini was tried and rejected (2026-11-27, #390, reverted).** At unsloth
`UD-Q4_K_M` it decoded at 7.5 tok/s, slower than this Qwen Q8. It is a looped MoE (layers
6–17 run three times per token, ~5.4B effective active against Qwen's 3B), so on a CPU-only
node it loses even at 4-bit. Its DSpark drafter made it slower still (5.2–6.7 tok/s, 28%
acceptance), and `reasoning_effort: "none"` does not stop it thinking; that needs
llama-server's per-request `thinking_budget_tokens: 0`. Only revisit with a GPU on `llm-1`.

`--ctx-size` is `32768`. Embeddings model is `nomic-embed-text-v1.5` Q8_0, served as
`local-embed`. Client configs (e.g. opencode) must declare `context: 32768`, not the
128K target — the server truncates silently past what it was actually started with.

Open WebUI reads OIDC config from the sealed `openwebui-oidc-secret`; its Kustomization
has `dependsOn: keycloak-clients`. **`OAUTH_MERGE_ACCOUNTS_BY_EMAIL` defaults to
`false`**, so on an IdP change Open WebUI orphans the existing account and silently
creates a new empty one rather than failing.

## Clef (decision model)

`clef` in `ai` runs Cloudflare's open `clef-flash` (Apache 2.0) on CPU on `llm-1`, reached at
`clef.ai.svc.cluster.local:8080`. It is **not** a `llama-swap` model and **not** behind LiteLLM:
Clef is a Qwen backbone plus a trained `joint_head` and custom code, and it answers with one
probability per option in a single forward pass (no text generation). The only client is the
Telegram bot (`design/decisions/telegram-bot.md`).

## Rules

- **Never raise `--ctx-size` without reading `KV self size` from a fresh boot log
  first** — it pre-allocates the entire KV cache at startup and `llama-swap` runs with
  no memory limit, so an oversized value takes the *node*, not the pod.
- **No memory limit on `llama-swap` is deliberate** — `llama.cpp` mmaps the GGUF, so
  those pages count as reclaimable page cache; a limit near the working set does not
  OOMKill cleanly, it causes continuous reclaim-and-refault that presents as "the model
  got mysteriously slow" with nothing in the logs.
- **Both models need explicit `llama-swap` groups with `exclusive: false`** — the
  default group settings are `swap/exclusive: true`, so in a single default group every
  embedding call would unload and reload the 34 GiB chat model. A newer canonical
  `routing:` block does the same job; a config must not mix both styles.
- **Set `logToStdout: both`** — it defaults to `proxy`, which forwards only
  `llama-swap`'s own request log and swallows `llama-server`'s entirely: not visible in
  `kubectl logs`, `GET /logs`, or `/logs/stream/upstream`. That hides model-load
  failures completely — a bad GGUF or an OOM abort surfaces as a request that never
  returns, while the proxy keeps answering `/v1/models` and the pod stays Ready.
- **`--cache-reuse` does not work with this model** — `llama-server` logs
  `cache_reuse is not supported by this context`, gated by `!llama_memory_can_shift(...)`,
  a property of the model's KV implementation that no flag overrides. The only live
  prefix caching is the cross-request prompt cache, which defaults to **8192 MiB** and
  is on unasked. It is capped with `--cache-ram 4096` so llama-swap's worst case stays
  under its 46Gi request (Clef needs the rest of the node); raising it re-opens the
  eviction risk below.
- **Size LiteLLM's memory limit from its startup spike, not steady state** — at `1Gi` it
  dies inside the Prisma migration in ~11s with exit **137** and **zero log output**;
  `lastState.terminated.reason` was the only evidence. Steady state runs just under 1Gi.
  Use the `container_memory_max_usage_bytes` high-water mark (it includes page cache): a
  scrape can miss the spike.
- **LiteLLM's `/metrics` is 404 on the OSS tier** — Prometheus metrics are gated behind
  LiteLLM's enterprise tier, so the endpoint doesn't exist here. The scrape was deleted
  rather than left permanently red.
- **`ENABLE_OAUTH_SIGNUP` defaults to `false`** on Open WebUI — OIDC renders and the
  first login fails outright because there is no account and nothing will create one.
- **`ENABLE_PERSISTENT_CONFIG` defaults to `true`** on Open WebUI — it copies env-based
  config into its database on first read, then ignores the env var on every subsequent
  boot. A config change requires editing the DB-backed value, not just the manifest.
- **`app-template` strips `optional` from an `envFrom` secretRef** (verified by
  rendering — no error, the key just never reaches the manifest), so Open WebUI
  genuinely requires `openwebui-oidc-secret` and sits in `CreateContainerConfigError`
  without it, same as Kavita.
- **LiteLLM's admin UI signs in through Keycloak client `litellm`** (generic OIDC,
  `GENERIC_*` env, callback `<PROXY_BASE_URL>/sso/callback`). SSO is free on the OSS
  image only up to 5 users, so the client is admin-only: gate and only role are both
  `proxy_admin`. That role is not called `admin` because LiteLLM reads the claim
  value (`litellm_roles`, first element) as its role name verbatim; its group→role
  mapping is stored in its database through the UI, outside git. A user with no
  valid role claim is created as `internal_user_viewer`. The master key still logs
  in as `admin` and stays the break-glass path.
- **LiteLLM and Open WebUI use different env var names for the same DB credential** —
  `DATABASE_USERNAME` for LiteLLM, `DATABASE_USER` for Open WebUI. Open WebUI also only
  builds a Postgres URL when **all five** `DATABASE_*` vars are set — miss one and it
  falls back to SQLite on the PVC silently, and it does not URL-encode the password
  before interpolating it, so the generated role passwords are kept alphanumeric.
- **`--mlock` is not used** — it would need `IPC_LOCK`, which PSA `baseline` forbids,
  forcing the whole namespace to `privileged` to solve a problem the dedicated,
  otherwise-idle node doesn't have.
- **`kubelet_volume_stats_*` on the `llama-models` PVC reports `llm-1`'s node
  filesystem, not the PVC** — it's `openebs-hostpath`, so a "model PVC almost full"
  alert would just be a node-disk alert under the wrong name; `NodeFilesystemAlmostFull`
  already covers it.
- **A LiteLLM virtual key's `models` list is enforced, and `/v1/models` is filtered per
  key** — a key minted before a model existed rejects it with an unhelpful
  key-not-allowed-to-access-model error rather than erroring usefully; adding a model
  means updating existing keys via `/key/update`.
- **Expect the CNPG managed-role race on first deploy** — the app's role and its
  SealedSecret reconcile near-simultaneously; if CNPG evaluates the role first it
  records `cannotReconcile: failed to get password secret … not found` and never
  retries. `flux reconcile` does not help since the `Cluster` object already matches
  git; nudge it with an annotation instead (see `design/decisions/cnpg.md`).
- **Models added in LiteLLM's admin UI are not in Git** — `STORE_MODEL_IN_DB: "True"`
  stores them in the `litellm` database, next to the Git-managed `model_list`, which the UI
  cannot edit. Their provider keys are encrypted with `LITELLM_SALT_KEY`: rotate it and they
  are unreadable, and a database restore needs the same key.
- **`STORE_MODEL_IN_DB` also lets settings saved in the UI override `config.yaml`** — general,
  router and LiteLLM settings in the database win on conflict. A `store_model_in_db: true`
  saved there keeps the feature on even after the env var is removed.
- **There is no cloud fallback, by choice** — `router_settings.fallbacks` is commented
  out in the LiteLLM config, so `local-*` requests take as long as they take rather than
  being routed away. There is no cloud model in Git: the `hermes` OpenRouter alias went with Hermes Agent (2026-12-20), and its `litellm-openrouter-secret` and `OPENROUTER_API_KEY` env followed. Adding one there is a new owner decision: seal its key as its own Secret, so re-sealing `litellm-secret` from the gitignored plaintext can't drop it.
- **Never bump Clef's `python` image minor/major** — the venv at `/data/venv` is built by the `setup` initContainer on the `clef-data` PVC under the interpreter it first ran with; a new minor leaves it pointing at a missing interpreter and wrong-ABI wheels. Renovate is told to skip it (`.github/renovate.json`); to move, delete the venv on the PVC and let `setup` rebuild.
- **Never run Clef from a GGUF in `llama-server`** — the community GGUFs hold only the Qwen
  backbone; the `joint_head` is a separate file and the decision logic is Cloudflare's
  `joint_schema_model.py`. A GGUF gives plausible-looking, wrong answers.
- **`llama-swap` requests 46Gi, not 60Gi, so Clef (6Gi request, 24Gi limit) can schedule** —
  allocatable is ~68 GiB and the DaemonSets request ~1.6 GiB. Clef's working set peaks near
  20 GiB, but its RSS stays at or below 5 GiB; the rest is reclaimable page cache of the
  weights. The scheduler therefore sees ~14 GiB free that Clef's cache may be using: don't
  place another large workload on `llm-1` on the strength of it. If `llama-swap` decode slows or the pod is evicted,
  suspect this split first.
- **Clef has priority class `clef-low`** (value -100, no preemption), so the kubelet evicts it
  before `llama-swap` under node memory pressure; its callers fail open. `llama-swap`'s 46Gi
  request is meant to sit just above its expected working set (34.4 GiB weights plus the
  4 GiB-capped prompt cache plus KV and overhead); if that working set ever exceeds the request,
  `llama-swap` becomes an eviction candidate like Clef. The prompt cache fills over days:
  re-check decode speed and the working set after a few days of chat use, not only at rollout.
- **CPU is shared: `llama-swap` uses 6+2 threads and Clef 6 on the node's 8 vCPUs.** A news poll
  keeps Clef busy for minutes (the headline scan calls it once per new article, about an hour
  of CPU a day in total), so check decode speed DURING a poll; lower `CLEF_THREADS` if chat
  suffers.
- **Clef takes one request at a time (~4 s for one question, ~7 s for three on a title; a
  600-character summary triples that).** The bot's
  triage timeout is 15 s and fails open (with a cooldown after an error), so a news scoring run
  can make triage forward a message it would have dropped — extra noise, never a lost message.
- **After changing the pinned weights revision, delete the old snapshot directory on the
  `clef-data` PVC.** It has no quota; two snapshots plus the venv outgrow the 30Gi request and
  land on `llm-1`'s disk.
- **The pinned weights revision is set twice in `clef/app/deployment.yml`**: `CLEF_REVISION` on
  the initContainer and the revision inside the `CLEF_SNAPSHOT` path on the server container.
  Change both together; the initContainer re-downloads 19 GB when the revision changes.

## Verify

```bash
# real memory assigned to llm-1
mise exec -- kubectl get node llm-1 -o jsonpath='{.status.allocatable.memory}{"\n"}'

# only DaemonSets plus the LLM stack should land here
mise exec -- kubectl get pods -A --field-selector spec.nodeName=llm-1

# KV cache size, before ever raising --ctx-size
mise exec -- kubectl -n ai logs deploy/llama-swap | grep -i 'KV self size'

# model actually loaded (first call after a swap is slow by design)
mise exec -- kubectl -n ai exec deploy/llama-swap -- curl -s localhost:8080/v1/models

# end to end through the router
curl -s https://llm.<domain>/v1/chat/completions \
  -H "Authorization: Bearer <virtual-key>" \
  -d '{"model":"local-smart","messages":[{"role":"user","content":"hi"}]}'
```
