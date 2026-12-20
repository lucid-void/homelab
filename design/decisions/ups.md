# UPS and power-loss shutdown

**Contents:** Current state · Rules · Verify

**Read before editing:** `kubernetes/talos/talconfig.yaml` (the `nut-client` ExtensionServiceConfig), the Pi at 172.16.20.7 (`/etc/nut/`, `/usr/local/sbin/ups-shutdown`)

## Current state

An APC Smart-UPS C 1500 (pure sine wave, replaced the Eaton on 2026-12-04) is connected over USB to
a Raspberry Pi 4 (`nut-server`, 172.16.20.7, DietPi). The Pi also runs the LAN's out-of-cluster DNS resolver, capped at 256 MB so it can't starve the shutdown (`design/decisions/dns.md`). The Pi runs NUT in `netserver` mode. The UPS powers the UniFi switch, the Synology and the Proxmox host;
the Pi gets PoE from the switch. **The Pi config is hand-managed.** A redacted copy lives in `infra/nut-pi/` (same paths as
on the Pi), so re-copy it there after changing it on the Pi. The passwords are only on the Pi, in
`/root/nut-credentials.txt`. The original Debian configs are in `/etc/nut/*.orig`; the
pre-groups state is in `/etc/nut.bak-2026-11-07/`.

**Homey Pro** (172.16.11.253, on a separate subnet, routed by the UDM) shows the UPS as a device
through the community app *Network UPS Tools (NUT)* (`se.nut`). Its NUT user is `homey`, with no
privileges and no `upsmon` role. The app only sends `USERNAME`/`PASSWORD`, `LIST UPS` and
`LIST VAR`, never `LOGIN`. So Homey is read-only, doesn't show up in `upsc -c`, and plays no part
in the shutdown sequence. Power-cut notifications and plug flows live in Homey. Shutdown stays a NUT job.

**Limited data: `usbhid-ups` only.** Over USB HID the APC reports battery charge, runtime and
battery voltage, status, model and firmware (`UPS 10.0 / ID=1005`). It does **not** report `ups.load`,
input or output voltage, current, or temperature, so Homey and any exporter only get the basic
values. The unit (made 2016) has no Modbus: `apc_modbus` finds the HID report IDs, then every
register read times out, and the front panel has no Modbus option. It speaks APC **MicroLink**
instead. On 2026-12-06 a one-off test run of `apcmicrolink`, built from NUT master, read the
full set over USB: real power, load, voltage, current, temperature and the battery part (RBC6).
That driver has **no driver-assisted shutdown** (no killpower), and its USB mode is experimental.
It also can't share the USB port with `usbhid-ups`, so it isn't used. Re-check is in
Gitea issue #203.

**Logs:** DietPi keeps `/var/log` (the journal included) in RAM to spare the SD card, so it is lost
at every power-off. `ups-log.service` copies only the NUT lines (`ups-shutdown`, `upsmon`,
`upssched`, `upsd`, `usbhid-ups`) to `/var/lib/ups-log/ups.log` on the SD card. Read that file
after a power event. The Pi has no RTC: lines logged before NTP syncs after a boot carry the
last saved time, so they can look a few minutes early.

The only power control used is cutting the whole output (`shutdown.return`). **`offdelay = 240`**
in `ups.conf` makes the UPS wait 4 min after killpower (check `upsc ups ups.delay.shutdown`).

### Groups = NUT UPS names

FSD ("forced shutdown") is raised per UPS name, so each name works as a shutdown group:

| Group | NUT name | Clients | Goes down when |
|---|---|---|---|
| 1 — cluster | `ups-cluster` (`dummy-ups` repeater of `ups`) | cp-1/2/3, llm-1 (`siderolabs/nut-client`, user `upsmon-remote`) | the script raises FSD on `ups-cluster` |
| 2 — storage + host | `ups` (`usbhid-ups`) | Synology (`monuser`), Proxmox (`upsmon-remote`) | the script runs `upsmon -c fsd` |
| 3 — Pi + UPS | `ups` | the Pi's own upsmon (primary, `upsmon-local`) | as soon as group 2 logs out (`HOSTSYNC 240` is only the cap), then killpower; the UPS cuts output 240 s later |

