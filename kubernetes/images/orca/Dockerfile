# Orca (stablyai/orca) headless server for the cluster: upstream's server-only
# build (orcad + its own bundled Node + the `orca-ide` CLI, no GTK/X11), plus the
# tools its agents run: Claude Code, git, kubectl, flux, kubeconform and mise
# (the repo's tool manager; it installs the rest of mise.toml into $HOME on first
# use). See design/decisions/orca.md.
#
# Bump ORCA_VERSION here and IMAGE_VERSION in .github/workflows/orca.yml together
# (Renovate does both in one PR); the HelmRelease tag follows once the image is
# published. Downloads are checked against the checksum file of the same release.
FROM node:24.24.0-trixie-slim

ARG ORCA_VERSION=1.4.293
ARG CLAUDE_CODE_VERSION=2.1.336
ARG KUBECTL_VERSION=1.36.7
ARG FLUX_VERSION=2.10.1
ARG KUBECONFORM_VERSION=0.8.0
ARG MISE_VERSION=2026.12.4

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates curl git openssh-client jq less procps iproute2 python3 tini && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/dl
RUN set -eux; \
    gh=https://github.com; \
    # Orca server
    curl -fsSLO --retry 3 "$gh/stablyai/orca/releases/download/v${ORCA_VERSION}/orca-server-linux-x64.tar.gz"; \
    curl -fsSLO --retry 3 "$gh/stablyai/orca/releases/download/v${ORCA_VERSION}/orca-server-sha256sums.txt"; \
    sha256sum --check --ignore-missing orca-server-sha256sums.txt; \
    mkdir -p /opt/orca-server; \
    tar -xzf orca-server-linux-x64.tar.gz -C /opt/orca-server --strip-components=1; \
    # kubectl
    curl -fsSLO --retry 3 "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl"; \
    echo "$(curl -fsSL --retry 3 https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl.sha256)  kubectl" | sha256sum -c -; \
    install -m 0755 kubectl /usr/local/bin/kubectl; \
    # flux
    curl -fsSLO --retry 3 "$gh/fluxcd/flux2/releases/download/v${FLUX_VERSION}/flux_${FLUX_VERSION}_linux_amd64.tar.gz"; \
    curl -fsSLO --retry 3 "$gh/fluxcd/flux2/releases/download/v${FLUX_VERSION}/flux_${FLUX_VERSION}_checksums.txt"; \
    sha256sum --check --ignore-missing "flux_${FLUX_VERSION}_checksums.txt"; \
    tar -xzf "flux_${FLUX_VERSION}_linux_amd64.tar.gz" -C /usr/local/bin flux; \
    # kubeconform
    curl -fsSLO --retry 3 "$gh/yannh/kubeconform/releases/download/v${KUBECONFORM_VERSION}/kubeconform-linux-amd64.tar.gz"; \
    curl -fsSLO --retry 3 "$gh/yannh/kubeconform/releases/download/v${KUBECONFORM_VERSION}/CHECKSUMS"; \
    grep ' kubeconform-linux-amd64.tar.gz$' CHECKSUMS | sha256sum -c -; \
    tar -xzf kubeconform-linux-amd64.tar.gz -C /usr/local/bin kubeconform; \
    # mise
    curl -fsSLo mise-v${MISE_VERSION}-linux-x64 --retry 3 "$gh/jdx/mise/releases/download/v${MISE_VERSION}/mise-v${MISE_VERSION}-linux-x64"; \
    curl -fsSLO --retry 3 "$gh/jdx/mise/releases/download/v${MISE_VERSION}/SHASUMS256.txt"; \
    grep " \./mise-v${MISE_VERSION}-linux-x64$" SHASUMS256.txt | sed 's# \./# #' | sha256sum -c -; \
    install -m 0755 "mise-v${MISE_VERSION}-linux-x64" /usr/local/bin/mise; \
    cd / && rm -rf /tmp/dl

RUN npm install -g --no-fund --no-audit "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" && \
    npm cache clean --force

COPY entrypoint.sh /usr/local/bin/orca-entrypoint
RUN chmod 0755 /usr/local/bin/orca-entrypoint && \
    useradd --create-home --uid 10000 --user-group --shell /bin/bash orca && \
    /opt/orca-server/bin/orca-ide serve --help >/dev/null && \
    claude --version && kubectl version --client && flux version --client && kubeconform -v && mise --version

ENV PATH=/opt/orca-server/bin:$PATH \
    HOME=/home/orca
USER 10000
WORKDIR /home/orca
EXPOSE 6768
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/orca-entrypoint"]
