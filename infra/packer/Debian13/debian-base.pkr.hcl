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

variable "TZ" {
  type    = string
  default = "local"
}

variable "ssh_username" {
  type    = string
  default = "root"
}

variable "ssh_password" {
  type      = string
  sensitive = true
}

variable "proxmox_skip_tls_verify" {
  type    = bool
  default = false
}

variable "ssh_public_key" {
  type      = string
  sensitive = true
}

variable "hashed_password" {
  type      = string
  sensitive = true
}

locals {
  build_date    = formatdate("YYYY-MM-DD", timestamp())
  template_name = "debian-13-base"
}

source "proxmox-iso" "debian_base" {
  proxmox_url              = var.proxmox_api_url
  username                 = var.proxmox_api_token_id
  token                    = var.proxmox_api_token_secret
  insecure_skip_tls_verify = var.proxmox_skip_tls_verify
  node                     = var.proxmox_node
  vm_id                    = 3000

  vm_name              = local.template_name
  template_description = "Debian 13 (Trixie) cloud-init base image — built by Packer on ${local.build_date}"


  boot_iso {
    type             = "scsi"
    iso_url          = "https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/debian-13.4.0-amd64-netinst.iso"
    iso_checksum     = "sha256:0b813535dd76f2ea96eff908c65e8521512c92a0631fd41c95756ffd7d4896dc"
    unmount          = true
    iso_storage_pool = var.proxmox_iso_storage
  }

  cpu_type   = "host"
  cores      = 4
  memory     = 4096
  os         = "l26"
  qemu_agent = true

  scsi_controller = "virtio-scsi-single"
  disks {
    type         = "scsi"
    disk_size    = "40G"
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

  boot_command = [
    "<esc><wait>auto url=http://{{ .HTTPIP }}:{{ .HTTPPort }}/preseed.cfg<enter>"
  ]
  boot_wait = "10s"

  http_content = {
    "/preseed.cfg" = templatefile("http/preseed.cfg.tpl", {
      user     = var.ssh_username,
      password = var.ssh_password,
      TZ       = var.TZ
    })
  }

  ssh_username           = var.ssh_username
  ssh_password           = var.ssh_password
  ssh_timeout            = "30m"
  ssh_handshake_attempts = 15
}

build {
  name    = "debian-base"
  sources = ["source.proxmox-iso.debian_base"]

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline          = ["cloud-init status --wait || true"]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline = [
      "set -euo pipefail",

      "export DEBIAN_FRONTEND=noninteractive",
      "apt-get update -qq",
      "apt-get upgrade -y -qq",

      "apt-get install -y -qq curl wget gnupg2 ca-certificates apt-transport-https lsb-release python3 python3-pip cloud-guest-utils nftables chrony rsync vim htop jq less sudo git zsh resolvconf",

      "apt-get remove -y dhcpcd dhcpcd5 || true",

      # Keep: on Debian 13 cloud-init DNS never reaches resolv.conf, so without this clones have no DNS.
      "printf 'nameserver 172.16.20.7\\nnameserver 172.16.20.53\\n' > /etc/resolvconf/resolv.conf.d/base",
      "resolvconf -u",
    ]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline = [
      "set -euo pipefail",

      "groupadd --gid 2200 labops",

      "groupadd --gid 2201 void",

      "groupadd --gid 2202 docker",

      "useradd --uid 2201 --gid 2201 --groups sudo,labops,docker --create-home --shell $(which zsh) --comment 'Lab operator' void",
      "echo 'void:${var.hashed_password}' | chpasswd -e",

      "useradd --uid 2202 --gid 2202 --groups labops --no-create-home --shell /usr/sbin/nologin --comment 'Docker daemon user' docker",

      "usermod -aG labops ${var.ssh_username}",

      "mkdir -p /home/void/.ssh",
      "chmod 700 /home/void/.ssh",
      "curl -s https://github.com/lucid-void.keys >> /home/void/.ssh/authorized_keys",
      "chmod 600 /home/void/.ssh/authorized_keys",
      "chown -R void:void /home/void/.ssh",

      "git clone https://github.com/lucid-void/dotfiles /home/void/.dotfiles",
      "chown -R void:void /home/void/.dotfiles",
    ]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline = [
      "set -euo pipefail",

      "install -d -m 2775 -o void   -g labops /opt/compose",
      "install -d -m 2775 -o docker -g labops /opt/volumes",

      "printf 'umask 0002\\n' > /etc/profile.d/labops.sh",
      "chmod 644 /etc/profile.d/labops.sh",
    ]
  }


  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline = [
      "set -euo pipefail",

      "cloud-init clean --logs",

      "printf 'datasource_list: [ NoCloud, ConfigDrive ]\\n' > /etc/cloud/cloud.cfg.d/99_proxmox.cfg",
    ]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline = [
      "set -euo pipefail",
      "sed -i 's/^#*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config",
      "sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config",
      "sed -i 's/^#*PubkeyAuthentication.*/PubkeyAuthentication yes/' /etc/ssh/sshd_config",
      "sed -i 's/^#*ChallengeResponseAuthentication.*/ChallengeResponseAuthentication no/' /etc/ssh/sshd_config",

      "mkdir -p /home/${var.ssh_username}/.ssh",
      "echo '${var.ssh_public_key}' > /home/${var.ssh_username}/.ssh/authorized_keys",
      "chmod 600 /home/${var.ssh_username}/.ssh/authorized_keys",
      "chown -R ${var.ssh_username}:${var.ssh_username} /home/${var.ssh_username}/.ssh",
    ]
  }

  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    inline = [
      "set -euo pipefail",

      "apt-get autoremove -y -qq",
      "apt-get clean",
      "rm -rf /var/lib/apt/lists/*",

      "rm -f /etc/machine-id /var/lib/dbus/machine-id",
      "truncate -s 0 /etc/machine-id",

      "sync",
      "dd if=/dev/zero of=/zero_fill bs=1M || true",
      "rm -f /zero_fill",
      "sync",
    ]
  }
}
