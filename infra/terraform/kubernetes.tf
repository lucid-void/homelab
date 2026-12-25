locals {
  node_name = var.proxmox_node
  bridge    = var.proxmox_network_bridge
  gateway   = "172.16.20.254"
  domain    = var.domain

  k8s_nodes = {
    cp-1 = {
      vm_id       = 2020
      ip_last     = 11
      vcpus       = 8
      memory      = 30720
      disk_gb     = 100
      mac_address = "BC:24:11:01:20:00"
      tags        = ["k8s_cp"]
      dns_records = []
      hostpci     = []
    }
    cp-2 = {
      vm_id       = 2021
      ip_last     = 12
      vcpus       = 8
      memory      = 30720
      disk_gb     = 100
      mac_address = "BC:24:11:01:21:00"
      tags        = ["k8s_cp"]
      dns_records = []
      hostpci     = ["IGPU"]
    }
    cp-3 = {
      vm_id       = 2022
      ip_last     = 13
      vcpus       = 8
      memory      = 30720
      disk_gb     = 100
      mac_address = "BC:24:11:01:22:00"
      tags        = ["k8s_cp"]
      dns_records = []
      hostpci     = []
    }

    llm-1 = {
      vm_id       = 2014
      ip_last     = 14
      vcpus       = 8
      memory      = 32768
      disk_gb     = 250
      mac_address = "BC:24:11:01:23:00"
      tags        = ["k8s_worker"]
      dns_records = []
      hostpci     = []
    }
  }
}

resource "proxmox_virtual_environment_vm" "k8s_nodes" {
  for_each = local.k8s_nodes

  vm_id     = each.value.vm_id
  name      = each.key
  node_name = local.node_name
  tags      = each.value.tags

  clone {
    vm_id   = var.talos_template_vm_id
    full    = true
    retries = 3
  }

  cpu {
    cores = each.value.vcpus
    type  = "host"
  }

  memory {
    dedicated = each.value.memory
  }

  disk {
    datastore_id = var.proxmox_vm_storage
    interface    = "scsi0"
    size         = each.value.disk_gb
    file_format  = "raw"
    discard      = "on"
    iothread     = true
    cache        = "none"
  }

  network_device {
    bridge      = local.bridge
    model       = "virtio"
    mtu         = 9000
    mac_address = each.value.mac_address
  }

  dynamic "hostpci" {
    for_each = { for idx, mapping in each.value.hostpci : idx => mapping }
    content {
      device  = "hostpci${hostpci.key}"
      mapping = hostpci.value
      # Keep false: pcie needs machine type q35, and with cp-2's i440fx the VM fails to start.
      pcie = false
      xvga = false
    }
  }

  agent {
    enabled = true
    timeout = "1m"
  }

  lifecycle {
    ignore_changes = [
      clone,
    ]
  }
}

resource "cloudflare_dns_record" "k8s_hosts" {
  for_each = local.k8s_nodes

  zone_id = var.cloudflare_zone_id
  name    = each.key
  type    = "A"
  ttl     = 3600
  content = "172.16.20.${each.value.ip_last}"
}

resource "cloudflare_dns_record" "k8s_vip" {
  zone_id = var.cloudflare_zone_id
  name    = "k8s"
  type    = "A"
  ttl     = 3600
  content = "172.16.20.10"
}
