# Gitea Actions runner with Nix, for Nix *evaluation* jobs from
# lucid-void/nixos-dotfiles (`nix flake check --no-build`, `nix eval`). Built on
# the plain runner image, so the runner binary and the base tools stay in one
# place. Single-user Nix owned by the unprivileged `runner` user (uid 1000): no
# daemon, no build users, no sandbox (a restricted pod has no user namespaces).
# In the pod, /nix is an emptyDir seeded from this image's /nix by an init
# container, so the root filesystem stays read-only. A PR can run any command
# here, so the image holds nothing secret. See design/decisions/gitea-actions.md.
FROM ghcr.io/lucid-void/gitea-runner:v1.0.0

# Renovate bumps this (custom manager in .github/renovate.json). The tarball is
# checked against the release's own .sha256 file, so a bump needs no hash edit.
ARG NIX_VERSION=2.36.1

USER 0
# Nix config lives on the read-only root: a job cannot edit it (it can still
# pass --option or NIX_CONFIG, so eval-only is a guard against mistakes, not a
# sandbox; the pod's memory limit and emptyDir sizes are the hard bounds).
# max-jobs = 0: no local builds at all; IFD off, so evaluation never builds.
RUN mkdir -p /nix /etc/nix && chown 1000:1000 /nix && \
    printf '%s\n' \
      'experimental-features = nix-command flakes' \
      'sandbox = false' \
      'build-users-group =' \
      'allow-import-from-derivation = false' \
      'max-jobs = 0' \
      'auto-optimise-store = false' \
      > /etc/nix/nix.conf

USER 1000
RUN cd /tmp && \
    base="https://releases.nixos.org/nix/nix-${NIX_VERSION}" && \
    file="nix-${NIX_VERSION}-x86_64-linux.tar.xz" && \
    curl -fsSL --retry 5 --retry-all-errors -o "$file" "$base/$file" && \
    curl -fsSL --retry 5 --retry-all-errors -o "$file.sha256" "$base/$file.sha256" && \
    echo "$(cat "$file.sha256")  $file" | sha256sum -c - && \
    tar -xJf "$file" && \
    # The installer builds the profile's user-environment, a local build:
    # allowed for this one step only.
    NIX_CONFIG='max-jobs = 1' "./nix-${NIX_VERSION}-x86_64-linux/install" --no-daemon --no-channel-add --no-modify-profile && \
    rm -rf /tmp/nix-* && \
    /home/runner/.nix-profile/bin/nix --version

ENV PATH=/home/runner/.nix-profile/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
