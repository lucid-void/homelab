# The only place these versions are set: the workflow reads them from here.
ARG ALPINE_VERSION=3.25
ARG KUBECTL_VERSION=1.36.8
ARG RCLONE_VERSION=1.76.1

FROM alpine:${ALPINE_VERSION}

ARG KUBECTL_VERSION
ARG RCLONE_VERSION

# upgrade: the base image lags Alpine's own package fixes.
RUN apk upgrade --no-cache \
    && apk add --no-cache \
        bash \
        curl \
        jq \
        ca-certificates \
        restic \
        # Client major must be >= the shared CNPG cluster's server major: pg_dump
        # refuses to dump a newer server. Move it with the cluster, not after it.
        postgresql19-client \
    && curl -fsSL \
        "https://downloads.rclone.org/v${RCLONE_VERSION}/rclone-v${RCLONE_VERSION}-linux-amd64.zip" \
        -o /tmp/rclone.zip \
    && unzip -q /tmp/rclone.zip -d /tmp/rclone \
    && mv /tmp/rclone/rclone-v${RCLONE_VERSION}-linux-amd64/rclone /usr/local/bin/rclone \
    && chmod +x /usr/local/bin/rclone \
    && rm -rf /tmp/rclone.zip /tmp/rclone \
    && curl -fsSL \
        "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
        -o /usr/local/bin/kubectl \
    && chmod +x /usr/local/bin/kubectl \
    && kubectl version --client

USER nobody
