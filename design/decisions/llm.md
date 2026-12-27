# LLM stack

**Contents:** Current state · Clef (decision model) · Rules · Verify

**Read before editing:** `kubernetes/apps/ai/`, `kubernetes/apps/monitoring/ai-monitoring/`

## Current state

`LiteLLM` routes requests at `llm.<domain>`; there is no chat UI. Namespace `ai`, no PSA
label (cluster-default `baseline`).

**No chat or embedding model runs in the cluster.** Every LiteLLM model points at a server
outside the cluster and is declared in `litellm/app/config-configmap.yml`; each server's
address and key come from the `litellm-providers` Secret. The in-cluster server
(`llama-swap`, with the model names `local-smart`, `local-fast` and `local-embed`) was tried
and deleted: on the CPU-only `llm-1` it decoded at 8.4–8.9 tok/s, so weigh that before bringing one back without a GPU.

## Clef (decision model)

`clef` in `ai` runs Cloudflare's open `clef-flash` (Apache 2.0) on CPU on `llm-1`, reached at
`clef.ai.svc.cluster.local:8080`. It is **not** behind LiteLLM:
Clef is a Qwen backbone plus a trained `joint_head` and custom code, and it answers with one
probability per option in a single forward pass (no text generation). The only client is the
Telegram bot (`design/decisions/telegram-bot.md`).

## Rules

- **Size LiteLLM's memory limit from its startup spike, not steady state** — at `1Gi` it
  dies inside the Prisma migration in ~11s with exit **137** and **zero log output**;
  `lastState.terminated.reason` was the only evidence. Steady state runs just under 1Gi.
  Use the `container_memory_max_usage_bytes` high-water mark (it includes page cache): a
  scrape can miss the spike.
- **Pin LiteLLM to the plain `vX.Y.Z` tag, never a suffixed one** (`-stable`, `-lts`) —
  Renovate only moves between tags with the same suffix, so when upstream stops publishing
  that suffix the updates stop without an error. A rule in `.github/renovate.json` holds it
  to this form, because upstream publishes the same release without the `v` too.
- **A LiteLLM update migrates its database at first start, and nothing migrates it back** —
  to go back, first set only the image tag back: the old image starts on a newer schema as
  long as the migrations between the two leave the tables it uses alone, so read them before
  relying on it. If it does not start, restore the `litellm` dump from `postgres-backup`
  (nightly, so later keys, models and spend are lost) into an **empty** `public` schema, with
  LiteLLM scaled to 0. `pg_restore --clean` over the migrated database is not enough: it
  fails on tables the newer ones reference and leaves the newer ones behind.
- **LiteLLM's `/metrics` is 404 on the OSS tier** — Prometheus metrics are gated behind
  LiteLLM's enterprise tier, so the endpoint doesn't exist here. The scrape was deleted
  rather than left permanently red.
- **LiteLLM's admin UI signs in through Keycloak client `litellm`** (generic OIDC,
  `GENERIC_*` env, callback `<PROXY_BASE_URL>/sso/callback`). SSO is free on the OSS
  image only up to 5 users, so the client is admin-only: gate and only role are both
  `proxy_admin`. That role is not called `admin` because LiteLLM reads the claim
  value (`litellm_roles`, highest role in the list) as its role name verbatim; its group→role
  mapping is stored in its database through the UI, outside git. A user with no
  valid role claim is created as `internal_user_viewer`. The master key still logs
  in as `admin` and stays the break-glass path.
- **A LiteLLM virtual key's `models` list is enforced, and `/v1/models` is filtered per
  key** — a key minted before a model existed rejects it with an unhelpful
  key-not-allowed-to-access-model error rather than erroring usefully; adding a model
  means updating existing keys via `/key/update`.
- **Add and change models in Git, not in the admin UI** — `STORE_MODEL_IN_DB: "True"` stays
  on, so a model saved in the UI lands in the `litellm` database and loads next to the Git
  ones; under the same `model_name` the router splits requests between the two. The UI
  cannot edit a Git model. Keys saved in the UI are encrypted with `LITELLM_SALT_KEY`:
  rotate it and they are unreadable, and a database restore needs the same key.
- **A UI credential replaces a Git `credential_list` entry of the same name** — never reuse
  a Git credential name in the UI: it would hide a wrong value in `litellm-providers`.
- **Keep provider addresses out of Git and PR text** — they go in `litellm-providers` with
  the keys, because the GitHub mirror is public.
- **Write model costs as `3.0e-07`** (dot and signed exponent) — YAML reads `3e-7` as a string.
- **`STORE_MODEL_IN_DB` also lets settings saved in the UI override `config.yaml`** — general,
  router and LiteLLM settings in the database win on conflict. A `store_model_in_db: true`
  saved there keeps the feature on even after the env var is removed.
- **There is no cloud model or fallback, by choice.** Adding one is a new owner decision.
  Seal its key apart from `litellm-secret` (in `litellm-providers` or its own Secret), so
  re-sealing `litellm-secret` from the gitignored plaintext can't drop it.
- **Never bump Clef's `python` image minor/major** — the venv at `/data/venv` is built by the `setup` initContainer on the `clef-data` PVC under the interpreter it first ran with; a new minor leaves it pointing at a missing interpreter and wrong-ABI wheels. Renovate is told to skip it (`.github/renovate.json`); to move, delete the venv on the PVC and let `setup` rebuild.
- **Never run Clef from a GGUF in `llama-server`** — the community GGUFs hold only the Qwen
  backbone; the `joint_head` is a separate file and the decision logic is Cloudflare's
  `joint_schema_model.py`. A GGUF gives plausible-looking, wrong answers.
- **Clef's working set overstates its need** — it peaks near 20 GiB, but its RSS stays at or
  below 5 GiB; the rest is reclaimable page cache of the weights. Hence a 6Gi request and a
  24Gi limit.
- **Clef has priority class `clef-low`** (value -100, no preemption), so the kubelet evicts it
  first under node memory pressure; its callers fail open.
- **Clef uses 6 threads of the node's 8 vCPUs** (`CLEF_THREADS`), shared with the Tdarr node. A
  news poll keeps it busy for minutes (the headline scan calls it once per new article, about
  an hour of CPU a day in total).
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
kubectl get node llm-1 -o jsonpath='{.status.allocatable.memory}{"\n"}'

# only DaemonSets, Clef and the Tdarr node should land here
kubectl get pods -A --field-selector spec.nodeName=llm-1

# models LiteLLM serves
curl -s https://llm.<domain>/v1/models -H "Authorization: Bearer <virtual-key>"

# end to end through the router
curl -s https://llm.<domain>/v1/chat/completions \
  -H "Authorization: Bearer <virtual-key>" \
  -d '{"model":"<model>","messages":[{"role":"user","content":"hi"}]}'
```
