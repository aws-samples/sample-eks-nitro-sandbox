# The developer's pod: the Rex server, sshd, and every language, build tool and coding CLI that
# image/mise.toml names. Built by scripts/build-image.sh, which tags the image by the hash of this file
# and mise.toml.
#
# Every download is pinned and checked before it is used: mise and Rex against their published
# SHA-256, the Ubuntu and Docker packages through apt's signature check, and the tools in mise.toml
# by mise's own backends.
# Ubuntu 24.04 LTS (24.04.5 when pinned) from the ECR Public mirror, pinned by the digest of its multi-architecture index.
FROM public.ecr.aws/ubuntu/ubuntu:24.04@sha256:b95915f6d5c4980d07be5ed2f7daf886a6b4888096d408e5bd50b098f4038e60

ARG TARGETARCH=amd64

# Each ARG is declared right above the step that reads it, and the steps run from the ones that change least
# to the ones that change most: apt, Docker, the user, mise and terminal-browser first, then mise.toml and the mise tools
# (which a version bump reruns), then pipx and the browser tools, and last Kiro CLI and Rex (bumped most often, and cheap
# to repeat). Docker reruns a changed step and every step below it, so a Rex bump does not rerun `mise install` and a
# mise.toml edit does not download terminal-browser again. (A changed ARG default reruns every step below its
# declaration, used or not, so only TARGETARCH sits at the top.)

# pipefail is on, so a version check never pipes into grep -q: grep exits at the first match, the command can still be
# writing, dies of SIGPIPE and the step fails with exit 141 on a busy builder. Capture the output, then test it.
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8

