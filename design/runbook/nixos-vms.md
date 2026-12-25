# Runbook: NixOS VMs

One job: create, rebuild and protect the NixOS VMs in `infra/terraform/nixos.tf`. Tools and
conventions: [CONTEXT.md](CONTEXT.md).

**Contents:** Build the template · Add a host · Read the plan · When an apply fails · Rebuild a host · Leafeon's cutover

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

Jolteon first. Leafeon only after jolteon runs.

1. Merge the PRs in both repos: the template in `nixos-dotfiles`, the VM definition here.
2. Once: `just init`, then `just plan`. It must show no NixOS host. Deal with any other
   change it shows before you go on: applying it can restart a cluster node.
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
   [operations.md](operations.md). Do this again after jolteon, before leafeon.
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
3. When the old VM is gone, remove it from the IP plan in `design/docs/networking.md`.

With `protection` on, Proxmox refuses to delete the VM or its disk. An apply that wants to
replace it still shuts the VM down before it fails.
