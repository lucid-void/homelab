# Orca server — Phase 0 findings

Date: 2026-12-10. Spike: release v1.4.302 in a local Debian 13 container, uid 10000.
Spec: `2026-12-10-orca-serve-design.md`. Upstream doc: `docs/site/content/docs/remote-servers.mdx`
in stablyai/orca.

## What changes from the design

- **No AppImage, no xvfb.** Each release ships `orca-server-linux-x64.tar.gz` (~65 MB):
  orcad, its own bundled Node runtime and the `orca-ide` CLI. No GTK/X11. Needs glibc
  2.28+. Checksums in `orca-server-sha256sums.txt` on the release.
- **CLI is `orca-ide`** on Linux (GNOME's screen reader owns `orca`).
- **State is SQLite in WAL mode** (`profile-state.db`, `agent-session-domain.db` with
  `-wal`/`-shm`) → `openebs-hostpath`, not `nfs-client` (storage.md rule for SQLite).
- **The reverse-proxy path is supported:** `--pairing-address wss://<host>` is upstream's
  own example. The runtime is a WebSocket server on one port; HTTP `GET /` → 404,
  WebSocket upgrade on `/` → `101`. So the HTTPRoute works; pool-b is not needed.

## Values

| | |
|---|---|
| Release pinned | `v1.4.293` (newest ≥3 days old at build time) |
| Asset | `orca-server-linux-x64.tar.gz`, sha256 `db6f9351eba18531fd1baf870ca836f80f0c394baaf55703fb3ba5b102673c03` |
| Command | `orca-ide serve --port 6768 --bind 0.0.0.0 --pairing-address wss://orca.<domain> --no-pairing` |
| Port | `6768/TCP`, WebSocket (`ws://` inside; TLS at the Gateway) |
| State | `$HOME/.config/orca/` (databases, `orcad.lock`, pairing keys `orca-e2ee-keypair.json`, devices `orca-devices.json`, logs, terminal daemon socket) |
| Idle memory | ~712 MiB RSS total (CLI wrapper ~100, orcad ~480, terminal daemon ~80) |
| Restart | a new container with a different hostname on the same volume starts cleanly ("previous run exited without stopping cleanly"); no stale-lock refusal |
| Pairing | `--no-pairing` at start (otherwise every start prints a live pairing link into the pod log); create links on demand with `orca-ide pair --address wss://orca.<domain>` (desktop) or `orca-ide pair --mobile --address …` (phone QR) as the pod's user; `orca-ide pair devices --environment local` / `pair revoke <id>` to manage |
| Public-address check | a hostname `--pairing-address` makes serve accept any source address; reachability (LAN + Netbird) is the boundary, as the design says |
| Relay | logs `relay offline`; Orca Relay is only used after `orca auth login` + `pair --relay` — not needed here |
| Credentials at rest | orcad seals stored credentials with a key kept beside them in its data dir; anyone reading the PVC can unseal them |
| Agent accounts | agents use the server's `PATH`/`HOME`/env; `CLAUDE_CODE_OAUTH_TOKEN` in env is enough for Claude Code |
| Concurrency setting | none found; the 4-agent cap is the owner's practice, the 4.5Gi limit the hard stop |
| Per-terminal memory caps | need systemd user scopes — not available in a container; skipped |
| `--supervise` | not used: the kubelet restarts the container |
