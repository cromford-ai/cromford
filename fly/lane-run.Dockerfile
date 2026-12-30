# fly/lane-run.Dockerfile — the image of the Fly app `lane-run` (BH-6126).
# Built from the repo root: flyctl deploy . -c fly/lane-run.toml --build-only
# --push --image-label latest --build-arg HARNESS_COMMIT=$(git rev-parse HEAD)
# plus the five version build args named below (BH-6260, BH-7594, BH-12037) and
# --build-arg FLYCTL_VERSION=<bake.flyctl.version row> (BH-7516).
# It bakes bin/, catalog/, fleet.conf, prompts/, rules/ and fly/ (BH-7516:
# POOL_HARNESS_SRC names that tree for a pool spawn); a machine then pulls main
# of the harness repo before its claims (bin/lib/lane-run-code.sh). HARNESS_COMMIT is
# the `harness.commit` label bin/lane-fleet.sh logs, and /opt/harness/
# HARNESS_COMMIT when it is 7-40 hex (else no file, so the first sync runs).
# No secret and no env file is in the image: the entrypoint writes them from
# Fly secrets at boot. procps gives `ps`, which bin/fly-idle-reaper.sh probes
# with before it stops a machine (BH-6877): an image without it is never stopped.
#
# BH-6260 (the operator, 2026-10-17: "definitely let the fly machines have
# credentials"): the image bakes node, the claude CLI and the codex CLI, so
# bin/agent-call.sh can run the agent rungs of a lane (blocked-resolver's
# test-tamper adjudication and inline fix agent) on this machine. The blocks
# between the `# >>> bake-node` and `# >>> cli-pin-verify` markers are
# byte-identical copies of the same blocks in fly/Dockerfile (the pool image);
# tests/lane-run-agent-clis.bh-6260-test.sh fails when they drift. Each version
# is a required build arg, never "latest":
#   --build-arg NODE_VERSION=<bake.node.version row>
#   --build-arg CLAUDE_CODE_VERSION=<cli.claude_code.version row>
#   --build-arg CODEX_VERSION=<cli.codex.version row>
#   --build-arg PLAYWRIGHT_VERSION=<bake.playwright.version row> (BH-7594; the
#     bin/lib/bake-deps.sh `playwright PLAYWRIGHT_VERSION` pin)
#   --build-arg GH_VERSION=<bake.gh.version row> (BH-12037; the Ubuntu gh
#     package is 2.45.0 and does not know --allow-escape-sequences)
# The credentials are Fly secrets (CLAUDE_CODE_OAUTH_TOKEN, CODEX_AUTH_JSON),
# written to files by fly/lane-run-entrypoint.sh at boot, never baked here.
# Base pinned by digest (BH-9209); refresh: docs/CI-IMAGES.md "Base image digests".
# aikido-root-required (BH-10625): flyctl lives in /root/.fly/bin (bin/fly-pool.sh FLY_BIN_DIR default) and the lanes it runs use /root/harness state.
FROM ubuntu:24.04@sha256:fe81560990fae86dc4743202b2cb4d3df98d0bcf949173cecef15ce1127ef852
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bash ca-certificates curl git jq python3 util-linux tini openssl xz-utils procps \
 && rm -rf /var/lib/apt/lists/*
# bake-pin.sh: bake_require / bake_sha256 / bake_verify, the pool image's checks.
COPY fly/bake-pin.sh /opt/fly-boot/bake-pin.sh
# >>> bake-gh
ARG GH_VERSION
RUN set -eux; . /opt/fly-boot/bake-pin.sh; bake_require GH_VERSION "${GH_VERSION:-}"; \
    curl -fsSL -o /tmp/gh.tar.gz \
      "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz"; \
    bake_sha256 /tmp/gh.tar.gz "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_checksums.txt" \
      "gh_${GH_VERSION}_linux_amd64.tar.gz"; \
    tar -xzf /tmp/gh.tar.gz -C /tmp; \
    install -m 755 "/tmp/gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh; \
    ln -sf /usr/local/bin/gh /usr/bin/gh; \
    rm -rf /tmp/gh.tar.gz "/tmp/gh_${GH_VERSION}_linux_amd64"; \
    bake_verify gh "$GH_VERSION" gh --version
# <<< bake-gh
# >>> bake-node
ARG NODE_VERSION
RUN set -eux; . /opt/fly-boot/bake-pin.sh; bake_require NODE_VERSION "${NODE_VERSION:-}"; \
    curl -fsSL -o /tmp/node.tar.xz \
      "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz"; \
    bake_sha256 /tmp/node.tar.xz "https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt" \
      "node-v${NODE_VERSION}-linux-x64.tar.xz"; \
    tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 \
      --exclude='*/CHANGELOG.md' --exclude='*/LICENSE' --exclude='*/README.md'; \
    rm -f /tmp/node.tar.xz; \
    corepack enable; \
    bake_verify node "$NODE_VERSION" node --version; \
    npm --version
