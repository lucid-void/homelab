# Gitea Actions runner with Nix, for Nix *evaluation* jobs from
# lucid-void/nixos-dotfiles (`nix flake check --no-build`, `nix eval`).
# Minimal on purpose: no distro base. The final image is the static runner
# binary, the official Nix closure, and the job tools (bash, coreutils, git,
# node for JavaScript actions, ...) from a pinned nixpkgs, all under /nix.
# Single-user Nix owned by the unprivileged `runner` user (uid 1000): no daemon,
# no build users, no sandbox (a restricted pod has no user namespaces). In the
# pod, /nix is an emptyDir seeded from this image's /nix by an init container,
# so the root filesystem stays read-only. A PR can run any command here, so the
# image holds nothing secret. See design/decisions/gitea-actions.md.

# ── Stage 1: download, verify, install. Debian is only the build stage. ──────
FROM debian:trixie-20261020-slim AS build

# Renovate bumps all three (custom managers in .github/renovate.json).
# The runner and Nix downloads are checked against each release's own .sha256
# file, so a version bump needs no hash edit. NIXPKGS_REV is a commit on
# NIXPKGS_BRANCH; the tools are substituted from cache.nixos.org, never built.
ARG GITEA_RUNNER_VERSION=6.2.1
ARG NIX_VERSION=2.36.1
ARG NIXPKGS_BRANCH=nixos-26.11
ARG NIXPKGS_REV=1fbe61b5b2777efca71359c92e61e1a638760997

RUN apt-get -o Acquire::Retries=3 update && \
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
      ca-certificates curl xz-utils && \
    rm -rf /var/lib/apt/lists/* && \
    useradd --uid 1000 --user-group --create-home --home-dir /home/runner --shell /bin/bash runner && \
    mkdir -p /nix /out/usr/local/bin && chown 1000:1000 /nix && \
    cd /tmp && \
    base="https://dl.gitea.com/gitea-runner/${GITEA_RUNNER_VERSION}" && \
    file="gitea-runner-${GITEA_RUNNER_VERSION}-linux-amd64.xz" && \
    curl -fsSL --retry 5 --retry-all-errors -o "$file" "$base/$file" && \
    curl -fsSL --retry 5 --retry-all-errors -o "$file.sha256" "$base/$file.sha256" && \
    sha256sum -c "$file.sha256" && \
    xz -d "$file" && \
    install -m 0755 "gitea-runner-${GITEA_RUNNER_VERSION}-linux-amd64" /out/usr/local/bin/gitea-runner && \
    rm -f /tmp/gitea-runner-* && \
    # Build-stage nix.conf. The installer and nix-env build the profile's
    # user-environment, a local build: allowed in this stage only (the final
    # nix.conf sets max-jobs = 0). No .drv files kept, so the image holds
    # only the runtime closure.
    mkdir -p /etc/nix && printf '%s\n' \
      'sandbox = false' \
      'build-users-group =' \
      'max-jobs = 1' \
      'keep-derivations = false' \
      > /etc/nix/nix.conf

USER 1000
ENV USER=runner
RUN cd /tmp && \
    base="https://releases.nixos.org/nix/nix-${NIX_VERSION}" && \
    file="nix-${NIX_VERSION}-x86_64-linux.tar.xz" && \
    curl -fsSL --retry 5 --retry-all-errors -o "$file" "$base/$file" && \
    curl -fsSL --retry 5 --retry-all-errors -o "$file.sha256" "$base/$file.sha256" && \
    echo "$(cat "$file.sha256")  $file" | sha256sum -c - && \
    tar -xJf "$file" && \
    "./nix-${NIX_VERSION}-x86_64-linux/install" --no-daemon --no-channel-add --no-modify-profile && \
    rm -rf /tmp/nix-* && \
    /home/runner/.nix-profile/bin/nix-env \
      -f "https://github.com/NixOS/nixpkgs/archive/${NIXPKGS_REV}.tar.gz" \
      -iA bashInteractive coreutils findutils gnugrep gnused gawk diffutils \
          gnutar gzip xz gitMinimal nodejs-slim_24 cacert && \
    /home/runner/.nix-profile/bin/nix-collect-garbage && \
    /home/runner/.nix-profile/bin/nix --version && \
    /home/runner/.nix-profile/bin/git --version && \
    /home/runner/.nix-profile/bin/node --version

# The final image's /etc: passwd and group for uid 1000, the CA bundle as a
# real file, and nix.conf on what will be the read-only root.
# max-jobs = 0: no local builds at all; IFD off, so evaluation never builds.
# A job can still pass --option or NIX_CONFIG, so eval-only guards against
# mistakes, not malice; the pod's memory limit and emptyDir sizes are the hard
# bounds.
USER 0
RUN mkdir -p /out/etc/nix /out/etc/ssl/certs /out/bin /out/usr/bin /out/tmp && \
    chmod 1777 /out/tmp && \
    printf 'root:x:0:0:root:/root:/bin/sh\nrunner:x:1000:1000:runner:/home/runner:/bin/sh\n' > /out/etc/passwd && \
    printf 'root:x:0:\nrunner:x:1000:\n' > /out/etc/group && \
    printf 'hosts: files dns\n' > /out/etc/nsswitch.conf && \
    cp -L /home/runner/.nix-profile/etc/ssl/certs/ca-bundle.crt /out/etc/ssl/certs/ca-certificates.crt && \
    printf '%s\n' \
      'experimental-features = nix-command flakes' \
      'sandbox = false' \
      'build-users-group =' \
      'allow-import-from-derivation = false' \
      'max-jobs = 0' \
      > /out/etc/nix/nix.conf && \
    ln -s /home/runner/.nix-profile/bin/bash /out/bin/sh && \
    ln -s /home/runner/.nix-profile/bin/bash /out/bin/bash && \
    ln -s /home/runner/.nix-profile/bin/env /out/usr/bin/env

# ── Stage 2: the runtime image, from scratch ─────────────────────────────────
FROM scratch
COPY --from=build /out/ /
COPY --from=build --chown=1000:1000 /nix /nix
COPY --from=build --chown=1000:1000 /home/runner /home/runner

ENV PATH=/home/runner/.nix-profile/bin:/usr/local/bin \
    HOME=/home/runner \
    USER=runner \
    NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    GIT_SSL_CAINFO=/etc/ssl/certs/ca-certificates.crt

USER 1000
WORKDIR /home/runner
ENTRYPOINT ["/usr/local/bin/gitea-runner"]
