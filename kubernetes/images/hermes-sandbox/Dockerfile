# The shell Hermes Agent runs commands in. Hermes reaches it over SSH
# (terminal.backend: ssh); this pod holds no Hermes secrets, no Kubernetes
# token, and only the git credentials in /etc/hermes-sandbox/git. See
# design/decisions/hermes.md.
#
# The repo CLIs (kubectl, flux, helm, kubeseal, kubeconform, kustomize) are
# baked in for offline work on the homelab repo: rendering, validating and
# sealing with kubernetes/flux/pub-cert.pem. They get no kubeconfig here;
# cluster operations go through the MCP servers, from the desktop app only.
#
# sshd runs as the unprivileged `agent` user on 2222: a non-root sshd can only
# log in as itself, which is exactly the one account this image has.
FROM debian:trixie-20261020-slim

ARG MISE_VERSION=2026.11.14
ARG MISE_SHA256=6fa596291e9758106f761fea4f8e7fac6c3e7ff4714d5c0b9a76e16068db14f6
ARG KUBECTL_VERSION=1.36.2
ARG KUBECTL_SHA256=1e9045ec32bea85da43de85f0065358529ea7c7a152eca78154fba5b58c27d82
ARG FLUX_VERSION=2.9.2
ARG FLUX_SHA256=4092b367fd060097976fb7261601f79420ecf7266328417dfd8dfee27de0e6a3
ARG HELM_VERSION=4.2.3
ARG HELM_SHA256=e9b88b4ee95b18c706839c28d3a0220e5bc470e9cd9262410c90793c45ff8b7c
ARG KUBESEAL_VERSION=0.38.4
ARG KUBESEAL_SHA256=ab5ae808b0efcb167a825b6cf7f3a7c0034bd99a6301d78db2012da651a8c0b9
ARG KUBECONFORM_VERSION=0.8.0
ARG KUBECONFORM_SHA256=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
ARG KUSTOMIZE_VERSION=5.8.1
ARG KUSTOMIZE_SHA256=029a7f0f4e1932c52a0476cf02a0fd855c0bb85694b82c338fc648dcb53a819d

RUN apt-get -o Acquire::Retries=3 update && \
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
      openssh-server openssh-sftp-server \
      bash ca-certificates curl git jq less make procps tar xz-utils unzip \
      python3 python3-venv python-is-python3 nodejs npm && \
    rm -rf /var/lib/apt/lists/* && \
    curl -fsSL --retry 3 -o /usr/local/bin/mise \
      "https://github.com/jdx/mise/releases/download/v${MISE_VERSION}/mise-v${MISE_VERSION}-linux-x64" && \
    echo "${MISE_SHA256}  /usr/local/bin/mise" | sha256sum -c - && \
    chmod 0755 /usr/local/bin/mise && \
    curl -fsSL --retry 3 -o /usr/local/bin/kubectl \
      "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl" && \
    echo "${KUBECTL_SHA256}  /usr/local/bin/kubectl" | sha256sum -c - && \
    chmod 0755 /usr/local/bin/kubectl && \
    fetch() { curl -fsSL --retry 3 -o /tmp/t.tgz "$1" && echo "$2  /tmp/t.tgz" | sha256sum -c - && \
      tar -xzf /tmp/t.tgz -C /tmp "$3" && install -m 0755 "/tmp/$3" "/usr/local/bin/$(basename "$3")" && \
      rm -rf /tmp/t.tgz "/tmp/$3"; } && \
    fetch "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/flux_${FLUX_VERSION}_linux_amd64.tar.gz" \
      "${FLUX_SHA256}" flux && \
    fetch "https://get.helm.sh/helm-v${HELM_VERSION}-linux-amd64.tar.gz" "${HELM_SHA256}" linux-amd64/helm && \
    fetch "https://github.com/bitnami-labs/sealed-secrets/releases/download/v${KUBESEAL_VERSION}/kubeseal-${KUBESEAL_VERSION}-linux-amd64.tar.gz" \
      "${KUBESEAL_SHA256}" kubeseal && \
    fetch "https://github.com/yannh/kubeconform/releases/download/v${KUBECONFORM_VERSION}/kubeconform-linux-amd64.tar.gz" \
      "${KUBECONFORM_SHA256}" kubeconform && \
    fetch "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv${KUSTOMIZE_VERSION}/kustomize_v${KUSTOMIZE_VERSION}_linux_amd64.tar.gz" \
      "${KUSTOMIZE_SHA256}" kustomize && \
    rm -rf /tmp/linux-amd64 && \
    useradd --uid 1000 --create-home --home-dir /home/agent --shell /bin/bash agent && \
    passwd -d agent && usermod -p '*' agent && \
    mkdir -p /run/sshd /etc/hermes-sandbox && \
    rm -f /etc/ssh/ssh_host_*

COPY sshd_config /etc/ssh/sshd_config
COPY gitconfig /etc/gitconfig
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0644 /etc/ssh/sshd_config /etc/gitconfig && chmod 0755 /usr/local/bin/entrypoint.sh

USER 1000:1000
WORKDIR /home/agent
EXPOSE 2222
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