# <<< bake-node
# >>> cli-pin-verify
ARG CLAUDE_CODE_VERSION
ARG CODEX_VERSION
RUN set -eux; \
    if [ -z "${CLAUDE_CODE_VERSION:-}" ] || [ -z "${CODEX_VERSION:-}" ]; then \
      echo "FATAL: CLAUDE_CODE_VERSION and CODEX_VERSION build args are required (pinned, never latest)" >&2; \
      exit 1; \
    fi; \
    npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" "@openai/codex@${CODEX_VERSION}"; \
    CV="$(claude --version | grep -oE '[0-9]+(\.[0-9]+)+' | head -1)"; \
    if [ "$CV" != "$CLAUDE_CODE_VERSION" ]; then \
      echo "FATAL: claude --version reports $CV, expected $CLAUDE_CODE_VERSION" >&2; exit 1; \
    fi; \
    XV="$(codex --version | grep -oE '[0-9]+(\.[0-9]+)+' | head -1)"; \
    if [ "$XV" != "$CODEX_VERSION" ]; then \
      echo "FATAL: codex --version reports $XV, expected $CODEX_VERSION" >&2; exit 1; \
    fi; \
    claude --version; \
    codex --version
# <<< cli-pin-verify
# BH-7594: the web-task lane drives chromium through playwright on this
# machine (bin/web-task-agent.mjs). The bake-playwright block below is a
# byte-identical copy of the pool image's, under the same drift test; its
# browsers land in PLAYWRIGHT_BROWSERS_PATH, an ENV of the pool image's base
# stage and so an ENV here too.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/pw-browsers
# >>> bake-playwright
ARG PLAYWRIGHT_VERSION
RUN set -eux; . /opt/fly-boot/bake-pin.sh; bake_require PLAYWRIGHT_VERSION "${PLAYWRIGHT_VERSION:-}"; \
    npx --yes "playwright@${PLAYWRIGHT_VERSION}" install --with-deps chromium; \
    bake_verify playwright "$PLAYWRIGHT_VERSION" npx --yes "playwright@${PLAYWRIGHT_VERSION}" --version; \
    ls -la "${PLAYWRIGHT_BROWSERS_PATH}"
# <<< bake-playwright
# >>> web-task-playwright-module
# The module itself, global and at the same pin: the npx cache the block above
# fills is not a stable root, and the agent resolves playwright with
# createRequire over `npm root -g` (ESM ignores the global root).
RUN set -eux; npm install -g "playwright@${PLAYWRIGHT_VERSION}"; \
    node -e "require(require('path').join(process.argv[1], 'playwright'))" "$(npm root -g)"; \
    test "$(node -p "require(require('path').join(process.argv[1], 'playwright', 'package.json')).version" "$(npm root -g)")" = "$PLAYWRIGHT_VERSION"
# <<< web-task-playwright-module
# >>> bake-flyctl
# BH-7516: flyctl for a pool tick on this machine (bin/fly-pool-project.sh,
# its fly-binary check). Pinned from the bake.flyctl.version row, no default;
# /root/.fly/bin is the FLY_BIN_DIR default bin/fly-pool.sh puts on PATH.
ARG FLYCTL_VERSION
RUN set -eux; . /opt/fly-boot/bake-pin.sh; bake_require FLYCTL_VERSION "${FLYCTL_VERSION:-}"; \
    A="flyctl_${FLYCTL_VERSION}_Linux_x86_64.tar.gz"; \
    U="https://github.com/superfly/flyctl/releases/download/v${FLYCTL_VERSION}"; \
    curl -fsSL -o "/tmp/$A" "$U/$A"; \
    bake_sha256 "/tmp/$A" "$U/flyctl_${FLYCTL_VERSION}_checksums.txt" "$A"; \
    mkdir -p /root/.fly/bin; tar -xzf "/tmp/$A" -C /root/.fly/bin flyctl; rm -f "/tmp/$A"; \
    ln -sf flyctl /root/.fly/bin/fly; \
    export FLY_NO_UPDATE_CHECK=1; bake_verify flyctl "$FLYCTL_VERSION" /root/.fly/bin/flyctl version
ENV PATH=/root/.fly/bin:$PATH FLY_NO_UPDATE_CHECK=1
# <<< bake-flyctl
# HARNESS_COMMIT is declared below the tool layers: an ARG busts the cache of
# every RUN after it, and it changes on every commit.
ARG HARNESS_COMMIT=unknown
LABEL harness.commit=$HARNESS_COMMIT
COPY bin /opt/harness/bin
COPY catalog /opt/harness/catalog
COPY fleet.conf /opt/harness/fleet.conf
# BH-7516: the rest of the tree a pool spawn tars (bin/lib/harness-tarball.sh).
COPY prompts /opt/harness/prompts
COPY rules /opt/harness/rules
COPY fly /opt/harness/fly
COPY fly/lane-run-entrypoint.sh /opt/lane-run/entrypoint.sh
RUN if printf '%s' "$HARNESS_COMMIT" | grep -qE '^[0-9a-f]{7,40}$'; then \
      printf '%s\n' "$HARNESS_COMMIT" > /opt/harness/HARNESS_COMMIT; fi
ENV HARNESS=/opt/harness
ENV POOL_HARNESS_SRC=/opt/harness
ENTRYPOINT ["/usr/bin/tini", "--", "/opt/lane-run/entrypoint.sh"]
