# syntax=docker/dockerfile:1.4
#
# Custom goose image: official goose CLI + uv + C/C++ toolchain + Python dev +
# browser-harness (external CDP) + docling-mcp. No in-image browser.
#
# Sources / recommendations followed:
#   - Official goose image: ghcr.io/aaif-goose/goose:latest
#     (debian:bookworm-slim, non-root user `goose` UID 1000, binary at
#      /usr/local/bin/goose, config at /home/goose/.config/goose)
#   - Official custom-image pattern (goose BUILDING_DOCKER.md):
#     FROM ghcr.io/aaif-goose/goose:latest -> USER root -> apt-get -> USER goose
#   - uv Docker guide (docs.astral.sh/uv/guides/integration/docker):
#     COPY --from=ghcr.io/astral-sh/uv:latest /uv /uvx /bin/
#   - browser-harness install.md (github.com/browser-use/browser-harness):
#     uv tool install --python 3.11 --force browser-harness
#     browser-harness skill > <skills-dir>/browser-harness/SKILL.md
#   - docling-mcp (github.com/docling-project/docling-mcp):
#     uv tool install --python 3.11 --force docling-mcp
#     console script: docling-mcp-server
#
# Runtime: the headless browser is a SEPARATE podman pod member
# (browser.container running chromedp/headless-shell). This image does NOT
# run a browser in-process. browser-harness connects to the external browser
# via BU_CDP_URL, which is provided/validated at runtime by the deployment
# (the goose container joins the pod; the external browser member exposes
# CDP at http://127.0.0.1:9222 via the shared pod netns).

# ---------------------------------------------------------------------------
# Stage 1: uv binaries from the official distroless image (uv Docker guide).
# ---------------------------------------------------------------------------
FROM ghcr.io/astral-sh/uv:0.13.15 AS uv-bin

# ---------------------------------------------------------------------------
# Node.js 22 runtime: node/npm/npx for browser tooling (copied into the
# final goose stage below).
# ---------------------------------------------------------------------------
FROM node:22.24.0-bookworm-slim AS node-runtime

# ---------------------------------------------------------------------------
# Final stage: official goose image
# ---------------------------------------------------------------------------
FROM ghcr.io/aaif-goose/goose:1.63.0 AS base

# uv/uvx from the distroless image (recommended by the uv Docker guide).
# NOTE: for reproducible builds, pin a version:
#   COPY --from=ghcr.io/astral-sh/uv:0.13.9 /uv /uvx /bin/
COPY --from=uv-bin /uv /uvx /bin/

# Rely on uv's documented default storage paths. For the non-root `goose`
# user these already resolve under ~ (XDG fallback to $HOME):
#   UV_CACHE_DIR         -> ~/.cache/uv
#   UV_TOOL_DIR          -> ~/.local/share/uv/tools
#   UV_TOOL_BIN_DIR      -> ~/.local/bin
#   UV_PYTHON_INSTALL_DIR -> ~/.local/share/uv/python
# All under /home/goose, so goose-owned (no chown needed).
#
# Only PATH needs overriding: `uv tool install` drops browser-harness into
# ~/.local/bin, which is not on the inherited PATH.
ENV PATH="/home/goose/.local/bin:${PATH}"

# browser-harness CDP endpoint. The headless browser is EXTERNAL (a separate
# podman pod member). BU_CDP_URL is provided/validated at RUNTIME by the
# deployment: the goose container joins the pod, and the external browser
# member exposes CDP at http://127.0.0.1:9222 via the shared pod netns.
# The default below is the pod-internal CDP ingress; it is overridden and
# validated at runtime. Do NOT bake a localhost default that implies an
# in-image browser.
ENV BU_CDP_URL=http://127.0.0.1:9222

# ---------------------------------------------------------------------------
# System packages (Debian bookworm latest): C/C++ + Python dev + fonts.
# Single layer; --no-install-recommends keeps the image lean; apt lists
# removed so no package metadata survives in the image.
#
# NOTE: no browser is installed in this image (the headless browser is a
# separate pod member). libnspr4/libnss3/libfontconfig1/libuuid1 were only
# needed by the in-image headless-shell and are dropped. libexpat1 is kept
# because Python's pyexpat (XML parsing) links against it.
# ---------------------------------------------------------------------------
# System package installation requires root; the base image inherits USER goose,
# so elevate for the apt RUN below and drop back to goose for the uv tool RUN.
USER root

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        # C/C++ toolchain (gcc/g++ 12, make 4.3, cmake 3.25). libc6-dev is a
        # transitive dep of g++ and is pulled automatically.
        gcc g++ make cmake \
        # Python dev (python3.11, venv, dev headers, pip)
        python3 python3-venv python3-dev python3-pip \
        # Minimal fonts so rendered pages/screenshots contain text
        fonts-liberation fonts-noto-cjk \
        # libexpat1: Python pyexpat (XML parsing) links against it.
        # curl: general HTTP client (healthcheck / debugging).
        # git: required by `goose plugin install` to clone git-backed plugins.
        git curl libexpat1 \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# Node.js 22 runtime (node/npm/npx) for browser tooling. Copied from the
# node-runtime stage; npm/npx are re-linked into /usr/local/bin. Still under
# USER root so the copies and symlinks land in root-owned locations.
# ---------------------------------------------------------------------------
COPY --from=node-runtime /usr/local/bin/node /usr/local/bin/node
COPY --from=node-runtime /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm && \
    ln -sf ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx && \
    node --version && \
    npm --version && \
    npx --version && \
    test "$(node --version)" = "v22.24.0"