### Sequence

1. On battery → `upssched` starts a **120 s** timer. Power back first → timer cancelled, nothing happens.
2. Timer fires → `/usr/local/sbin/ups-sched-cmd` (runs as `nut`) touches
   `/run/nut/ups-shutdown.trigger` → `ups-shutdown.path` starts the root `ups-shutdown.service`.
3. `/usr/local/sbin/ups-shutdown` runs **`talosctl shutdown --force`** on all 4 nodes in parallel
   (one call per node, each its own endpoint, 30 s timeout each). Force skips the cordon/drain:
   pods get SIGTERM + grace, volumes unmount, etcd stops. There is no etcd member removal, so
   quorum forms again on boot. It uses the Talos API directly, so it works even when Kubernetes
   is broken. Credential: `/root/talos/talosconfig` on the Pi, role **`os:operator`** only
   (shutdown/reboot; can't read secrets or machine config), 10-year cert.
   **15 s later, FSD on `ups-cluster` as the backup.** If a forced shutdown didn't start, that
   node's `nut-client` runs `/sbin/poweroff`. That path calls the Shutdown API **without force**,
   and `/sbin/poweroff` has no force option, so it cordons and drains: up to 1 min for the
   cordon, plus up to 5 min of evictions (`DrainTimeout`). The `postgres-primary` PDB (0
   disruptions) always stalls that drain for the full 5 min. (The old 6-pod
   `gitea-valkey-cluster` did too; its standalone replacement has a `maxUnavailable: 1`
   PDB over one pod, which should not.)
   **Why not a pod:** an in-cluster upsmon/talosctl would depend on Kubernetes being healthy
   during the outage. **Why not removing the PDBs:** the CNPG primary PDB is by design, and
   any future chart's PDB would silently bring the stall back.
4. It pings the 4 nodes every 5 s until none answers, then waits **20 s** more
   (`POST_DOWN_GRACE`), for at most **360 s**, then moves on anyway. The NUT client count is
   useless here: the FSD makes every node's nut-client log out within about 10 s, while the VMs
   take up to about 2.5 min to power off.
5. `upsmon -c fsd` → the Synology and Proxmox start shutting down → the Pi shuts down → Debian's
   `nutshutdown` hook sends killpower → the UPS cuts its output **240 s** later and restores it
   when mains is back. The Pi doesn't wait for group 2 to be *off*. A NUT client logs out when its
   shutdown *starts* (the Synology goes into Safe Mode, Proxmox stops its services), so the Pi halts
   within seconds of the FSD. The 240 s `offdelay` is what gives group 2 time to finish.
6. **Once started, the sequence always finishes**, even if mains returns. The Talos VMs are
   already off, and only a power-cycle brings everything back in order. If the UPS ignores
   `shutdown.return` on mains, `POWEROFF_WAIT=5m` in `nut.conf` reboots the Pi.

If the battery runs low first, NUT's native low-battery path FSDs both names at once. That is an
accepted fallback.

**Why CNPG makes the order matter:** Postgres data is on `nfs-client`, the Synology. A Synology
that goes before the cluster would take Postgres's disk away mid-write.

### Recovery

The Pi boots whenever it has power. Synology: "Restart automatically when power supply issue is
fixed". Proxmox: BIOS "Restore on AC power loss = Power On", plus a start-on-boot delay so the Talos
VMs don't start before NFS is served.

**Status (2026-12-05):** the APC is in, and the plug-pull test on 2026-12-04 ran the whole
sequence and recovered unattended. It showed the step 4 bug, now fixed by the ping wait. That fix
passed a dry run but still needs a real plug-pull.

### What the 2026-12-04 tests showed

- **The Pi's own power matters as much as the UPS's.** On the first try the Pi halted early and was
  re-plugged by hand. The killpower delay (then the default 20 s) expired as it came back and cut
  Proxmox and the Synology mid-shutdown. Hence `offdelay = 240`, and **never re-plug a halted
  Pi during a test**: let the UPS cycle the power.
- **The second run took 26 s from forced shutdown to FSD on group 2.** The script saw 0 clients on
  `ups-cluster` 10 s after the FSD, while the Talos VMs were still powering off, so the Synology
  stopped NFS under them. That is why step 4 now waits on ping.
- With the 240 s delay, Proxmox shut down cleanly before the cut, and everything came back when
  power returned.

### What the 2026-11-08 tests showed

| Test | Load | Result |
|---|---|---|
| Mains pulled, everything connected | about 137 W reported | Output cut after about 10 s; a second try lasted 15–20 s |
| Mains pulled, only the Pi and switch | about 36 W | Held for the full 136 s until mains was restored |
| Forced shutdown of the 4 Talos nodes from the Pi (mains on) | n/a | All 4 off in about 75 s, no drain stall |

- **The first cut was a hard power loss, not the shutdown sequence.** The Pi's root filesystem
  needed journal recovery at the next boot, and the script's 120 s timer could not have fired yet.
- **The UPS's cause isn't isolated.** The battery was recently replaced. No fault log, battery
  voltage, self-test or energy-saving setting is reachable through NUT or the LCD.
- **Everything recovered unattended after the hard cut:** etcd kept quorum, CNPG came back healthy,
  and all Deployments and StatefulSets returned to ready. Boot load peaked at about 195 W.
- **Sonarr and Radarr can start before Postgres and hang** at "waiting for user intervention". Their
  liveness probes restart them, which takes several minutes.
- **`nut-client` disconnected about 2 s before a node stopped answering ping** in this
  test, but only because there was no FSD. With the FSD (the real sequence) it logs out within
  seconds. See the 2026-12-04 results.

### Replacing the UPS

- Handle at least the 195 W boot peak, with more than 9 min of real runtime at that load. The
  sequence needs about 7 min worst case on top of the 2 min grace period, and batteries age.
- Pure sine wave output on battery, and USB with NUT support.
- Update `vendorid`, `productid` and `serial` in `/etc/nut/ups.conf`. Keep the name `ups`.
- Run the plug-pull test with the real load before trusting it.

## Rules

- **Never use the NUT client count as "the nodes are off"** — the FSD on `ups-cluster` makes
  every nut-client log out within seconds, minutes before the VMs are off. `ups-shutdown` waits
  on ping plus a 20 s grace instead.
- **Keep `offdelay` at 240 s or more** — the Pi halts as soon as group 2 *starts* shutting down,
  and the killpower delay is all the time Proxmox and the Synology get to finish.
- **Never trust a UPS's reported runtime or charge** — this one read 14–17 min and 98% and lasted
  seconds under real load. Both are estimates; only a plug-pull at the real load proves runtime.
- **Never rename `ups` and never change `monuser`/`secret`** — Synology DSM hardcodes the UPS name
  `ups` and that login. Because the password is public, `/etc/nftables.conf` on the Pi allows
  TCP 3493 only from .2, .3, .11–.14, Homey (172.16.11.253) and localhost. Add any new NUT client's IP
  there: in the file, and live with `nft add element inet nut allowed4 '{ <ip> }'`.
- **Never give a monitoring-only consumer (Homey, an exporter) an `upsmon` role** — a logged-in
  secondary on `ups` counts as a client, and the Pi's primary waits for it to log out (up to
  `HOSTSYNC 240`) before killpower. Give it a privilege-less user instead.
