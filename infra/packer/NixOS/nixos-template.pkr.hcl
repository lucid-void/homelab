variable "proxmox_api_url" {
  type    = string
  default = "https://<proxmox-ip>:8006/api2/json"
}

variable "proxmox_api_token_id" {
  type    = string
  default = "packer@pam"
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

variable "domain" {
  type = string

  validation {
    condition     = can(regex("^[a-z0-9.-]+$", var.domain))
    error_message = "Set domain with `just edit-packer-secrets`."
  }
}

local "ssh_password" {
  expression = uuidv4()
  sensitive  = true
}

source "proxmox-iso" "nixos_template" {
  proxmox_url              = var.proxmox_api_url
  username                 = var.proxmox_api_token_id
  token                    = var.proxmox_api_token_secret
  insecure_skip_tls_verify = var.proxmox_skip_tls_verify
  node                     = var.proxmox_node
  vm_id                    = 9002

  vm_name              = "nixos-template"
  template_description = "NixOS template, built by Packer on ${formatdate("YYYY-MM-DD", timestamp())}"

  boot_iso {
    type             = "ide"
    index            = 2
    iso_url          = "https://releases.nixos.org/nixos/26.11/nixos-26.11.3468.a70507a5bf7d/nixos-minimal-26.11.3468.a70507a5bf7d-x86_64-linux.iso"
    iso_checksum     = "sha256:0187f41bb375c8afe0d307d71a3e3ba5677f4526a4004a426328949abb706389"
    iso_storage_pool = var.proxmox_iso_storage
    unmount          = true
  }

  machine    = "q35"
  cpu_type   = "host"
  cores      = 4
  memory     = 8192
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
    disk_size    = "16G"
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

  cloud_init              = true
  cloud_init_storage_pool = var.proxmox_vm_storage

  # The ISO has no guest agent, and Packer needs one to find the DHCP address. It starts last,
  # so Packer connects only after the password is set.
  boot_wait = "90s"
  boot_command = [
    "sudo -i<enter><wait3>",
    "echo root:${local.ssh_password} | chpasswd<enter><wait2>",
    "$(nix-build --no-out-link '<nixpkgs>' -A qemu_kvm.ga)/bin/qemu-ga --statedir /run<enter>",
  ]

  ssh_username = "root"
  ssh_password = local.ssh_password
  ssh_timeout  = "15m"
}

build {
  name    = "nixos-template"
  sources = ["source.proxmox-iso.nixos_template"]

  provisioner "shell" {
    inline = [
      "nix --extra-experimental-features 'nix-command flakes' run git+https://gitea.${var.domain}/lucid-void/nixos-dotfiles.git#install-template",
    ]
  }
}
