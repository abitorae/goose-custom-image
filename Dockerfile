# syntax=docker/dockerfile:1.9@sha256:fe40cf4e92cd0c467be2cfc30657a680ae2398318afd50b0c80585784c604f28
#
# Custom goose image: official goose CLI + uv + C/C++ toolchain + Python dev +
# browser-harness (external CDP) + docling-mcp + officecli + officecli skills.
# No in-image browser.
#
# Sources / recommendations followed:
#   - Official goose image: ghcr.io/aaif-goose/goose:1.63.0
#     (debian:bookworm-slim, non-root user `goose` UID 1000, binary at
#      /usr/local/bin/goose, config at /home/goose/.config/goose)
#   - Official custom-image pattern (goose BUILDING_DOCKER.md):
#     FROM ghcr.io/aaif-goose/goose:<version> -> USER root -> apt-get -> USER goose
#   - uv Docker guide (docs.astral.sh/uv/guides/integration/docker):
#     COPY --from=ghcr.io/astral-sh/uv:<version> /uv /uvx /bin/
#   - browser-harness install.md (github.com/browser-use/browser-harness):
#     uv tool install --python 3.11 --force browser-harness
#     browser-harness skill > <skills-dir>/browser-harness/SKILL.md
#   - docling-mcp (github.com/docling-project/docling-mcp):
#     uv tool install --python 3.11 --force docling-mcp
#     console script: docling-mcp-server
#   - OfficeCLI (github.com/iOfficeAI/OfficeCLI): pinned release asset
#     officecli-linux-x64 -> /opt/officecli + /usr/local/bin symlink, the
#     project's own .oss-scanner/Dockerfile container pattern
#
# Runtime: the headless browser is a SEPARATE podman pod member
# (browser.container running chromedp/headless-shell). This image does NOT
# run a browser in-process. browser-harness connects to the external browser
# via BU_CDP_URL, which is provided/validated at runtime by the deployment
# (the goose container joins the pod; the external browser member exposes
# CDP at http://127.0.0.1:9222 via the shared pod netns).
#
# Reproducibility: every base image is pinned by tag AND by manifest-list
# digest, so a moved tag cannot silently change the build. Bump tag and digest
# together (digest = `docker buildx imagetools inspect <ref>`). The git
# skill/plugin clones are pinned to a tag AND asserted against the tag's commit
# SHA, so a force-pushed (moved) tag fails the build instead of silently
# changing it. uv tool transitive dependencies are pinned via constraints.txt.
# The OfficeCLI release asset is pinned by release tag AND checked against the
# sha256 published in that release's SHA256SUMS asset, so a re-uploaded asset
# fails the build instead of silently changing the image.

# Node.js runtime version: single source of truth for the node-runtime stage
# tag below and for the version assertion in the node-install RUN. Declared
# globally (before the first FROM) so the FROM line can interpolate it; the
# final stage re-declares it to use it in a RUN. The digest stays pinned on the
# FROM line, so bump tag and digest together.
ARG NODE_VERSION=22.24.0

# ---------------------------------------------------------------------------
# Stage 1: uv binaries from the official distroless image (uv Docker guide).
# ---------------------------------------------------------------------------
FROM ghcr.io/astral-sh/uv:0.13.15@sha256:9e1afff0fa28872489c48436636abdb8b81f1a7cb4ad2052e73cb28b834f0027 AS uv-bin

# ---------------------------------------------------------------------------
# Node.js 22 runtime: node/npm/npx for browser tooling (copied into the
# final goose stage below).
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim@sha256:c88745c2d38bc82ba20d2bdfdb18423b1d2b8968dbcfc6dbae140044ed14b31e AS node-runtime

# ---------------------------------------------------------------------------
# Final stage: official goose image
# ---------------------------------------------------------------------------
FROM ghcr.io/aaif-goose/goose:1.63.0@sha256:1638ed89aec0543d70651825d9b19c1b517740a27fc0ede8ac1fc01202567b34 AS base

# Bash with pipefail for every shell-form RUN/CMD in this stage: a failure
# anywhere in a `|` pipeline fails the step instead of being masked by the
# last command (hadolint DL4006).
SHELL ["/bin/bash","-o","pipefail","-c"]