# System packages: sshd and the ssh client, git, a C toolchain for native modules and Rust crates,
# tini as PID 1, sudo for the developer (the sudoers file is below), dig and nslookup (bind9-dnsutils), and what the tools below need to unpack.
# No locales package: the image runs on LANG=C.UTF-8, which glibc has built in, and nothing here calls locale-gen.
# The host keys the openssh-server package makes at install are removed, so one private key is not shared by every pod made
# from this image. The entrypoint makes the pod's own key under the state directory and points sshd at that one only.
RUN apt-get update; \
    apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg git openssh-server openssh-client tini procps less vim-tiny \
      build-essential pkg-config libssl-dev unzip xz-utils zstd jq tmux sudo bind9-dnsutils; \
    rm -f /etc/ssh/ssh_host_*; \
    rm -rf /var/lib/apt/lists/*

# Docker CLI and Buildx from Docker's own packages. No daemon here: it runs in the dind sidecar and is
# reached through the Unix socket in DOCKER_HOST.
ARG DOCKER_VERSION=29.9.2
ARG BUILDX_VERSION=0.39.1
# Docker's release key (https://docs.docker.com/engine/install/ubuntu/)
ARG DOCKER_KEY_FINGERPRINT=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
RUN install -d -m 0755 /etc/apt/keyrings; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 https://download.docker.com/linux/ubuntu/gpg -o /tmp/docker.asc; \
    k="$(gpg --show-keys --with-colons /tmp/docker.asc)"; \
    test "$(awk -F: '/^fpr/{print $10; exit}' <<<"$k")" = "$DOCKER_KEY_FINGERPRINT"; \
    gpg --dearmor -o /etc/apt/keyrings/docker.gpg /tmp/docker.asc; rm /tmp/docker.asc; \
    echo "deb [arch=$TARGETARCH signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu noble stable" \
      > /etc/apt/sources.list.d/docker.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      "docker-ce-cli=5:${DOCKER_VERSION}-1~ubuntu.24.04~noble" \
      "docker-buildx-plugin=${BUILDX_VERSION}-1~ubuntu.24.04~noble"; \
    rm -rf /var/lib/apt/lists/*; \
    docker --version; docker buildx version

# The developer: uid and gid 1000, the same identity as the S3 Files access point. Rex turns off
# program resume when its server runs as root, so everything in the pod runs as this user. Group 2375
# owns the Docker socket the sidecar creates.
# Ubuntu 24.04 ships a user and a group named ubuntu at 1000: whatever holds uid and gid 1000 goes first
# (and nothing fails when nothing does), so rex owns that uid and gid.
# sudo: rex may run any command as root without a password; what root can do in the pod is set by the
# pod's securityContext (README, "Installing software"). `visudo -c` stops the build on a syntax error.
RUN { getent passwd 1000 || true; } | cut -d: -f1 | xargs -r -n1 userdel -r; { getent group 1000 || true; } | cut -d: -f1 | xargs -r -n1 groupdel; \
    groupadd -g 1000 rex; useradd -m -u 1000 -g 1000 -s /bin/bash rex; \
    groupadd -g 2375 docker; usermod -aG docker rex; \
    install -d -o 1000 -g 1000 /workspace /data /cache; \
    echo 'rex ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/rex; chmod 0440 /etc/sudoers.d/rex; visudo -c

# mise, checked against its release's SHA-256.
ARG MISE_VERSION=2026.12.6
ARG MISE_SHA256_AMD64=78c52668fc94bc7e4b82a902f9a192f80296edd7a04990c4ff4da47d174ccdef
ARG MISE_SHA256_ARM64=1ce80ad2b79f13e322c33ae25ecb221b1951fc25c85d5c52a19d05d5d6772395
RUN case "$TARGETARCH" in amd64) a=x64 s=$MISE_SHA256_AMD64 ;; arm64) a=arm64 s=$MISE_SHA256_ARM64 ;; esac; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o /usr/local/bin/mise "https://github.com/jdx/mise/releases/download/v${MISE_VERSION}/mise-v${MISE_VERSION}-linux-$a"; \
    echo "$s  /usr/local/bin/mise" | sha256sum -c -; chmod 0755 /usr/local/bin/mise; mise --version

# terminal-browser: a browser that opens in a Rex pane. It is an Electron app that carries its own
# Chromium, and Playwright drives Chromium builds, not an Electron app, so the image keeps the headless
# shell for Playwright and this for the pane. The release tarball is checked against its SHA-256 and
# unpacked under /opt; the installer script is not used. libgtk-3-0t64, libnss3, libgbm1 and libasound2t64 are
# the system libraries its Electron binary needs that the image lacks (the last three used to arrive with Playwright's
# `--with-deps`, which now runs after this step; the ldd check stops the build if another is missing).
# Telemetry is off. Crash-report upload was not tested.
# The SHA-256 of terminal-browser-linux-x64 and -linux-arm64 for v0.19.0
# (the values its own installer checks, https://terminal-browser.sh/install).
ARG TB_VERSION=0.19.0
ARG TB_SHA256_AMD64=9244661b7905c52df1d54a7b1e8647b316ac81e3173c8b2971b6579772d1da7b
ARG TB_SHA256_ARM64=3788d15c0c80c9db25e0acc4532a7f250b0c692079a8c9aaa517c4bf2d2d644f
RUN case "$TARGETARCH" in amd64) a=x64 s=$TB_SHA256_AMD64 ;; arm64) a=arm64 s=$TB_SHA256_ARM64 ;; esac; \
    apt-get update; apt-get install -y --no-install-recommends libgtk-3-0t64 libnss3 libgbm1 libasound2t64; rm -rf /var/lib/apt/lists/*; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o /tmp/tb.tgz "https://terminal-browser.sh/install/dl/stable/v${TB_VERSION}/terminal-browser-linux-$a.tar.gz"; \
    echo "$s  /tmp/tb.tgz" | sha256sum -c -; \
    mkdir -p /opt/terminal-browser; tar -xzf /tmp/tb.tgz -C /opt/terminal-browser --strip-components 1; rm /tmp/tb.tgz; \
    ln -s /opt/terminal-browser/bin/terminal-browser /usr/local/bin/terminal-browser; \
    chmod -R a+rX /opt/terminal-browser; \
    if ldd /opt/terminal-browser/electron/pixel | grep 'not found'; then exit 1; fi; \
    test "$(terminal-browser --version)" = "terminal-browser v${TB_VERSION}"
# Chromium's own sandbox needs unprivileged user namespaces or a root-owned setuid helper. The pod has
# neither: the sandbox's guest kernel allows no user namespaces, and the image has no setuid sandbox
# helper (sudo does not add one), so Electron aborts at start. ELECTRON_DISABLE_SANDBOX
# starts it without that inner sandbox, as Playwright starts its Chromium by default; the boundary is
# the pod's Nitro sandbox. It is in the image, not set per command, because terminal-browser starts the
# browser in a new Rex pane, which gets the server's environment, not the caller's.
ENV TERMINAL_BROWSER_NO_TELEMETRY=1 ELECTRON_DISABLE_SANDBOX=1

# Where mise keeps the tools (read-only at run time), and the variables every tool reads at run time.
# HOME is local to the pod and empty on each start; nothing below points at /workspace (S3 Files).
ENV MISE_DATA_DIR=/opt/mise \
    MISE_CACHE_DIR=/cache/mise \
    MISE_STATE_DIR=/cache/mise-state \
    MISE_YES=1 \
    RUSTUP_HOME=/opt/rustup \
    CARGO_HOME=/cache/cargo \
    CARGO_TARGET_DIR=/cache/cargo-target \
    TMPDIR=/tmp \
    XDG_CACHE_HOME=/cache/xdg \
    GOPATH=/cache/go \
    GOMODCACHE=/cache/go/pkg/mod \
    GOCACHE=/cache/go-build \
    UV_CACHE_DIR=/cache/uv \
    PIP_CACHE_DIR=/cache/pip \
    PYTHONPYCACHEPREFIX=/cache/pycache \
    MAVEN_ARGS=-Dmaven.repo.local=/cache/m2 \
    GRADLE_USER_HOME=/cache/gradle \
    npm_config_cache=/cache/npm \
    pnpm_config_store_dir=/cache/pnpm-store \
    BUN_INSTALL_CACHE_DIR=/cache/bun \
    UV_LINK_MODE=copy \
    YARN_CACHE_FOLDER=/cache/yarn \
    PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright \
    PATH=/opt/mise/shims:/opt/rustup-cargo/bin:/cache/go/bin:/cache/cargo/bin:/usr/local/bin:/usr/bin:/bin

# Every tool in mise.toml, in the image, installed in three steps from one mise.toml: a failed download repeats one
# step, not all of them, and each step's files are the only new layer while it runs. A change to mise.toml reruns all
# three (the file is copied once). Each step clears the download cache in its own RUN, or the cache would stay in the layer.
COPY mise.toml /etc/mise/config.toml
# 1. Languages and package managers. The Java jmods folder (only for jlink) and src.zip (only for an IDE's source lookup) are
# left out, about 140 MB.
RUN mkdir -p /cache; \
    mise install go python uv java maven gradle rust node bun pnpm "npm:yarn" "npm:playwright"; \
    j="$(mise where java)"; rm -rf "$j/jmods" "$j/lib/src.zip"; \
    rm -rf /cache/* /root/.cache
# 2. The coding CLIs.
RUN mise install claude codex opencode pi "github:can1357/oh-my-pi"; \
    rm -rf /cache/* /root/.cache
# 3. Everything else in mise.toml (the GitHub CLI, search tools and the AWS and EKS IaC tools), then the checks: the build
# stops if a tool is missing or a binary does not match its SHA-256.
# Oh My Pi's binary, which mise installs from its GitHub release (the version is in mise.toml): the
# SHA-256 of the release assets omp-linux-x64 and omp-linux-arm64 of v19.7.0, checked after mise install.
ARG OMP_SHA256_AMD64=105989583211dddb13a9c56c0e671f380e33f15ab7f7e4a04250e7eaa441a216
ARG OMP_SHA256_ARM64=00f305e4c1f233ff96893ed0c2483a00caa2b73277da087e3d6284c4c9372435
# bun's binary, which mise installs from the GitHub release (the version is in mise.toml): the SHA-256 of
# the bun file inside bun-linux-x64.zip and bun-linux-aarch64.zip of v1.4.5 (the zips are listed in the
# release's SHASUMS256.txt), checked after mise install.
ARG BUN_SHA256_AMD64=f05d28a3862f4b84395c7fa32480b835dd47482e80b7e7a49a115227f0c06083
ARG BUN_SHA256_ARM64=04778f1f42399a69d086853e9c7af4acf574b2f21a43d0dc673853d8b84a2923
RUN mise install; \
    test -z "$(mise ls --missing)" || { mise ls --missing; exit 1; }; \
    mise reshim; mise ls; \
    case "$TARGETARCH" in amd64) s=$OMP_SHA256_AMD64 ;; arm64) s=$OMP_SHA256_ARM64 ;; esac; \
    echo "$s  $(mise which omp)" | sha256sum -c -; omp --version; \
    case "$TARGETARCH" in amd64) s=$BUN_SHA256_AMD64 ;; arm64) s=$BUN_SHA256_ARM64 ;; esac; \
    echo "$s  $(mise which bun)" | sha256sum -c -; bun --version; pnpm --version; yarn --version; gh --version; \
    kubectl version --client; helm version --short; terraform version; v="$(aws --version)"; grep -q '^aws-cli/2' <<<"$v"; \
    # omp reports its resume command with the path it finds itself at on PATH. /opt/rex/shims comes
    # first on PATH, so the path is this link, whatever the version: init.lua's rule names it.
    mkdir -p /opt/rex/shims; ln -s "$(mise which omp)" /opt/rex/shims/omp; \
    rm -rf /cache/* /root/.cache

# pipx, as the release's single-file application pipx.pyz (the same file for amd64 and arm64), run by the
# image's Python through its `#!/usr/bin/env python3` line, checked against its release's SHA-256. It runs on the Python
# from mise.toml, which is first on PATH.
ARG PIPX_VERSION=1.21.5
ARG PIPX_SHA256=e9e7b6e179824caac1cc97210d357f1d65a4bb697d0c1d934bda3d0a418a1655
RUN curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o /usr/local/bin/pipx "https://github.com/pypa/pipx/releases/download/${PIPX_VERSION}/pipx.pyz"; \
    echo "$PIPX_SHA256  /usr/local/bin/pipx" | sha256sum -c -; chmod 0755 /usr/local/bin/pipx; \
    v="$(pipx --version)"; grep -qx "$PIPX_VERSION" <<<"$v"

# Headless Chromium for Playwright, with the system libraries it needs.
RUN apt-get update; \
    playwright install --with-deps --only-shell chromium; \
    rm -rf /var/lib/apt/lists/* /cache/* /root/.cache; \
    chmod -R a+rX /opt/ms-playwright

# The playwright package, for a script in any project with no install of its own. Node.js looks for a
# package in node_modules of the script's folder and of each folder above it, up to /node_modules, for
# require() and import alike (NODE_PATH serves require() only). A project's own node_modules still
# comes first. The link follows the version in mise.toml.
RUN ln -s "$(mise where npm:playwright)/node_modules" /node_modules; \
    cd /tmp; node -e "require('playwright')"; node --input-type=module -e "import 'playwright'"

# The Playwright CLI (@playwright/cli) the playwright-cli skill drives. The integrity is the registry's
# dist.integrity for this version, checked after install against the one npm recorded.
ARG PLAYWRIGHT_CLI_VERSION=0.1.26
# The playwright-core the CLI brings (its own dependency, not the version in mise.toml); the build stops when it moves.
ARG PLAYWRIGHT_CLI_CORE=1.66.0-alpha-2026-12-10
ARG PLAYWRIGHT_CLI_INTEGRITY=sha512-8MtcuWmPapsavTuDiT1Es1f4IQmxKPUoUIhyutUjVNfz2hSoB6xti9PV8TLqV8qw2QH0STv+4MbS75AF4shBCA==
# The Playwright CLI and the two skills the coding CLIs get at start (rex-browser.sh): playwright-cli, the
# skill for this CLI, and playwright-trace, which reads the trace files it records. Both are taken from the
# packages, so they match the pinned versions. The CLI brings its own playwright-core (checked below),
# and runs the image's headless shell. The component-testing skill is left out: it scaffolds React and Vue story
# galleries and needs a project the pod does not have.
RUN npm install --prefix /opt/playwright-cli --no-audit --no-fund "@playwright/cli@${PLAYWRIGHT_CLI_VERSION}"; \
    rm -rf /cache/* /root/.cache /root/.npm; \
    test "$(node -p "require('/opt/playwright-cli/node_modules/@playwright/cli/package.json').version")" = "$PLAYWRIGHT_CLI_VERSION"; \
    test "$(jq -r '.packages["node_modules/@playwright/cli"].integrity' /opt/playwright-cli/node_modules/.package-lock.json)" = "$PLAYWRIGHT_CLI_INTEGRITY"; \
    test "$(node -p "require('/opt/playwright-cli/node_modules/playwright-core/package.json').version")" = "$PLAYWRIGHT_CLI_CORE"; \
    mkdir -p /opt/rex/skills; \
    cp -r /opt/playwright-cli/node_modules/@playwright/cli/skills/playwright-cli /opt/rex/skills/; \
    cp -r /opt/playwright-cli/node_modules/playwright-core/lib/tools/skills/playwright-trace /opt/rex/skills/; \
    echo "${PLAYWRIGHT_CLI_VERSION}" >/opt/rex/skills/VERSION; \
    chmod -R a+rX /opt/playwright-cli /opt/rex/skills; \
    test -f /opt/rex/skills/playwright-cli/SKILL.md; test -f /opt/rex/skills/playwright-trace/SKILL.md

# agent-browser (github.com/vercel-labs/agent-browser): the npm package (skill and skill guides) and the
# platform package that holds its native binary. The integrities are the registry's dist.integrity for these
# versions, checked after install against the ones npm recorded.
ARG AGENT_BROWSER_VERSION=0.45.1
ARG AGENT_BROWSER_INTEGRITY=sha512-Uqhols+f/lDzeUCIfbqlAFuDg2i0BoPRLruFN+hoXJVsGENUVfB77Cgs0MI5WgtqIw3Jp+dWFqsgsI+MyaM/6Q==
ARG AGENT_BROWSER_INTEGRITY_AMD64=sha512-Qx8QtvN/t893L5IlOCPhM5N36k0687ER++Ha+z/80i7k9WiFbEwYM/uPbBuJIRntuoc6mHI5TSxeBNFm4RaQvA==
ARG AGENT_BROWSER_INTEGRITY_ARM64=sha512-9vX0bkQ/HbkJ5fkt/i2Yie2wM8uKZLE2jMn8PhhQwh/J8hTdSJu6yCmmmha2KJFHbefGtAfTu/AYk+8eN4T56A==
# agent-browser, a native CLI that drives Chromium over the DevTools protocol, and its skill. npm runs no install
# script (--ignore-scripts): the package's postinstall can download the binary from the GitHub release, and here
# the binary comes from the platform package, whose integrity is checked like the main package's. The launcher
# /usr/local/bin/agent-browser gives it the headless shell above, so `agent-browser install` (Chrome for Testing)
# is never needed. The skill is the package's discovery stub, which sends the agent to `agent-browser skills get
# core`, served from the package's skill-data at this version; rex-browser.sh installs it at start.
RUN case "$TARGETARCH" in amd64) a=x64 s=$AGENT_BROWSER_INTEGRITY_AMD64 ;; arm64) a=arm64 s=$AGENT_BROWSER_INTEGRITY_ARM64 ;; esac; \
    npm install --prefix /opt/agent-browser --ignore-scripts --no-audit --no-fund "agent-browser@${AGENT_BROWSER_VERSION}"; \
    rm -rf /cache/* /root/.cache /root/.npm; \
    l=/opt/agent-browser/node_modules/.package-lock.json; \
    test "$(jq -r '.packages["node_modules/agent-browser"].integrity' "$l")" = "$AGENT_BROWSER_INTEGRITY"; \
    test "$(jq -r --arg p "node_modules/@agent-browser/cli-linux-$a-gnu" '.packages[$p].integrity' "$l")" = "$s"; \
    mkdir -p /opt/agent-browser/bin /opt/rex/agent-browser-skills; \
    ln -s "../node_modules/@agent-browser/cli-linux-$a-gnu/bin/agent-browser" /opt/agent-browser/bin/agent-browser; \
    chmod 0755 "/opt/agent-browser/node_modules/@agent-browser/cli-linux-$a-gnu/bin/agent-browser"; \
    cp -r /opt/agent-browser/node_modules/agent-browser/skills/agent-browser /opt/rex/agent-browser-skills/; \
    echo "${AGENT_BROWSER_VERSION}" >/opt/rex/agent-browser-skills/VERSION; \
    chmod -R a+rX /opt/agent-browser /opt/rex/agent-browser-skills; \
    test "$(/opt/agent-browser/bin/agent-browser --version)" = "agent-browser ${AGENT_BROWSER_VERSION}"; \
    test -f /opt/rex/agent-browser-skills/agent-browser/SKILL.md

# Kiro CLI, pinned, checked against the SHA-256 in its release manifest. It signs in with the
# developer's own Kiro account, not through Amazon Bedrock.
ARG KIRO_CLI_VERSION=3.10.2
ARG KIRO_CLI_SHA256_AMD64=af99870412f40defdf81024a55464e7a6844d22840cc206fa87edb552d5e22d0
ARG KIRO_CLI_SHA256_ARM64=c4fbbb7e18632c3fa054afcf00da84b0be42ef1fd82fc17dc37204d36e91424e
RUN case "$TARGETARCH" in amd64) a=x86_64 s=$KIRO_CLI_SHA256_AMD64 ;; arm64) a=aarch64 s=$KIRO_CLI_SHA256_ARM64 ;; esac; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o /tmp/kiro.tgz "https://prod.download.cli.kiro.dev/stable/${KIRO_CLI_VERSION}/kirocli-$a-linux.tar.gz"; \
    echo "$s  /tmp/kiro.tgz" | sha256sum -c -; \
    mkdir /tmp/kiro; tar -xzf /tmp/kiro.tgz -C /tmp/kiro; \
    find /tmp/kiro -type f -name 'kiro-cli*' -perm -u+x -exec install -m 0755 {} /usr/local/bin/ \; ; \
    rm -rf /tmp/kiro /tmp/kiro.tgz; kiro-cli --version

# Rex, checked against the SHA-256 in its release list
# (https://blob.superlogical.com/api/releases/rex/stable).
ARG REX_VERSION=1.0.1
ARG REX_COMMIT=fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0
ARG REX_SHA256_AMD64=5edbd023e837b88cc376b547ac0c8408091930ba61cb941e5b429da1e22a19ac
ARG REX_SHA256_ARM64=8668f9a895c444e18c6df83094e290cdb920c5ae7cbc92eb4d3e12fc10d05cea
RUN case "$TARGETARCH" in amd64) s=$REX_SHA256_AMD64 ;; arm64) s=$REX_SHA256_ARM64 ;; esac; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o /tmp/rex.tgz "https://blob.superlogical.com/download/rex/stable/${REX_COMMIT}/rex-linux-${TARGETARCH}.tar.gz"; \
    echo "$s  /tmp/rex.tgz" | sha256sum -c -; \
    tar -xzf /tmp/rex.tgz -C /usr/local/bin rex; rm /tmp/rex.tgz; \
    v="$(rex version)"; grep -qx "rex ${REX_VERSION}" <<<"$v"

# The Rex configuration, checked here: a rule with a mistake is left out with a warning, so any
# warning stops the build.
COPY init.lua /opt/rex/init.lua
RUN out="$(HOME=/tmp REX_CONFIG=/opt/rex/init.lua rex --autostart=false config check 2>&1)"; echo "$out"; \
    ! grep -qi warning <<<"$out"

# /etc/machine-id lives in the Rex state, so it moves with the developer's sessions and nothing writes
# to /etc at start (the root file system is the pod's own writable layer, but nothing at start needs it).
RUN rm -f /etc/machine-id; ln -s /data/machine-id /etc/machine-id

# Each login shell (each Rex pane, an SSH login) reads this: the tools' PATH.
COPY --chmod=0644 profile.sh /etc/profile.d/rex-pod.sh

# The apt packages the image has (the ones chosen, not their dependencies): rex-pkgs lists what a developer's
# `sudo apt install` adds to them. Written last among the apt steps.
RUN apt-mark showmanual | sort >/opt/rex/apt-manual-baseline.txt
COPY --chmod=0755 rex-pkgs.sh /usr/local/bin/rex-pkgs
COPY --chmod=0755 entrypoint.sh ready.sh rex-trust.sh rex-browser.sh /opt/rex/
COPY --chmod=0755 rex-websearch.sh /opt/rex/
COPY --chmod=0755 playwright-cli.sh /usr/local/bin/playwright-cli
COPY --chmod=0755 rex-kiro-engine.sh /opt/rex/
COPY --chmod=0755 opencode-resume.sh /opt/rex/opencode-resume
COPY --chmod=0755 agent-browser.sh /usr/local/bin/agent-browser
# Web search (rex-websearch.sh at start): the helper for a CLI with no MCP client, and the skill that names it.
COPY --chmod=0755 web-search.sh /usr/local/bin/web-search
COPY websearch-skills/ /opt/rex/websearch-skills/
# The skill's text is skill-body.md in the repository, because check-agent-files.sh keeps every SKILL.md in .agents/skills.
RUN mv /opt/rex/websearch-skills/web-search/skill-body.md /opt/rex/websearch-skills/web-search/SKILL.md; \
    chmod -R a+rX /opt/rex/websearch-skills; test -f /opt/rex/websearch-skills/web-search/SKILL.md
COPY --chmod=0755 claude-shim.sh /opt/rex/shims/claude
RUN ln -s claude /opt/rex/shims/kiro-cli
COPY --chmod=0644 gradle/ /opt/rex/gradle/

# The run-time environment. A program Rex resumes gets the environment of a new terminal, so every
# setting a CLI needs is here, not exported by hand. The Sandbox sets the gateway's address and the
# starting models from .env (DEFAULT_MODEL, CODEX_MODEL). The coding CLIs ask the gateway for a model
# by name. Claude Code sends its own ID for an alias (`opus` goes out as claude-opus-5-5), which the
# gateway serves as a long name. ANTHROPIC_AUTH_TOKEN is not a credential: Claude Code needs a value to
# send, and the gateway does not pass it on. Oh My Pi keeps its settings and sessions in
# /workspace/.home/omp, a path with no symbolic link in it, so the session file it reports to Rex is
# the file Rex finds there (PI_CONFIG_DIR is a folder name under HOME; Pi does not read it). Its
# runtime state (the daemon's socket and token, logs, terminal breadcrumbs) goes to XDG_STATE_HOME on
# local disk, because omp makes a hard link there and S3 Files does not support hard links.
ENV HOME=/home/rex
# What a developer installs with mise (`mise install`, `mise use -g`). The image's tools stay in /opt/mise,
# read-only, and mise finds them through MISE_SHARED_INSTALL_DIRS. The developer's installs and shims go to
# /cache/mise-data, local disk: on S3 Files a Go install took 420 s and a Node.js install 281 s (many small
# files), against 1 s on local disk. The global config, the list of what they chose, is on S3 Files and
# stays after a suspend and resume; `mise install` then fetches the tools again (9 s for three).
# shortcut: installs are local and temporary, like apt packages; point MISE_DATA_DIR at /workspace/.home/mise
# to keep the files too, and wait for the first install of a large runtime.
# The developer's shims come after the image's, so a tool the image has is not replaced by one of the same
# name (a version is chosen in the config, which the image's shims read). Set after the last `mise` step of
# the build, which installs into /opt/mise. MISE_CARGO_HOME moves the Rust CARGO_HOME that mise exports from the
# image's read-only /opt/rustup-cargo (mise.toml, used by the build) to the writable cache, so cargo add, build
# and install work through the shims; the entrypoint links the rustup proxies into it.
ENV MISE_DATA_DIR=/cache/mise-data \
    MISE_CARGO_HOME=/cache/cargo \
    MISE_SHARED_INSTALL_DIRS=/opt/mise/installs \
    MISE_GLOBAL_CONFIG_FILE=/workspace/.home/config/mise/config.toml \
    PATH=/opt/mise/shims:/cache/mise-data/shims:/opt/rustup-cargo/bin:/cache/go/bin:/cache/cargo/bin:/usr/local/bin:/usr/bin:/bin
# A second ENV, because one ENV instruction cannot read a value it sets. The chart's home constant
# (charts/rex-developer/templates/_helpers.tpl, "rex.home") must equal HOME above.
ENV REX_CONFIG=/opt/rex/init.lua \
    REX_RUNTIME_DIR=$HOME/.rex-run \
    REX_AUTOSTART=0 \
    DOCKER_HOST=unix:///var/run/docker/docker.sock \
    CLAUDE_CONFIG_DIR=/workspace/.home/claude \
    ANTHROPIC_AUTH_TOKEN=not-a-key \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    DISABLE_AUTOUPDATER=1 \
    PI_SKIP_VERSION_CHECK=1 \
    PI_CONFIG_FILES=$HOME/.config/omp/gateway.yml \
    PI_CONFIG_DIR=../../workspace/.home/omp \
    XDG_STATE_HOME=$HOME/.local/state \
    GIT_CONFIG_GLOBAL=/workspace/.home/gitconfig \
    GH_CONFIG_DIR=/workspace/.home/config/gh \
    PIPX_HOME=/workspace/.home/pipx \
    PIPX_BIN_DIR=$HOME/.local/bin \
    npm_config_prefix=$HOME/.local \
    GOBIN=$HOME/.local/bin \
    CARGO_INSTALL_ROOT=$HOME/.local \
    BUN_INSTALL_BIN=$HOME/.local/bin \
    BUN_INSTALL_GLOBAL_DIR=$HOME/.local/lib/bun-global \
    YARN_GLOBAL_FOLDER=$HOME/.local/lib/yarn-global

USER 1000:1000
WORKDIR /workspace
EXPOSE 2222
ENTRYPOINT ["/usr/bin/tini", "--", "/opt/rex/entrypoint.sh"]