# ---------------------------------------------------------------------------
# uv tools (browser-harness + web fetch + docling-mcp) installed as uv tools.
# Runs as the goose user so all uv state lands goose-owned (no chown needed).
# `--python 3.11` reuses the system Python 3.11 already installed above
# (browser-harness requires >=3.11; mcp-server-fetch requires >=3.10;
# docling-mcp requires >=3.10), so uv resolves against the system 3.11.2
# without a managed download, avoiding a ~50MB managed CPython download.
# NOTE: if a future tool bumps its requires-python above the system Python,
# uv will fall back to a managed CPython download. Pin uv image tag for
# reproducible builds if needed.
# ddgs (web-search skill backend) is pre-installed so temporary containers
# do not re-download it on every session.
# ---------------------------------------------------------------------------
USER goose
# `--python 3.11` reuses the system Python 3.11 installed via apt above,
# avoiding a managed CPython download (~50MB). browser-harness supports
# >=3.11; mcp-server-fetch requires >=3.10; ddgs has no minimum Python
# floor; docling-mcp requires >=3.10. 3.12 is preferred by upstream
# browser-harness but 3.11 is the system version already present in the
# image, so no extra Python is pulled.
RUN uv tool install --python 3.11 --force browser-harness==0.1.16 && \
    uv tool install --python 3.11 --force mcp-server-fetch==2026.11.11 && \
    uv tool install --python 3.11 --force ddgs==9.16.1 && \
    uv tool install --python 3.11 --force docling-mcp==3.5.1 && \
    # docling-mcp pre-warm (remote-delegation mode): the server delegates
    # document conversion to a remote docling service at runtime via
    # DOCLING_MCP_CONVERSION_MODE=remote and DOCLING_MCP_SERVICE_URL.
    # We do NOT download heavy local models at build time; the remote
    # service handles conversion. Set these env vars at runtime.
    # Register the skill where goose discovers skills. `browser-harness skill`
    # already emits the full SKILL.md including its YAML frontmatter (name +
    # description), so redirect it directly — do NOT prepend another
    # frontmatter block. (goose docs: ~/.agents/skills/<name>/SKILL.md)
    mkdir -p /home/goose/.agents/skills/browser-harness && \
    browser-harness skill > /home/goose/.agents/skills/browser-harness/SKILL.md && \
    # Build-time verification: every toolchain component must work
    goose --version && \
    uv --version && \
    browser-harness --version && \
    test -x /home/goose/.local/bin/mcp-server-fetch && \
    test -x /home/goose/.local/bin/ddgs && \
    test -x /home/goose/.local/bin/docling-mcp-server && \
    gcc --version | head -n1 && \
    g++ --version | head -n1 && \
    make --version | head -n1 && \
    cmake --version | head -n1 && \
    python3 --version && \
    python3 -m pip --version && \
    test -s /home/goose/.agents/skills/browser-harness/SKILL.md

# ---------------------------------------------------------------------------
# goose plugins (git-backed). Installed as the goose user so the plugin lands
# under ~/.agents/plugins (<plugin-name>/), goose-owned.
#
# ponytail (github.com/DietrichGebert/ponytail) is a goose plugin providing
# ponytail skills; its namespaced skill name is ponytail:ponytail.
#
# Build-time verification: `goose skills list` must report the plugin's
# namespaced skill (ponytail:ponytail), proving the plugin was installed and
# its skills are discoverable at runtime.
# ---------------------------------------------------------------------------
RUN goose plugin install https://github.com/DietrichGebert/ponytail.git && \
    goose skills list | grep -q '^ponytail:ponytail '

# ---------------------------------------------------------------------------
# taste-skill has no supported goose plugin manifest (plugin.json, .plugin/plugin.json, .goose-plugin/plugin.json, gemini-extension.json), so `goose plugin install` does not apply.
# Its single skill (frontmatter name: design-taste-frontend) is flat-copied into
# the agents skills dir, the same way browser-harness is installed.
# Pinned to tag v2.5.1 for reproducible builds.
# The skill dir is about 40 MB; the shallow clone is removed in-layer so it
# does not bloat the final image.
# Runtime Node 22 is present; the browser-check scripts need CHROME_PATH
# pointing at the external headless-shell container the subagent invokes.
# Build-time verification: `goose skills list` must report design-taste-frontend.
#
# ---------------------------------------------------------------------------
RUN git clone --depth 1 \
        --branch v2.5.1 \
        https://github.com/Leonxlnx/taste-skill.git \
        /tmp/taste-skill && \
        mkdir -p /home/goose/.agents/skills/design-taste-frontend && \
        cp -r /tmp/taste-skill/skills/taste-skill/. \
        /home/goose/.agents/skills/design-taste-frontend/ && \
        rm -rf /tmp/taste-skill && \
        goose skills list | \
        grep -q '^design-taste-frontend '

# Keep the official non-root user; WORKDIR inherited from base image.
USER goose
WORKDIR /home/goose

# Direct goose entrypoint (matches the official image default). No init
# wrapper is needed: the browser is a separate pod member, so there is no
# in-image child process to reap.
ENTRYPOINT ["sleep", "infinity"]

# Runtime health check: confirm the core toolchain is alive. The CDP probe
# is gone because the browser is external (not a port this container
# listens on). docling-mcp is an optional MCP tool (delegates to the
# pod-local docling-serve container) and is NOT gated in the healthcheck —
# a broken docling-mcp should not mark the goose container unhealthy.
HEALTHCHECK --interval=30s --timeout=15s --start-period=30s --retries=3 \
    CMD goose --version && uv --version && browser-harness --version

LABEL org.opencontainers.image.title="goose-custom" \
      org.opencontainers.image.description="goose + C/C++ + Python dev + browser-harness (external CDP) + docling-mcp" \
      org.opencontainers.image.vendor="AAIF" \
      org.opencontainers.image.source="https://github.com/aaif-goose/goose"
