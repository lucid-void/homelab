set dotenv-load := false

export SOPS_AGE_KEY_FILE := env('SOPS_AGE_KEY_FILE', justfile_directory() / 'recovery.key')

_default:
    @just --list

# Initialize IAC backends
init:
    cd infra/packer && packer init config.pkr.hcl
    cd infra/terraform && sops exec-env secrets.sops.tfvars 'tofu init -upgrade'

build-template:
    sops exec-file --input-type binary --filename tmp-file.hcl infra/packer/credentials.sops.pkr.hcl 'packer build --var-file={} infra/packer/Debian13/debian-base.pkr.hcl'

# Update talos_version + talos_schematic_id variables in Talos/talos-base.pkr.hcl before running
build-talos-template:
    sops exec-file --input-type binary --filename tmp-file.hcl infra/packer/credentials.sops.pkr.hcl 'packer build --var-file={} infra/packer/Talos/talos-base.pkr.hcl'

# To update, set iso_url and iso_checksum in NixOS/nixos-template.pkr.hcl before running
build-nixos-template:
    sops exec-file --input-type binary --filename tmp-file.hcl infra/packer/credentials.sops.pkr.hcl 'packer build --var-file={} infra/packer/NixOS/nixos-template.pkr.hcl'

# Validate Packer templates (no build, example credentials)
validate-template:
    cd infra/packer/Debian13 && packer validate -no-warn-undeclared-var -var-file=../credentials.example.pkr.hcl debian-base.pkr.hcl
    packer validate -no-warn-undeclared-var -var-file=infra/packer/credentials.example.pkr.hcl infra/packer/Talos/talos-base.pkr.hcl
    packer validate -no-warn-undeclared-var -var-file=infra/packer/credentials.example.pkr.hcl infra/packer/NixOS/nixos-template.pkr.hcl

# Make the key OpenTofu logs in to new NixOS VMs with; prints the public half
nixos-deploy-key:
    python3 infra/terraform/nixos-secrets.py deploy-key

# Make a NixOS host's SSH key; prints the public half
nixos-host-key host:
    python3 infra/terraform/nixos-secrets.py host-key {{ quote(host) }}

# Store a NixOS host's fixed machine ID; asks for it, or reads it from a pipe
nixos-machine-id host:
    python3 infra/terraform/nixos-secrets.py machine-id {{ quote(host) }}

# Plan — outputs tfplan for review before apply
plan:
    cd infra/terraform && sops exec-file --input-type binary --filename secrets.tfvars secrets.sops.tfvars 'tofu plan --var-file={} -out=tfplan'

# Show the last plan in human-readable form
show:
    cd infra/terraform && tofu show tfplan

# TMPDIR: OpenTofu writes an uploaded key to a temporary file first; keep that in memory
# Apply the reviewed plan (never re-evaluates — applies exactly what was planned)
apply:
    cd infra/terraform && TMPDIR=/dev/shm sops exec-file --input-type binary --filename secrets.tfvars secrets.sops.tfvars 'tofu apply --var-file={} tfplan'

# Destroy all managed resources (DANGEROUS — prompts for confirmation)
destroy:
    cd infra/terraform && sops exec-file --input-type binary --filename secrets.tfvars secrets.sops.tfvars 'tofu destroy --var-file={}'

# Run all linters (packer validate on all templates, TFLint)
lint: validate-template lint-tf

lint-tf:
    cd infra/terraform && tflint

# Edit Packer secrets
edit-packer-secrets:
    sops --input-type binary infra/packer/credentials.sops.pkr.hcl

# Edit Terraform secrets
edit-tf-secrets:
    sops infra/terraform/secrets.sops.tfvars

edit-talos-secrets:
    sops kubernetes/talos/talsecret.sops.yaml

# Verify secrets are decryptable
verify-secrets:
    sops -d infra/terraform/secrets.sops.tfvars > /dev/null && echo "terraform secrets OK"
    sops --input-type binary -d infra/packer/credentials.sops.pkr.hcl > /dev/null && echo "packer secrets OK"
