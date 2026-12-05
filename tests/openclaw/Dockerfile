# A real OpenClaw agent for the openclaw job (tests/openclaw/acceptance.sh):
# the published npm package, pinned, on the Node it asks for. The same image
# serves the stub model, from another container, with Debian's Python.
FROM node:26-bookworm-slim@sha256:c54438ba7af5c051f986abcbd084d07111a0c442343f3c27941806a4dddcb57c
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 \
 && rm -rf /var/lib/apt/lists/*
ARG OPENCLAW_VERSION=2026.10.8
RUN npm install -g --no-audit --no-fund "openclaw@${OPENCLAW_VERSION}" \
 && openclaw --version
COPY model_stub.py agent-loop.sh openclaw.json openclaw-gateway.json /opt/openclaw-ci/
USER node
WORKDIR /home/node
CMD ["/opt/openclaw-ci/agent-loop.sh"]
