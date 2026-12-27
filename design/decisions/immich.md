# Immich

**Read before editing:** `kubernetes/apps/immich/`, `kubernetes/images/postgres-cnpg-immich/`

## Current state

OIDC via Keycloak. The whole config file is a template in
`kubernetes/apps/keycloak/client-secrets/app/externalsecrets.yml`. Historically this was a Zitadel Web app (not Native — Native rejects `https://` redirect
URIs), with `/api/oauth/mobile-redirect` as the redirect URI, proxying to
`app.immich:///oauth-callback`. `oauth.roleClaim` is `immich_roles`, so admin follows
Keycloak on every login. A login with no readable role leaves the account as it is.

Embeddings run on **VectorChord** (`vchord`; embedding indexes use the `vchordrq`
access method) in the shared CNPG Postgres, via the custom image
`ghcr.io/lucid-void/postgres-cnpg-immich` (bundles pgvector + VectorChord; the cluster
sets `shared_preload_libraries: [vchord.so]`). Immich's legacy `pgvecto.rs` (`vectors`)
access method is gone.

VectorChord is fetched from `pgsty/vchord`. The original repo (`tensorchord`, then
`supervc-stack` by transfer) stopped at 1.1.1 with no PostgreSQL 19 build; its
maintainers point to `pgsty/vchord`, which Immich also uses. It is a drop-in: same zip
layout, same `vchord` extension, and it ships the upgrade scripts from 1.1.1.
pgvector and VectorChord build from
pinned source/release archives that no Renovate manager sees natively, so both are
covered by `customManagers` in `renovate.json`; each version lives in **two** places
(Dockerfile `ARG` default + workflow `env`) that must move together. `IMAGE_VERSION` in
the build workflow is the newest **built** tag; `imagecatalog.yml` pins the
**deployed** one, and is intentionally allowed to lag.

## Rules

- **Never set `DB_VECTOR_EXTENSION`** — Immich v3 auto-selects VectorChord over
  pgvector, the value cannot be *changed* once initialized, and it must stay absent for
  Immich to migrate correctly.
- **User migration must transfer `asset` + `album` + `person`** — omitting `person`
  breaks mobile sync with a foreign-key violation on `asset_face_entity`.
- **Build pgvector with an explicit `OPTFLAGS`, pinned to `-march=x86-64-v3`** —
  pgvector's Makefile defaults to `OPTFLAGS = -march=native`, which bakes the GitHub
  Actions runner's ISA into `vector.so`. The runner fleet mixes AVX-512 and
  non-AVX-512 machines, and an AVX-512 build SIGILLs on this cluster's nodes (no
  AVX-512). `-march=x86-64-v3` (AVX2 + FMA) is satisfied by every CPU here.
- **Image tag `v1.1.1` is permanently broken — never deploy it.** It auto-vectorized
  `cosine_distance`, `inner_product`, `l2_distance` and ~30 other unguarded pgvector
  functions with EVEX instructions, which SIGILLs on non-AVX-512 hardware. `vchord.so`
  is unaffected (byte-identical to `v1.1.0`); only `vector.so` differs. Both the
  workflow and `imagecatalog.yml` note this inline.
- **Gate any new pgvector build with the AVX-512 symbol check before deploying it**
  (see Verify) — only runtime-dispatched symbols may appear: `*Avx512*` (pgvector's own
  `__builtin_cpu_supports` helpers) and, from pgvector 1.0, `*.arch_x86_64_v4` clones
  (target_clones behind an IFUNC resolver; `readelf -s vector.so | grep IFUNC` lists
  the dispatchers). `cosine_distance` or similar in the list means the build is not
  portable.
- **Never move `imagecatalog.yml` forward casually** — it is a deploy trigger, not a
  version to chase: moving it rolls the Postgres pods. Renovate is disabled on it
  (`matchFileNames` rule, `enabled: false`) while `IMAGE_VERSION` in the build workflow
  stays tracked so builds keep publishing.

## Upgrading Immich

Renovate groups `immich-server` and `immich-machine-learning` (one PR, same tag), and the
restore drill's `IMMICH_IMAGE_VERSION` moves with them. A patch release can merge after
a read of its notes. A **minor or major** PR waits for this checklist. Immich migrates its
database on the first boot of a new version, and the migrations only go forward.

**Untested as a whole.** Correct it on first use.

1. **Read every release note** between the running tag and the target, not just the
   last one. Look for "breaking", database or migration changes, a required intermediate
   version, a minimum Postgres, pgvector or VectorChord version, and changes to the OAuth
   settings (`oauth.*`, the mobile redirect, `roleClaim`).
2. **Check the database extensions.** If the notes raise the minimum `vchord` or `vector`
   version, build and deploy a new `postgres-cnpg-immich` first. That is a Postgres
   rollout of its own (see "Never move `imagecatalog.yml` forward casually"), with the
   AVX-512 symbol check below. The restore drill's copy of that image moves by hand at
   the same time (`design/decisions/backups.md`).
3. **Take a fresh backup on the day:**
   `kubectl create job -n immich --from=cronjob/immich-backup immich-backup-pre-upgrade`.
   Read its log to the Gotify ✓. That snapshot (`/db/immich.pgdump` plus `/library`) is
   the rollback point.
4. **Merge the PR** and watch the first boot: `kubectl logs -n immich deploy/immich-server
   -f` until the migrations finish and the server is listening.
5. **Validate:**
   - log in through Keycloak in the browser and in the mobile app (the mobile redirect);
     an admin account must still be admin (`immich_roles`);
   - the timeline loads, and an old photo opens at full resolution;
   - upload a photo from the phone and see it appear;
   - a smart search returns results (embeddings on VectorChord), and face recognition
     still names people;
   - Administration → Jobs shows no failed jobs.
6. **The next Saturday restore drill** must pass with the new tag: `drill-immich` boots
   the new image on the restored dump.

**Rollback.** The migrations only go forward, so the old tag doesn't start on a migrated
database. Restore first, then move the tag back, so the old version never boots on the
migrated schema: scale `immich-server` to 0, restore `/db/immich.pgdump` from the step-3
snapshot into the `immich` database (step 4 of "Disaster recovery: rebuild application
data from Filen" in `design/runbook/recovery.md`), set the previous tag back in
`kubernetes/apps/immich/immich/app/helmrelease.yml` (both images) and merge it, then scale
back up. Leave `/library` alone unless the notes say the upgrade rewrote files. Photos
uploaded after the upgrade stay in `/library`, but the restored database doesn't know
them. Re-upload them from the phone.

## Verify

```bash
objdump -d vector.so | awk '/^[0-9a-f]+ <.*>:/{fn=$2} /%zmm|%k[1-7]/{print fn}' | sort -u
grep -c avx512 /proc/cpuinfo
```