# OCI label inputs (consumed by the LABEL block at the end of this file).
ARG GOOSE_VERSION=1.63.0
ARG VCS_REF=unknown

# uv/uvx from the distroless image (recommended by the uv Docker guide).
# The source image is pinned by tag + digest above, so the binaries are
# reproducible without a separate version pin here.
COPY --from=uv-bin /uv /uvx /bin/

# Rely on uv's documented default storage paths. For the non-root `goose`
# user these already resolve under ~ (XDG fallback to $HOME):
#   UV_CACHE_DIR         -> ~/.cache/uv
#   UV_TOOL_DIR          -> ~/.local/share/uv/tools
#   UV_TOOL_BIN_DIR      -> ~/.local/bin
#   UV_PYTHON_INSTALL_DIR -> ~/.local/share/uv/python
# All under /home/goose, so goose-owned (no chown needed).
#
# PATH needs overriding: `uv tool install` drops browser-harness into
# ~/.local/bin, which is not on the inherited PATH. NPM_CONFIG_PREFIX points
# npm's global installs at a goose-owned dir under $HOME (the inherited prefix
# /usr/local is root-owned, so `npm install -g` as the runtime user would fail
# with EACCES); its bin dir is added to PATH so globally installed CLIs resolve.
ENV NPM_CONFIG_PREFIX=/home/goose/.npm-global
ENV PATH="/home/goose/.local/bin:/home/goose/.npm-global/bin:${PATH}"

# browser-harness CDP endpoint. The headless browser is EXTERNAL (a separate
# podman pod member). BU_CDP_URL is provided/validated at RUNTIME by the
# deployment: the goose container joins the pod, and the external browser
# member exposes CDP at http://127.0.0.1:9222 via the shared pod netns.
# The default below is that pod-internal loopback ingress (the pod shares one
# network namespace, so 127.0.0.1 reaches the browser member, NOT a browser
# inside this image). Override it at runtime for any other topology.
ENV BU_CDP_URL=http://127.0.0.1:9222

# browser-harness wraps every CLI call in telemetry. Disable it in-image (the
# healthcheck and any in-container use stay silent). BH_TELEMETRY=0 is the
# documented opt-out.
ENV BH_TELEMETRY=0

# docling-mcp conversion mode: delegate document conversion to the pod-local
# docling-serve container (remote) instead of downloading local models at
# build time. The service URL is still supplied at runtime via
# DOCLING_MCP_SERVICE_URL.
ENV DOCLING_MCP_CONVERSION_MODE=remote

# OfficeCLI container settings. OFFICECLI_NO_AUTO_RESIDENT=1 disables the
# background resident process that keeps a document in memory between
# commands (the project's own container convention, .oss-scanner/Dockerfile);
# OFFICECLI_SKIP_UPDATE=1 disables the background auto-update check, which
# cannot work in an immutable image layer.
ENV OFFICECLI_NO_AUTO_RESIDENT=1
ENV OFFICECLI_SKIP_UPDATE=1

# ---------------------------------------------------------------------------
# System packages (Debian bookworm latest): C/C++ + Python dev + fonts.
# Single layer; --no-install-recommends keeps the image lean. Both the apt
# archive cache (/var/cache/apt) and the downloaded package indexes
# (/var/lib/apt/lists) are BuildKit cache mounts, so rebuilds reuse them
# without bloating layers; that also makes `apt-get clean` pointless (it would
# only clear the cache mount), so it is omitted. The lists are deliberately NOT
# deleted (`rm -rf /var/lib/apt/lists/*`): that would empty the cache mount and
# force the next build to re-download every index.
#
# NOTE: no browser is installed in this image (the headless browser is a
# separate pod member). libnspr4/libnss3/libfontconfig1/libuuid1 were only
# needed by the in-image headless-shell and are dropped. libexpat1 is kept
# because Python's pyexpat (XML parsing) links against it.
# ---------------------------------------------------------------------------
# System package installation requires root; the base image inherits USER goose,
# so elevate for the apt RUN below and drop back to goose for the uv tool RUN.
USER root

