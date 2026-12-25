# Runbook: NixOS VMs

One job: create, rebuild and protect the NixOS VMs in `infra/terraform/nixos.tf`. Tools and
conventions: [CONTEXT.md](CONTEXT.md).

**Contents:** Build the template · Add a host · Read the plan · When an apply fails · Rebuild a host · Leafeon's cutover · Replace the old glaceon

Run everything from the checkout that holds `infra/terraform/terraform.tfstate`. It is a
local file: without it OpenTofu does not know any VM. Gitea must be up, because the template
build and every first boot fetch `nixos-dotfiles` from it.

## Build the template

Needed once, and again when the template in `nixos-dotfiles` changes. Existing VMs never
change with it.

1. Once: `just edit-packer-secrets`, and add a line `domain = "<domain>"`.
2. `just validate-template`
3. `just build-nixos-template`. It creates template 9002 from the `main` branch of
   `nixos-dotfiles`. If 9002 exists, delete it in Proxmox first. The build VM takes a DHCP
   address that this machine must be able to reach.

## Add a host

One `just apply` creates every host whose `host_key` is set. For glaceon, start with
"Replace the old glaceon" below.

1. Merge the PRs in both repos: the template in `nixos-dotfiles`, the VM definition here.
2. Once: `just init`, then `just plan`. The only new VMs may be the hosts whose
   `host_key` is set. Deal with any other change it shows before you go on: applying it can
   restart a cluster node.
3. Once: `just nixos-deploy-key`.
4. `just nixos-host-key <host>` prints the public host key.
5. Leafeon only, on the old Docker VM: `just nixos-machine-id leafeon < /etc/machine-id`.
   Without the file, the recipe asks for the ID and does not show it.
6. Set the public key as the host's `host_key` in `infra/terraform/nixos.tf`. Commit it with
   `secrets.sops.tfvars`, and merge by PR.
7. In `nixos-dotfiles`, enrol the public key with `scripts/add-host-key.sh`. Push that signed
   commit to `main` **last**: `nixos-bootstrap` refuses an unsigned newest commit, and Gitea's
   merge commits are unsigned.
8. Check the Proxmox host's free memory: "Before resizing or adding a VM" in
   [operations.md](operations.md). Count the memory of every host the apply creates.
9. `just plan`, read it, `just apply`. The first boot builds the whole host. The apply ends
   when the address shows the host's own SSH key.
10. `just plan` again: no changes for the host.
11. Jolteon only: authorise it as a new device in ZeroTier Central.
12. Remove the host's planned marks from `design/architecture.md` and
    `design/docs/networking.md`; for jolteon, also ZeroTier's there and in `README.md`.

## Read the plan

- A new host is two additions: the VM and its DNS record.
- **`must be replaced` erases that VM's disk.** Stop, unless you want exactly that.
- A new template, deploy key, address or DNS server does not touch an existing VM. It only
  counts for the next one that is made.
- Emptying `host_key`, or removing the host, destroys the VM.

## When an apply fails

A failed bootstrap or a timed-out wait marks the VM as tainted: **the next apply destroys it
and makes it again**, even if only the last wait timed out.

1. Read the error in the apply output. If the bootstrap stopped, the VM did not reboot, and the
   log is `/var/log/nixos-bootstrap.log` on it.
2. If the host runs well and only the wait timed out, keep it. From `infra/terraform`:
   `tofu untaint 'proxmox_virtual_environment_vm.nixos["<host>"]'`
3. Otherwise fix the cause, then `just plan` and `just apply`.

Limits: 15 minutes for the first SSH connection, none for the bootstrap, 30 minutes for the
last wait.

## Rebuild a host

This erases the disk and keeps the SSH host key. Turn `protection` off first.

1. From `infra/terraform`: `tofu taint 'proxmox_virtual_environment_vm.nixos["<host>"]'`
2. `just plan`, check that only this host is replaced, `just apply`.

To replace a host key, remove it with `just edit-tf-secrets`, then follow "Add a host" from
step 4. Do the same for the deploy key, from step 3.

## Leafeon's cutover

Leafeon replaces the old Docker VM, which holds this checkout. The cutover itself is in
`docs/leafeon.md` in `nixos-dotfiles`.

1. Copy `infra/terraform/terraform.tfstate` to the checkout on leafeon, with no apply in
   between. Git ignores this file.
2. In `infra/terraform/nixos.tf`, set leafeon's `on_boot = true` and `protection = true`. The
   plan must show only in-place updates. No address changes: leafeon keeps `172.16.20.6`, the
   old VM keeps `172.16.20.100`.
3. Turn the old Docker VM off. Only then is there memory for the next step.
4. Raise leafeon to 16 GB. This restarts leafeon, and an apply that runs on leafeon would cut
   itself off. So do it in a shell on the Proxmox host:
   `qm set 2006 --memory 16384 && qm reboot 2006`
5. Set leafeon's `memory = 16384` in `infra/terraform/nixos.tf` and in `design/architecture.md`.
   `just plan` must show no change to leafeon.
6. When the old VM is gone, remove it from the IP plan in `design/docs/networking.md`.

With `protection` on, Proxmox refuses to delete the VM or its disk. An apply that wants to
replace it still shuts the VM down before it fails.

## Replace the old glaceon

Only after jolteon runs. The old glaceon is VM 2008, made by hand. The new one takes its ID and
address, so the old one must be gone first. **A copy of it is the way back.** The external hosts
are not reachable from step 1 until the new glaceon has its VPN up.

In a shell on the Proxmox host:

1. Shut it down: `qm shutdown 2008`. `qm status 2008` must say `stopped`.
2. Copy it, one of the two:
   - a full clone under a free ID: `qm clone 2008 <free ID> --name glaceon-old --full`
   - a backup: `vzdump 2008 --storage <backup storage>`
3. Check the copy: `qm config <free ID>` lists its disk, or
   `pvesm list <backup storage> --vmid 2008` lists the file. **No copy: stop here.**
4. Turn start at boot off: `qm set 2008 --onboot 0`, and the same for the clone.
5. Remove the old VM: `qm destroy 2008`.

Then set glaceon's `host_key` in `infra/terraform/nixos.tf`; the public key is in the comment
next to it. Go on with "Add a host" from step 6.

**To go back,** the new glaceon must be off before the copy starts: both use `172.16.20.8`.

1. If the new VM exists: `qm shutdown 2008`, check that it is `stopped`, then
   `qm set 2008 --onboot 0`.
2. Only for a backup: `qmrestore <file> <free ID>`.
3. `qm start <free ID>`, and turn its start at boot on with `qm set <free ID> --onboot 1`.
4. Empty glaceon's `host_key` again before the next `just apply`. With the key set, the apply
   starts the new glaceon again, or creates it. With the key empty, it destroys the new VM.