- **Reload upsd with `systemctl reload nut-server`, not `upsd -c reload`** — the PID file isn't at
  the path `upsd -c` looks for. A reload keeps every client connected; a restart drops them.
- **Never let the Pi's own upsmon `MONITOR ups-cluster`** — FSD on group 1 would then shut the Pi
  down too, before group 2.
- **Clear a stray FSD with `systemctl restart nut-server`, not a driver restart** — upsd holds the
  FSD flag, and it survives `nut-driver@ups-cluster` restarts. A stale FSD on `ups-cluster` powers
  every Talos node off as soon as it connects.
- **Expect `nut-driver@ups-cluster` to fail once at boot** — the repeater needs upsd, which
  starts after the drivers. systemd restarts it about 15 s later. Don't add `After=nut-server`
  (it would cycle with nut-server's `After=nut-driver.target`).
- **`systemctl enable --now` every unit you add on the Pi** — `ups-log.service` was only started,
  never enabled, so it was dead after the next boot and logged nothing from 2026-12-04 to
  2026-12-06. Check `systemctl is-enabled ups-log ups-shutdown.path` after any change.
- **Never let `apt` or `dietpi-update` run without a reboot straight after** — both can replace
  the running kernel package (it happened on 2026-12-06). Modules that aren't already loaded
  then can't load, so hardware that needs a new module (a USB replug, for example) may fail.
  Reboot while on mains, then run the Verify block.
- **Put the timer script in a systemd service, never directly in `CMDSCRIPT`** — upssched runs as
  `nut`, which can't read `/root/nut-credentials.txt` or run `upsmon -c fsd`.
- **Create `/run/nut` on Proxmox yourself** — the PVE `nut-client` install lacks
  `nut-common-tmpfiles.conf`, so `/etc/tmpfiles.d/nut-local.conf` (`d /run/nut 0770 root nut -`)
  creates it. Without it upsmon can't write its PID file.
- **`ERR ACCESS-DENIED` in a client's upsmon log means a wrong password.** upsd logs only
  successful logins, so the Pi shows nothing. Copy the password from the Pi with
  `sed -n 's/^upsmon-remote=//p' /root/nut-credentials.txt` rather than retyping it.
- **Update `talosctl` on the Pi with every Talos upgrade** — `/usr/local/bin/talosctl` must
  match the cluster's Talos version (arm64 binary from the GitHub release, checked against
  `sha256sum.txt`). A dry run (`DRY_RUN=1 …`) logs "Talos API reachable" per node.