# Debian packages are intentionally unpinned: bookworm point releases move
# patch versions, and the base image digest above already fixes the snapshot.
ARG DEBIAN_FRONTEND=noninteractive
# hadolint ignore=DL3008
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && \
    apt-get install -y --no-install-recommends \
        # C/C++ toolchain (gcc/g++ 12, make 4.3, cmake 3.25). libc6-dev is a
        # transitive dep of g++ and is pulled automatically.
        gcc g++ make cmake \
        # Python dev (python3.11, venv, dev headers, pip)
        python3 python3-venv python3-dev python3-pip \
        # Minimal fonts so rendered pages/screenshots contain text
        fonts-liberation fonts-noto-cjk \
        # libexpat1: Python pyexpat (XML parsing) links against it.
        # libatomic1: Node 22's V8/ICU can link against libatomic; it is only
        # an implicit dependency of the Node runtime, so install it explicitly
        # rather than rely on another package pulling it in.
        # ca-certificates: TLS roots for curl/git/uv (only a Recommends of
        # curl, so it must be explicit under --no-install-recommends).
        # curl: general HTTP client (healthcheck / debugging).
        # git: required by `goose plugin install` and the skill clones.
        # tini: PID 1 init that reaps orphans and forwards SIGTERM (ENTRYPOINT).
        git curl ca-certificates libexpat1 libatomic1 tini

# ---------------------------------------------------------------------------
# Node.js 22 runtime (node/npm/npx) for browser tooling. Copied from the
# node-runtime stage; npm/npx are re-linked into /usr/local/bin. Still under
# USER root so the copies and symlinks land in root-owned locations.
# corepack ships inside node_modules but its bin shim is not copied, so it
# would be dead weight here; it is removed rather than shipped unusable.
# ---------------------------------------------------------------------------
# Stage-local copy of the global NODE_VERSION so the RUN below can use it
# (global ARGs are only in scope for FROM lines until re-declared per stage).
ARG NODE_VERSION

COPY --from=node-runtime /usr/local/bin/node /usr/local/bin/node
COPY --from=node-runtime /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -sf ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm && \
    ln -sf ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx && \
    rm -rf /usr/local/lib/node_modules/corepack && \
    node --version && \
    npm --version && \
    npx --version && \
    test "$(node --version)" = "v${NODE_VERSION}"

# ---------------------------------------------------------------------------
# OfficeCLI (github.com/iOfficeAI/OfficeCLI): self-contained .NET binary for
# .docx/.xlsx/.pptx (no LibreOffice/Java/Python runtime needed). Installed
# from the pinned release asset, not install.sh: install.sh always targets
# $HOME/.local/bin and has no prefix/sudo option, so it cannot produce a
# root-owned /usr/local/bin install.
#
# Layout mirrors the project's own container pattern (.oss-scanner/Dockerfile):
# the binary lives in /opt/officecli and is symlinked into /usr/local/bin, so
# it is on the default PATH for every user (including the runtime UID 1000).
# Still under USER root so both paths are root-owned.
#
# Reproducibility: the release tag is pinned AND the downloaded asset is
# checked against the sha256 published in that release's SHA256SUMS asset, so
# a re-uploaded asset fails the build instead of silently changing the image.
# Bump OFFICECLI_VERSION and the expected digest together.
#
# Build-time verification: `officecli --version` (documented in the project
# README) must print the pinned version, and the symlink must resolve to an
# executable. The MCP server (`officecli mcp`, stdio) is NOT started here.
#
# Runtime note: no goose config.yaml is baked into this image (the base image
# ships /home/goose/.config/goose/config.yaml and overwriting it would drop
# the base config). Register the officecli MCP extension at runtime instead,
# the same way docling-mcp is handled: type stdio, cmd `officecli`,
# args ["mcp"].
# ---------------------------------------------------------------------------
ARG OFFICECLI_VERSION=1.0.167
ARG OFFICECLI_SHA256=9ed340e1ca20cb4a99f6d970777d835d01b4f5860dbf48c03551b521912f2505
RUN mkdir -p /opt/officecli && \
    curl -fsSL --retry 3 -o /opt/officecli/officecli \
        "https://github.com/iOfficeAI/OfficeCLI/releases/download/v${OFFICECLI_VERSION}/officecli-linux-x64" && \
    echo "${OFFICECLI_SHA256}  /opt/officecli/officecli" | sha256sum -c - && \
    chmod 0755 /opt/officecli/officecli && \
    ln -sf /opt/officecli/officecli /usr/local/bin/officecli && \
    test -x /usr/local/bin/officecli && \
    test "$(officecli --version)" = "${OFFICECLI_VERSION}"

