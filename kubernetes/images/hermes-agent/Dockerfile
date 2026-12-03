# Hermes Agent plus what the Claude Subscription provider needs: the official
# Claude Code CLI and Nous's claude-subscription-directsdk plugin. The plugin
# drives Claude Code as a bare model client (its native tools, skills and
# CLAUDE.md are disabled), so every tool call still runs through Hermes and the
# sandbox. The `config` initContainer copies the plugin from
# /opt/hermes-plugins into /opt/data/plugins on every start.
# See design/decisions/hermes.md.
#
# Bump HERMES_VERSION together with the tag in the HelmRelease, and IMAGE_VERSION
# in .github/workflows/hermes-agent.yml.
ARG HERMES_VERSION=v0.23.5
FROM nousresearch/hermes-agent:${HERMES_VERSION}

ARG CLAUDE_CODE_VERSION=2.1.336
ARG PLUGINS_SHA=3324bf63c7ac534128c842f2bfbe1d24f73fa8db
ARG PLUGINS_SHA256=8502e46acc59b56bc871d5525dba71f5041a14d3a86ea8a626dd7edbca0586cc

# The base image starts as root (s6-overlay); keep it that way.
USER root
# npm 12 blocks install scripts by default; Claude Code's postinstall fetches
# its native binary, so allow exactly that package. The base image's global
# prefix is its bundled node dir, which is not on PATH; /usr/local/bin is, and
# the plugin also looks there.
RUN npm install -g --prefix /usr/local --no-fund --no-audit --allow-scripts=@anthropic-ai/claude-code \
      "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" && \
    npm cache clean --force && \
    claude --version && \
    curl -fsSL --retry 3 -o /tmp/plugins.tgz \
      "https://codeload.github.com/NousResearch/hermes-official-plugins/tar.gz/${PLUGINS_SHA}" && \
    echo "${PLUGINS_SHA256}  /tmp/plugins.tgz" | sha256sum -c - && \
    mkdir -p /opt/hermes-plugins && \
    tar -xzf /tmp/plugins.tgz -C /opt/hermes-plugins --strip-components=1 \
      "hermes-official-plugins-${PLUGINS_SHA}/claude-subscription-directsdk" && \
    rm -rf /tmp/plugins.tgz /opt/hermes-plugins/claude-subscription-directsdk/evals \
      /opt/hermes-plugins/claude-subscription-directsdk/assets && \
    chmod -R a+rX /opt/hermes-plugins