- **Never give the Pi's talosconfig more than `os:operator`** — make it with
  `talosctl config new --roles os:operator --crt-ttl 87600h`. A single cert can't be revoked,
  so if the Pi is compromised, rotating the Talos CA (`talosctl rotate-ca`) is the only way to kill it.
- **Keep `upsmon-remote`'s password in sync** with `NUT_UPSMON_PASSWORD` in
  `kubernetes/talos/talenv.sops.yaml` (and Proxmox's `upsmon.conf`). Passwords on the Pi:
  `/root/nut-credentials.txt`.

## Verify

```bash
# on the Pi
upsc -l                          # ups, ups-cluster
upsc -c ups-cluster              # .11 .12 .13 .14
upsc -c ups                      # ::1 (Pi), .2 (Synology), .3 (Proxmox); Homey never listed
DRY_RUN=1 GROUP1_TIMEOUT=10 /usr/local/sbin/ups-shutdown ups-shutdown   # logs only, checks Talos API
systemctl is-active ups-shutdown.path   # must be active, or nothing shuts down
tail -40 /var/lib/ups-log/ups.log   # survives power loss; the journal is in RAM
systemctl is-active ups-log; systemctl is-enabled ups-log   # active, enabled
upsc ups ups.delay.shutdown            # 240

# a node
mise exec -- talosctl -n 172.16.20.11 service ext-nut-client   # Running
```

Testing FSD isolation without touching the cluster only works while **no** nodes are connected to
`ups-cluster`. With nodes connected, an FSD on it is a real cluster shutdown.