# ---------------------------------------------------------------------------
# Pinned transitive dependency constraints for the uv tool installs below.
# `uv tool install <pkg>==<ver>` pins only the top-level package; everything it
# pulls in would float to whatever the index serves at build time. This file
# pins the full resolved set (see its header for provenance + the exact
# regeneration command). It is bind-mounted into the uv tool RUN below (not
# COPYed), so no build-only artifact ever enters an image layer.
# NOTE: constraints.txt was compiled for linux/amd64 (x86_64-manylinux_2_28);
# an arm64 build needs a per-arch constraints file (regenerate with
# --python-platform aarch64-manylinux_2_28).
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# uv tools (browser-harness + web fetch + docling-mcp) installed as uv tools.
# Runs as the goose user so all uv state lands goose-owned (no chown needed).
# `--python 3.11` reuses the system Python 3.11 already installed above
# (browser-harness requires >=3.11; mcp-server-fetch requires >=3.10;
# docling-mcp requires >=3.10), so uv resolves against the system 3.11.2
# without a managed download, avoiding a ~50MB managed CPython download.
# NOTE: if a future tool bumps its requires-python above the system Python,
# uv will fall back to a managed CPython download.
# ddgs (web-search skill backend) is pre-installed so temporary containers
# do not re-download it on every session.
#
# Reproducibility: each tool is pinned by `==` AND resolved against
# constraints.txt (--constraints), which pins the transitive set too.
# Bump a top-level pin, then regenerate constraints.txt (run from the repo root):
#   printf '%s\n' 'browser-harness==0.1.16' 'mcp-server-fetch==2026.11.11' \
#       'ddgs==9.16.1' 'docling-mcp==3.5.1' > /tmp/reqs.in
#   uv pip compile --python-version 3.11 \
#       --python-platform x86_64-manylinux_2_28 /tmp/reqs.in -o constraints.txt
# LIMITATION: pins, not hashes, so a re-uploaded wheel can still change bytes;
# hashes would have to be regenerated per platform/arch. See constraints.txt.
# ---------------------------------------------------------------------------
USER goose
# `--python 3.11` reuses the system Python 3.11 installed via apt above,
# avoiding a managed CPython download (~50MB). browser-harness supports
# >=3.11; mcp-server-fetch requires >=3.10; ddgs has no minimum Python
# floor; docling-mcp requires >=3.10. 3.12 is preferred by upstream
# browser-harness but 3.11 is the system version already present in the
# image, so no extra Python is pulled.
RUN --mount=type=bind,source=constraints.txt,target=/tmp/constraints.txt \
    uv tool install --constraints /tmp/constraints.txt --python 3.11 --force browser-harness==0.1.16 && \
    uv tool install --constraints /tmp/constraints.txt --python 3.11 --force mcp-server-fetch==2026.11.11 && \
    uv tool install --constraints /tmp/constraints.txt --python 3.11 --force ddgs==9.16.1 && \
    uv tool install --constraints /tmp/constraints.txt --python 3.11 --force docling-mcp==3.5.1 && \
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
    test -s /home/goose/.agents/skills/browser-harness/SKILL.md && \
    # GOOSE_VERSION drift guard: the base-image tag above and the ARG must
    # match the goose binary actually installed (goose prints a leading space,
    # so awk takes the first whitespace-delimited field).
    test "$(goose --version | awk '{print $1}')" = "${GOOSE_VERSION}" && \
    # Drop the uv wheel cache (~237 MB of wheels) so it is not baked into
    # this layer; the tools are already installed, the cache is build-only.
    uv cache clean

