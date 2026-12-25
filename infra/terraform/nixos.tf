locals {
  nixos_hosts = {
    jolteon = {
      vm_id       = 2009
      ip_last     = 9
      vcpus       = 2
      memory      = 4096
      disk_gb     = 20
      mac_address = "BC:24:11:01:24:00"
      tags        = ["nixos"]
      on_boot     = true
      protection  = false
      host_key    = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC33p1RFo7sgz2noHrGvwPdZd4P3XVkPJIJ6JplmKtmV"
    }
    leafeon = {
      vm_id       = 2006
      ip_last     = 6
      vcpus       = 8
      memory      = 8192 # raise to 16384 once the old Docker VM (8 GB) is off
      disk_gb     = 200
      mac_address = "BC:24:11:01:25:00"
      tags        = ["nixos"]
      on_boot     = false
      protection  = false
      host_key    = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA+o2xRlQDoA3Ht8Xemr4EwuqQ/Bknfmu+Kh5chmQuf7" # printed by `just nixos-host-key leafeon`; the VM exists once this is set
    }
    glaceon = {
      vm_id       = 2008
      ip_last     = 8
      vcpus       = 2
      memory      = 4096
      disk_gb     = 32
      mac_address = "BC:24:11:01:26:00"
      tags        = ["nixos"]
      on_boot     = true
      protection  = false
      host_key    = "" # after jolteon runs, follow "Replace the old glaceon" in design/runbook/nixos-vms.md, then set: ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFPdnN7kgJCqr8zbufCaGhJFLk7sUDcqoIpsHrX0jZp3
    }
  }

  nixos_vms = {
    for name, host in local.nixos_hosts : name => merge(host, { address = "172.16.20.${host.ip_last}" })
    if host.host_key != ""
  }
}

resource "proxmox_virtual_environment_vm" "nixos" {
  for_each = local.nixos_vms

  vm_id         = each.value.vm_id
  name          = each.key
  node_name     = local.node_name
  tags          = each.value.tags
  on_boot       = each.value.on_boot
  protection    = each.value.protection
  machine       = "q35"
  bios          = "ovmf"
  scsi_hardware = "virtio-scsi-single"
  boot_order    = ["scsi0"]

  clone {
    vm_id   = var.nixos_template_vm_id
    full    = true
    retries = 3
  }

  operating_system {
    type = "l26"
  }

  cpu {
    cores = each.value.vcpus
    type  = "host"
  }

  memory {
    dedicated = each.value.memory
    floating  = 0
  }

  efi_disk {
    datastore_id      = var.proxmox_vm_storage
    file_format       = "raw"
    type              = "4m"
    pre_enrolled_keys = false
  }

  disk {
    datastore_id = var.proxmox_vm_storage
    interface    = "scsi0"
    size         = each.value.disk_gb
    file_format  = "raw"
    aio          = "io_uring"
    backup       = true
    cache        = "none"
    discard      = "on"
    iothread     = true
    replicate    = true
    ssd          = true
  }

  network_device {
    bridge      = local.bridge
    model       = "virtio"
    mtu         = 9000
    mac_address = each.value.mac_address
  }

  initialization {
    datastore_id = var.proxmox_vm_storage
    interface    = "ide0"

    dns {
      servers = ["172.16.20.7", "172.16.20.53"]
    }

    ip_config {
      ipv4 {
        address = "${each.value.address}/24"
        gateway = local.gateway
      }
    }

    user_account {
      username = "root"
      keys     = [var.nixos_deploy_public_key]
    }
  }

  agent {
    enabled = true
    timeout = "5m"
  }

  connection {
    type        = "ssh"
    host        = each.value.address
    user        = "root"
    private_key = var.nixos_secrets.deploy_key
    agent       = false
    timeout     = "15m"
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /run/nixos-bootstrap"]
  }

  provisioner "file" {
    content     = var.nixos_secrets.host_keys[each.key]
    destination = "/run/nixos-bootstrap/ssh_host_ed25519_key"
  }

  # Empty means the VM keeps its own.
  provisioner "file" {
    content     = lookup(var.nixos_secrets.machine_ids, each.key, "")
    destination = "/run/nixos-bootstrap/machine-id"
  }

  provisioner "remote-exec" {
    inline = ["nixos-bootstrap ${each.key}"]
  }

  provisioner "local-exec" {
    interpreter = ["timeout", "1800", "bash", "-c"]
    command     = "until ssh-keyscan -T 5 -t ed25519 \"$ADDRESS\" 2>/dev/null | grep -qF \"$HOST_KEY\"; do sleep 5; done"
    environment = {
      ADDRESS  = each.value.address
      HOST_KEY = each.value.host_key
    }
  }

  lifecycle {
    ignore_changes = [
      clone,
      initialization,
    ]

    precondition {
      condition     = can(regex("^ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}$", each.value.host_key))
      error_message = "host_key of ${each.key} is not a public ed25519 key without a comment."
    }

    precondition {
      condition     = var.nixos_secrets.deploy_key != "" && var.nixos_deploy_public_key != ""
      error_message = "No deploy key yet: run `just nixos-deploy-key`."
    }

    precondition {
      condition     = contains(keys(var.nixos_secrets.host_keys), each.key)
      error_message = "${each.key} has no private host key in secrets.sops.tfvars: run `just nixos-host-key ${each.key}`."
    }
  }
}

resource "cloudflare_dns_record" "nixos" {
  for_each = local.nixos_vms

  zone_id = var.cloudflare_zone_id
  name    = "${each.key}.${local.domain}"
  type    = "A"
  ttl     = 3600
  content = each.value.address
}
