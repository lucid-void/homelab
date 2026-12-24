variable "proxmox_api_url" {
  type    = string
  default = "https://<proxmox-ip>:8006/api2/json"
}

variable "proxmox_api_token_id" {
  type      = string
  sensitive = false
  default   = "packer@pam"
}

variable "proxmox_api_token_secret" {
  type      = string
  sensitive = true
}

variable "proxmox_node" {
  type    = string
  default = "proxmox"
}

variable "proxmox_vm_storage" {
  type    = string
  default = "local-lvm"
}

variable "proxmox_iso_storage" {
  type    = string
  default = "local"
}

variable "proxmox_network_bridge" {
  type    = string
  default = "vmbr0"
}

variable "proxmox_skip_tls_verify" {
  type    = bool
  default = false
}

variable "talos_schematic_id" {
  type    = string
  default = "ef013c714202a52bc6501ca5cefc6814491c9fd42ac6cf67be46031d31b2e79c"
}

variable "talos_version" {
  type    = string
  default = "v1.13.2"
}

locals {
  build_date    = formatdate("YYYY-MM-DD", timestamp())
  template_name = "talos-${var.talos_version}"
}

source "proxmox-iso" "talos_base" {
  proxmox_url              = var.proxmox_api_url
  username                 = var.proxmox_api_token_id
  token                    = var.proxmox_api_token_secret
  insecure_skip_tls_verify = var.proxmox_skip_tls_verify
  node                     = var.proxmox_node
  vm_id                    = 9001

  vm_name              = local.template_name
  template_description = "Talos Linux ${var.talos_version} — schematic: ${var.talos_schematic_id} — built ${local.build_date}"

  # Keep unmount = false: cloned VMs boot from this ISO.
  boot_iso {
    type             = "scsi"
    iso_url          = "https://factory.talos.dev/image/${var.talos_schematic_id}/${var.talos_version}/metal-amd64.iso"
    iso_checksum     = "none"
    iso_storage_pool = var.proxmox_iso_storage
    unmount          = false
  }

  communicator = "none"
  boot_wait    = "5s"

  cpu_type   = "host"
  cores      = 2
  memory     = 4096
  os         = "l26"
  qemu_agent = true

  bios = "ovmf"
  efi_config {
    efi_storage_pool  = var.proxmox_vm_storage
    efi_type          = "4m"
    pre_enrolled_keys = false
  }

  scsi_controller = "virtio-scsi-single"
  disks {
    type         = "scsi"
    disk_size    = "20G"
    storage_pool = var.proxmox_vm_storage
    format       = "raw"
    discard      = true
    ssd          = true
    io_thread    = true
    cache_mode   = "none"
  }

  network_adapters {
    model    = "virtio"
    bridge   = var.proxmox_network_bridge
    mtu      = 9000
    firewall = false
  }
}

build {
  name    = "talos-base"
  sources = ["source.proxmox-iso.talos_base"]
}