# ---------------------------------------------------------------------------
# goose plugins (git-backed). Installed as the goose user so the plugin lands
# under ~/.agents/plugins (<plugin-name>/), goose-owned.
#
# ponytail (github.com/DietrichGebert/ponytail) is a goose plugin providing
# ponytail skills; its namespaced skill name is ponytail:ponytail.
#
# Pinned to tag v5.4.0. The tag is additionally pinned to its commit SHA
# (4b36f09c2754e7663f93afe1ee8b79b684e59356), asserted right after the clone:
# a force-pushed/moved tag cannot silently change what ends up in the image.
# `goose plugin install` runs a plain `git clone` of the
# URL it is handed (no ref/branch option), so the tag is applied by cloning
# the repo here and installing from the local checkout. Side effect: the
# recorded plugin source is /tmp/ponytail, so `goose plugin update ponytail`
# cannot re-fetch it — bump the tag below and rebuild instead.
#
# Build-time verification: `goose skills list` must report the plugin's
# namespaced skill (ponytail:ponytail), proving the plugin was installed and
# its skills are discoverable at runtime.
#
# The installed plugin is pruned in-layer: its .git history and the
# non-runtime dirs (tests/, benchmarks/, docs/, i18n/) are removed, keeping
# only skills/, plugin.json and LICENSE. The skills-list check below runs
# after the prune, so it proves the pruned plugin still loads.
# ---------------------------------------------------------------------------
RUN git clone --depth 1 --branch v5.4.0 \
        https://github.com/DietrichGebert/ponytail.git /tmp/ponytail && \
    test "$(git -C /tmp/ponytail rev-parse HEAD)" = "4b36f09c2754e7663f93afe1ee8b79b684e59356" && \
    goose plugin install /tmp/ponytail && \
    rm -rf /tmp/ponytail && \
    rm -rf /home/goose/.agents/plugins/ponytail/.git \
        /home/goose/.agents/plugins/ponytail/tests \
        /home/goose/.agents/plugins/ponytail/benchmarks \
        /home/goose/.agents/plugins/ponytail/docs \
        /home/goose/.agents/plugins/ponytail/i18n && \
    goose skills list | grep '^ponytail:ponytail ' >/dev/null

# ---------------------------------------------------------------------------
# taste-skill has no supported goose plugin manifest (plugin.json,
# .plugin/plugin.json, .goose-plugin/plugin.json, gemini-extension.json), so
# `goose plugin install` does not apply. Its single skill (frontmatter name:
# design-taste-frontend) is flat-copied into the agents skills dir, the same
# way browser-harness is installed. Pinned to tag v2.5.1 for reproducible
# builds, and additionally to its commit SHA
# (f6b76575f949707b4e3c37cd86cb44b0b98643e8), asserted right after the clone:
# a force-pushed/moved tag cannot silently change what ends up in the image.
#
# Only the skill directory itself is copied: the repo's git history, tests and
# top-level docs never enter the image, and the shallow clone is removed
# in-layer. The ~37 MB under assets/ is the skill's own photo/icon/layout
# library, referenced by SKILL.md and by the scripts' manifests, so it is kept
# (pruning it would break the skill's documented assets).
#
# Runtime Node 22 is present; the browser-check scripts need CHROME_PATH
# pointing at the external headless-shell container the subagent invokes.
# Build-time verification: `goose skills list` must report design-taste-frontend.
# ---------------------------------------------------------------------------
RUN git clone --depth 1 \
        --branch v2.5.1 \
        https://github.com/Leonxlnx/taste-skill.git \
        /tmp/taste-skill && \
        test "$(git -C /tmp/taste-skill rev-parse HEAD)" = "f6b76575f949707b4e3c37cd86cb44b0b98643e8" && \
        mkdir -p /home/goose/.agents/skills/design-taste-frontend && \
        cp -a /tmp/taste-skill/skills/taste-skill/. \
        /home/goose/.agents/skills/design-taste-frontend/ && \
        rm -rf /tmp/taste-skill && \
        goose skills list | \
        grep '^design-taste-frontend ' >/dev/null

