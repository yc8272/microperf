# Container the original-side agent runs in (run_parity.sh). It mirrors the
# Harbor task image (ubuntu:22.04, same packages, Docker-in-Docker) so both
# sides give the agent the same tools, and it sees only its workspace, mounted
# at /workspace/system: never the strong-base reference or the rest of the repo.
FROM node:22-bookworm-slim AS node

FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git bash python3 python3-pip iproute2 procps \
        docker.io docker-compose-v2 \
        lua-socket \
    && rm -rf /var/lib/apt/lists/*

# Node.js for the agent CLI (official build, glibc >= 2.28).
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

# Pinned agent CLI, e.g. @anthropic-ai/claude-code@2.1.346 or @openai/codex@<v>.
ARG AGENT_PACKAGE
RUN test -n "$AGENT_PACKAGE" && npm install -g "$AGENT_PACKAGE"

COPY start-dockerd.sh /usr/local/bin/start-dockerd
RUN chmod +x /usr/local/bin/start-dockerd
WORKDIR /workspace/system
