# Gitea Actions runner for the PR checks, run in host mode: jobs execute as
# processes in this container, so the image carries the tools the two scan
# workflows need (git, curl, jq, python3, tar/xz/unzip). No Node.js: the
# runner downloads its own pinned Node 24 for JavaScript actions. Runs as the
# unprivileged `runner` user; a PR can run any command here, so the image holds
# nothing secret. See design/decisions/gitea-actions.md.
FROM debian:trixie-20261020-slim

# Renovate bumps this (custom manager in .github/renovate.json). The binary is
# checked against the release's own .sha256 asset, so a bump needs no hash edit.
# Downloaded from dl.gitea.com, not gitea.com's release page: gitea.com resets
# connections from GitHub's hosted runners.
ARG GITEA_RUNNER_VERSION=6.2.0

RUN apt-get -o Acquire::Retries=3 update && \
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
      bash ca-certificates curl git jq python3 tar xz-utils unzip && \
    rm -rf /var/lib/apt/lists/* && \
    cd /tmp && \
    base="https://dl.gitea.com/gitea-runner/${GITEA_RUNNER_VERSION}" && \
    file="gitea-runner-${GITEA_RUNNER_VERSION}-linux-amd64.xz" && \
    curl -fsSL --retry 5 --retry-all-errors -o "$file" "$base/$file" && \
    curl -fsSL --retry 5 --retry-all-errors -o "$file.sha256" "$base/$file.sha256" && \
    sha256sum -c "$file.sha256" && \
    xz -d "$file" && \
    install -m 0755 "gitea-runner-${GITEA_RUNNER_VERSION}-linux-amd64" /usr/local/bin/gitea-runner && \
    rm -f /tmp/gitea-runner-* && \
    useradd --uid 1000 --user-group --create-home --home-dir /home/runner --shell /bin/bash runner

USER 1000
WORKDIR /home/runner
ENTRYPOINT ["gitea-runner"]