# ---------------------------------------------------------------------------
# humanizer agent skill (blader/humanizer, rewrites AI-sounding prose). Pinned
# to tag v5.0.2 for reproducible builds, and additionally to its commit SHA
# (772ddef05eaca885ea74a24eb3ff56c96a200a3b), asserted right after the clone:
# a force-pushed/moved tag cannot silently change what ends up in the image.
#
# Installed by cloning the repo and copying its single self-contained SKILL.md
# (no repo-relative references) into the goose skills dir. This avoids the
# `npx skills` CLI entirely: no npm download, no telemetry, no npm cache in the
# image, and only the 21 KB SKILL.md is kept.
# Build-time verification: the SKILL.md must be non-empty and
# `goose skills list` must report humanizer.
# ---------------------------------------------------------------------------
RUN git clone --depth 1 --branch v5.0.2 \
        https://github.com/blader/humanizer.git /tmp/humanizer && \
    test "$(git -C /tmp/humanizer rev-parse HEAD)" = "772ddef05eaca885ea74a24eb3ff56c96a200a3b" && \
    mkdir -p /home/goose/.agents/skills/humanizer && \
    cp /tmp/humanizer/SKILL.md /home/goose/.agents/skills/humanizer/SKILL.md && \
    rm -rf /tmp/humanizer && \
    test -s /home/goose/.agents/skills/humanizer/SKILL.md && \
    goose skills list | grep '^humanizer ' >/dev/null

# ---------------------------------------------------------------------------
# humanizer-zh agent skill (op7418/Humanizer-zh, Chinese localization of
# blader/humanizer). The repo has NO git tags, so it is pinned directly to
# commit SHA f4518a8eab97b8bfebc66a89d34320a89bef6930 (main HEAD at build
# authoring time); the clone is asserted against that SHA so a force-push
# fails the build instead of silently changing the image.
# Only the self-contained root SKILL.md is kept (plus LICENSE); README,
# CHANGELOG and tests/ never enter the image.
# Build-time verification: `goose skills list` must report humanizer-zh.
# ---------------------------------------------------------------------------
RUN git clone --depth 1 \
        https://github.com/op7418/Humanizer-zh.git /tmp/humanizer-zh && \
    test "$(git -C /tmp/humanizer-zh rev-parse HEAD)" = "f4518a8eab97b8bfebc66a89d34320a89bef6930" && \
    mkdir -p /home/goose/.agents/skills/humanizer-zh && \
    cp /tmp/humanizer-zh/SKILL.md /home/goose/.agents/skills/humanizer-zh/SKILL.md && \
    cp /tmp/humanizer-zh/LICENSE /home/goose/.agents/skills/humanizer-zh/LICENSE && \
    rm -rf /tmp/humanizer-zh && \
    test -s /home/goose/.agents/skills/humanizer-zh/SKILL.md && \
    goose skills list | grep '^humanizer-zh ' >/dev/null

# ---------------------------------------------------------------------------
# OfficeCLI agent skills (github.com/iOfficeAI/OfficeCLI, skills/). The
# OfficeCLI binary embeds these skills, but goose is not a detected agent, so
# the on-disk skill files are installed for goose discovery. One umbrella skill
# (officecli) plus 10 sub-skills, each copied as a whole folder so companion
# files (e.g. morph-ppt/reference/ style libraries) are preserved.
#
# Pinned to tag v1.0.167 (the same version as the binary above) for
# reproducible builds, and additionally to its commit SHA
# (0a437dd50df5e4dd31fed61e217f1cb006cc1e38), asserted right after the clone:
# a force-pushed/moved tag cannot silently change what ends up in the image.
#
# Cross-skill link caveat: OfficeCLI's own installer rewrites the markdown
# links between skills; this manual copy skips that step. The shipped skills
# have no `[text](../officecli-*/...)` links; their cross-skill references are
# repo-root-relative backticked paths like `skills/officecli-pptx/SKILL.md`,
# which do NOT resolve from ~/.agents/skills/<skill>/. The one true `../`
# reference (morph-ppt-3d/SKILL.md -> ../morph-ppt/reference/styles/INDEX.md)
# does resolve, because all 11 folders are installed as siblings.
#
# Only the skill folders are copied: the repo's git history and top-level docs
# never enter the image, and the shallow clone is removed in-layer.
# Build-time verification: every skill folder must have a non-empty SKILL.md
# and `goose skills list` must report all 11 skills.
# ---------------------------------------------------------------------------
RUN git clone --depth 1 --branch "v${OFFICECLI_VERSION}" \
        https://github.com/iOfficeAI/OfficeCLI.git /tmp/officecli-src && \
    test "$(git -C /tmp/officecli-src rev-parse HEAD)" = "0a437dd50df5e4dd31fed61e217f1cb006cc1e38" && \
    for skill in officecli officecli-pptx officecli-docx officecli-xlsx \
            morph-ppt morph-ppt-3d officecli-pitch-deck \
            officecli-academic-paper officecli-data-dashboard \
            officecli-financial-model officecli-word-form; do \
        mkdir -p "/home/goose/.agents/skills/${skill}" && \
        cp -a "/tmp/officecli-src/skills/${skill}/." \
            "/home/goose/.agents/skills/${skill}/" && \
        rm -rf "/home/goose/.agents/skills/${skill}/.git" && \
        test -s "/home/goose/.agents/skills/${skill}/SKILL.md" || exit 1; \
    done && \
    rm -rf /tmp/officecli-src && \
    for skill in officecli officecli-pptx officecli-docx officecli-xlsx \
            morph-ppt morph-ppt-3d officecli-pitch-deck \
            officecli-academic-paper officecli-data-dashboard \
            officecli-financial-model officecli-word-form; do \
        goose skills list | grep "^${skill} " >/dev/null || exit 1; \
    done

# Final runtime identity: the goose user, addressed numerically (1000:1000 —
# /etc/passwd in this image maps goose to UID/GID 1000, same as the base). The
# numeric form lets a host resolve/override the container UID (rootless podman
# --keep-id, compose user:, k8s runAsUser) without a passwd lookup, and is what
# the container actually ends up as. /home/goose is set as WORKDIR once, here;
# no earlier USER directive is repeated (the mid-build `USER goose` above only
# scopes the build steps that run as that user).
USER 1000:1000
WORKDIR /home/goose

# Entrypoint: tini runs as PID 1, reaps orphaned children and forwards
# SIGTERM/SIGINT to the process tree. CMD is the default command tini runs:
# `sleep infinity` keeps the container alive so work happens through
# `docker exec` / `podman exec`.
#
# Because the entrypoint is only `tini --`, arguments passed to `docker run`
# are appended to CMD, so both forms work:
#   docker run <image>                -> tini -- sleep infinity
#   docker run <image> goose run ...  -> tini -- goose run ...
# NOTE: this deliberately overrides the official image default
# (Entrypoint [/usr/local/bin/goose], Cmd [--help]).
ENTRYPOINT ["/usr/bin/tini","--"]
CMD ["sleep","infinity"]

# Runtime health check: only the in-image toolchain is gated. The external CDP
# endpoint is deliberately NOT probed here: the headless browser is a separate
# pod member, and a down/restarting browser member would otherwise flip this
# container to unhealthy even though goose itself is perfectly usable.
# Browser readiness is handled by a separate readiness mechanism / at runtime:
# browser-harness fails fast (visible to the agent) when BU_CDP_URL does not
# answer, and the deployment's pod readiness covers the browser member itself.
# Tradeoff accepted: a dead browser is surfaced when a tool uses it, not by
# `docker ps` health status. docling-mcp is an optional MCP tool (delegates to
# the pod-local docling-serve container) and is likewise NOT gated.
# Exec form (no shell) keeps the probe to a single direct bash process, and
# bash + pipefail matches the SHELL set for this stage. The probe deliberately
# does NOT invoke the browser-harness CLI (it wraps every call in telemetry,
# which would fire on each interval); it only checks that the binaries exist.
# BH_TELEMETRY=0 above is the belt-and-suspenders opt-out.
HEALTHCHECK --interval=60s --timeout=10s --start-period=60s --retries=3 \
    CMD ["/bin/bash","-o","pipefail","-c","goose --version >/dev/null && test -x /home/goose/.local/bin/browser-harness && test -x /usr/local/bin/node"]

LABEL org.opencontainers.image.title="goose-custom" \
      org.opencontainers.image.description="goose + C/C++ + Python dev + browser-harness (external CDP) + docling-mcp + officecli + officecli skills" \
      org.opencontainers.image.vendor="AAIF" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.source="https://github.com/abitorae/goose-custom-image" \
      org.opencontainers.image.version="${GOOSE_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}"
