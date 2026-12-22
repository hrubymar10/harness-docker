FROM alpine:3.24 AS base

# ── System packages ──────────────────────────────────────────────
RUN apk add --no-cache \
    git \
    make \
    bash \
    shellcheck \
    ca-certificates \
    curl \
    jq \
    kcat \
    mise \
    protobuf-dev \
    ripgrep \
    rsync \
    fd \
    gnupg \
    openssh-client \
    poppler-utils \
    procps \
    protoc \
    sudo \
    g++ \
    build-base \
    file \
    dash \
    elvish \
    fish \
    loksh \
    mksh \
    nushell \
    oksh \
    tcsh \
    yash \
    zsh \
    unzip \
    tzdata \
    util-linux-misc \
    github-cli \
    glab \
    shadow \
    nodejs \
    npm \
    docker-cli \
    docker-cli-compose \
    gosu \
    python3 \
    python3-dev \
    py3-pip \
    socat \
    aws-cli \
    docker-cli-buildx

# ── Extra user-specified packages (no Dockerfile edit needed) ────────
ARG EXTRA_PACKAGES=""
RUN if [ -n "$EXTRA_PACKAGES" ]; then apk add --no-cache $EXTRA_PACKAGES; fi

# ── uv / uvx (Python package runner) ────────────────────────────────
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh

# Toolchain locations; the host-mirrored bin directories below stay ahead of them.
ENV PATH="/usr/local/go/bin:/usr/local/cargo/bin:${PATH}"

# ── Terraform + Terragrunt ────────────────────────────────────────
RUN ARCH=$(uname -m) \
    && case "$ARCH" in x86_64) ARCH=amd64 ;; aarch64) ARCH=arm64 ;; esac \
    && curl -fsSL "https://releases.hashicorp.com/terraform/1.11.2/terraform_1.11.2_linux_${ARCH}.zip" -o /tmp/terraform.zip \
    && unzip -o /tmp/terraform.zip -d /usr/local/bin/ \
    && rm /tmp/terraform.zip \
    && curl -fsSL "https://github.com/gruntwork-io/terragrunt/releases/download/v0.77.10/terragrunt_linux_${ARCH}" -o /usr/local/bin/terragrunt \
    && chmod +x /usr/local/bin/terragrunt

# ── Host-mirrored user ──────────────────────────────────────────
ARG HOST_UID=1000
ARG HOST_USER=user
ARG HOST_HOME=/home/${HOST_USER}
ARG CONTAINER_SHELL=/bin/bash
RUN mkdir -p "$(dirname ${HOST_HOME})" \
    && adduser -D -u ${HOST_UID} \
    -h ${HOST_HOME} \
    -s ${CONTAINER_SHELL} \
    ${HOST_USER} \
    && echo "${HOST_USER} ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers
ENV HOST_UID="${HOST_UID}" HOST_USER="${HOST_USER}" HOST_HOME="${HOST_HOME}"

# ── Useful language tooling (LSP servers) ──────────────────────────
# Every npm install removes /root/.npm in its own RUN. In this stage a download
# cache left in a layer ships in the image even when a later layer deletes it;
# in the harness stages below it would only bloat the build cache.
RUN npm install -g typescript typescript-language-server pyright \
    && rm -rf /root/.npm

# ── Extra user-specified npm packages (no Dockerfile edit needed) ──
ARG EXTRA_NPM_PACKAGES=""
RUN if [ -n "$EXTRA_NPM_PACKAGES" ]; then \
      npm install -g $EXTRA_NPM_PACKAGES && rm -rf /root/.npm; \
    fi

ENV NODE_PATH=/usr/local/lib/node_modules
# mise installs the tool versions a project pins into the container's writable
# layer, so a rebuild drops them and the next `mise install` fetches them again.
# The fixed data directory keeps the shims at the path PATH names even when a
# customized XDG_DATA_HOME is forwarded. Outside a project that pins a tool, a
# shim runs the next one on PATH, so the image's own terraform and terragrunt
# stay the default.
ENV MISE_DATA_DIR="${HOST_HOME}/.local/share/mise"
ENV PATH="${HOST_HOME}/.local/bin:/usr/local/custom-bin:${MISE_DATA_DIR}/shims:${PATH}"
ENV NPM_CONFIG_UPDATE_NOTIFIER=false

# ── Language toolchains ──────────────────────────────────────────
# Each toolchain builds in its own stage under /out, keyed by its version build
# arg, so turning one on or off or changing its version rebuilds only that stage
# and the final copy. An empty version means the toolchain is off, and the stage
# produces stub commands that explain how to enable it (skipping any command
# that EXTRA_PACKAGES already provides). The stages are separate
# from `base` so that they do not invalidate the harness installs below.

FROM base AS install-go
ARG GO_VERSION=""
ARG EXTRA_GO_PACKAGES=""
COPY scripts/go-install.sh scripts/toolchain-stub.sh scripts/install-toolchain-stubs.sh /tmp/
RUN set -e; \
    mkdir -p /out/usr/local/bin /out/usr/local/lib/harness-docker; \
    if [ -n "$GO_VERSION" ]; then \
      chmod +x /tmp/go-install.sh && /tmp/go-install.sh "${GO_VERSION}"; \
      export PATH="/usr/local/go/bin:${PATH}"; \
      env GOBIN=/out/usr/local/bin go install golang.org/x/tools/gopls@latest; \
      for pkg in $EXTRA_GO_PACKAGES; do \
        env GOBIN=/out/usr/local/bin go install "$pkg"; \
      done; \
      mkdir -p /out/usr/local /out/opt; \
      mv /usr/local/go /out/usr/local/go; \
      mv /opt/go /out/opt/go; \
      rm -rf /root/go /root/.cache/go-build; \
    else \
      /tmp/install-toolchain-stubs.sh /out go gofmt gopls; \
    fi

FROM base AS install-rust
ARG RUST_VERSION=""
ARG EXTRA_CARGO_PACKAGES=""
COPY scripts/rust-install.sh scripts/toolchain-stub.sh scripts/install-toolchain-stubs.sh /tmp/
RUN set -e; \
    mkdir -p /out/usr/local/bin /out/usr/local/lib/harness-docker; \
    if [ -n "$RUST_VERSION" ]; then \
      chmod +x /tmp/rust-install.sh && /tmp/rust-install.sh "${RUST_VERSION}"; \
      for pkg in $EXTRA_CARGO_PACKAGES; do \
        env RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo \
          /usr/local/cargo/bin/cargo install --locked "$pkg"; \
      done; \
      rm -rf /usr/local/cargo/registry /usr/local/cargo/git; \
      chmod -R a+rX /usr/local/rustup /usr/local/cargo; \
      mv /usr/local/rustup /out/usr/local/rustup; \
      mv /usr/local/cargo /out/usr/local/cargo; \
    else \
      /tmp/install-toolchain-stubs.sh /out cargo rustc rustup rustfmt cargo-clippy clippy-driver rust-analyzer; \
    fi

# The browser/E2E toolchain stage. The Alpine packages are installed in the
# final stage, where a package set cannot be moved into /out; the stubs for the
# off state are built here. Like the stubs above, an EXTRA_PACKAGES Chromium is
# left alone, and switching the toolchain or its packages does not invalidate
# the harness installs.
FROM base AS install-browser
ARG E2E_BROWSER_TOOLCHAIN=""
# A global puppeteer-core so a script can require it without a package.json.
# The *-core variant installs no browser and reads no environment variable, so
# it cannot interfere with a project's own dependencies. It is keyed on the
# daily HARNESS_REFRESH (rebuild --refresh) rather than its own version pin:
# puppeteer-core tracks the protocol of the Chromium the image installs, and
# neither has a version the host could mirror, so one shared freshness key is
# the simpler and consistent choice.
ARG HARNESS_REFRESH=""
COPY scripts/toolchain-stub.sh scripts/install-toolchain-stubs.sh /tmp/
RUN set -e; \
    mkdir -p /out/usr/local/bin /out/usr/local/lib/harness-docker; \
    if [ "$E2E_BROWSER_TOOLCHAIN" != yes ]; then \
      /tmp/install-toolchain-stubs.sh /out chromium chromium-browser; \
    fi; \
    if [ "$E2E_BROWSER_TOOLCHAIN" = yes ]; then \
      npm install -g --ignore-scripts --prefix /out/usr/local puppeteer-core \
        && rm -rf /root/.npm; \
      node -e 'require("/out/usr/local/lib/node_modules/puppeteer-core"); console.log("puppeteer-core ok")'; \
    fi

# The glibc Python stage. Some Python projects depend on packages that publish
# only manylinux (glibc) wheels, which uv refuses on this musl image. With
# GLIBC_PYTHON_VERSIONS set, the image carries Debian's glibc runtime in the
# multiarch directory Alpine leaves unused, with the loader at the path glibc
# binaries expect, plus one python-build-standalone CPython per listed minor
# version, the build uv itself downloads on a glibc host, exposed on PATH as
# python3.X. gcompat is not an alternative: uv classifies its interpreter as
# plain linux and still refuses manylinux wheels. The patch release is the
# newest one this image's uv knows, since uv carries its download list inside
# its binary; the patch-free install path keeps a project's .venv valid across
# a patch bump. glibc's iconv charset modules (gconv, about 20 MB) are left
# out: Python carries its own codecs. The runtime copy sits above the version
# argument so that changing the list reuses it. See docs/setup.md for the
# known limits.
FROM debian:trixie-slim AS install-glibc-python
COPY --from=base /usr/local/bin/uv /usr/local/bin/uv
RUN set -eu; \
    case "$(uname -m)" in \
      aarch64) triplet=aarch64-linux-gnu; loader=/lib/ld-linux-aarch64.so.1 ;; \
      x86_64) triplet=x86_64-linux-gnu; loader=/lib64/ld-linux-x86-64.so.2 ;; \
      *) echo "glibc Python: unsupported architecture $(uname -m)" >&2; exit 1 ;; \
    esac; \
    mkdir /glibc-runtime; \
    dpkg -L libc6 libgcc-s1 libstdc++6 zlib1g | grep "^/usr/lib/$triplet/" | grep -v "^/usr/lib/$triplet/gconv" | while read -r file; do \
      if [ -d "$file" ] && [ ! -L "$file" ]; then continue; fi; \
      cp -a --parents "$file" /glibc-runtime/; \
    done; \
    test -e "/glibc-runtime/usr/lib/$triplet/${loader##*/}"; \
    mkdir -p "/glibc-runtime${loader%/*}"; \
    ln -s "/usr/lib/$triplet/${loader##*/}" "/glibc-runtime$loader"
ARG GLIBC_PYTHON_VERSIONS=""
RUN set -eu; \
    mkdir -p /out; \
    if [ -n "$GLIBC_PYTHON_VERSIONS" ]; then \
      cp -a /glibc-runtime/. /out/; \
      mkdir -p /out/opt/glibc-python /out/usr/local/bin; \
      for version in $GLIBC_PYTHON_VERSIONS; do \
        uv python install --no-cache --no-bin --install-dir /tmp/uv-python "$version"; \
        installed=$(find /tmp/uv-python -mindepth 1 -maxdepth 1 -type d -name "cpython-$version.*-linux-*-gnu"); \
        test -n "$installed"; \
        test "$(printf '%s\n' "$installed" | wc -l)" -eq 1; \
        mv "$installed" "/out/opt/glibc-python/$version"; \
        ln -s "/opt/glibc-python/$version/bin/python$version" "/out/usr/local/bin/python$version"; \
      done; \
    fi

# ── Harness installs ─────────────────────────────────────────────
# Each harness installs in its own stage, keyed by its own <NAME>_REFRESH arg.
# The launcher sets that arg to the harness's latest upstream version (or, when
# it cannot be resolved, to the shared refresh token), so a harness reinstalls
# only when its own key or pin changes. Layers within one stage chain, so
# separate stages are what keep one harness's update from reinstalling the
# others. npm harnesses install under a private prefix and the final stage
# merges the prefixes into /usr/local.

FROM base AS install-opencode
ARG OPENCODE_VERSION=""
ARG OPENCODE_REFRESH=""
RUN if [ -n "$OPENCODE_VERSION" ]; then \
      npm install -g --prefix /opt/harness-prefix/opencode "opencode-ai@${OPENCODE_VERSION}"; \
    else \
      npm install -g --prefix /opt/harness-prefix/opencode opencode-ai; \
    fi \
    && rm -rf /root/.npm \
    # npm installs every libc and CPU variant; only the one postinstall linked to bin/opencode.exe runs.
    && opencode_package=/opt/harness-prefix/opencode/lib/node_modules/opencode-ai \
    && for platform_package in "$opencode_package"/node_modules/opencode-*; do \
         [ "$platform_package/bin/opencode" -ef "$opencode_package/bin/opencode.exe" ] \
           || rm -rf "$platform_package"; \
       done \
    && /opt/harness-prefix/opencode/bin/opencode --version

# Vibe verifies TLS against the certifi bundle in its own environment, which
# only changes when Vibe's dependencies do. Use the OS store instead, which the
# package upgrade keeps current.
FROM base AS install-vibe
ARG VIBE_VERSION=""
ARG VIBE_REFRESH=""
ENV UV_TOOL_DIR=/opt/uv-tools
ENV UV_TOOL_BIN_DIR=/opt/harness-prefix/vibe/bin
ENV VIBE_ENABLE_SYSTEM_TRUST_STORE=true
# Some releases publish only glibc wheels. Refusing to build mistral-vibe from
# source makes uv pick the newest release that installs on musl, instead of
# failing on a missing Rust toolchain.
RUN if [ -n "$VIBE_VERSION" ]; then \
      uv tool install --no-cache --no-build-package mistral-vibe "mistral-vibe==${VIBE_VERSION}"; \
    else \
      uv tool install --no-cache --no-build-package mistral-vibe mistral-vibe; \
    fi \
    && chmod -R a+rX /opt/uv-tools \
    && gosu "${HOST_USER}" /opt/harness-prefix/vibe/bin/vibe --version

FROM base AS install-pi
ARG PI_VERSION=""
ARG PI_REFRESH=""
RUN if [ -n "$PI_VERSION" ]; then \
      npm install -g --ignore-scripts --prefix /opt/harness-prefix/pi "@earendil-works/pi-coding-agent@${PI_VERSION}"; \
    else \
      npm install -g --ignore-scripts --prefix /opt/harness-prefix/pi @earendil-works/pi-coding-agent; \
    fi \
    && rm -rf /root/.npm \
    # Older pi releases shrinkwrap esbuild for every platform; only this one
    # runs. Newer releases no longer ship esbuild at all, so skip the prune.
    && pi_package=/opt/harness-prefix/pi/lib/node_modules/@earendil-works/pi-coding-agent \
    && if [ -d "$pi_package/node_modules/@esbuild" ]; then \
         esbuild_platform=$(node -p 'process.platform + "-" + process.arch') \
         && test -d "$pi_package/node_modules/@esbuild/$esbuild_platform" \
         && find "$pi_package/node_modules/@esbuild" -mindepth 1 -maxdepth 1 ! -name "$esbuild_platform" -exec rm -rf {} + \
         && (cd "$pi_package" && node -e 'require("esbuild").transformSync("let ok = true")'); \
       fi \
    && /opt/harness-prefix/pi/bin/pi --version

FROM base AS install-codex
ARG CODEX_VERSION=""
ARG CODEX_REFRESH=""
RUN if [ -n "$CODEX_VERSION" ]; then \
      npm install -g --prefix /opt/harness-prefix/codex "@openai/codex@${CODEX_VERSION}"; \
    else \
      npm install -g --prefix /opt/harness-prefix/codex @openai/codex; \
    fi \
    && rm -rf /root/.npm \
    && vendored_rg=$(find /opt/harness-prefix/codex/lib/node_modules -type f -path '*/codex-path/rg' -print -quit) \
    && test -n "$vendored_rg" \
    && ln -sf /usr/bin/rg "$vendored_rg" \
    && "$vendored_rg" --version

# install.sh with no argument installs the `latest` release, which is the value
# CC_REFRESH is keyed on (see harness-versions.sh).
FROM base AS install-claude
ARG CC_VERSION=""
ARG CC_REFRESH=""
USER ${HOST_USER}
RUN curl -fsSL https://claude.ai/install.sh | bash \
    && if [ -n "$CC_VERSION" ]; then \
         "${HOME}/.local/bin/claude" update --target "$CC_VERSION"; \
       fi

# ── Final image ──────────────────────────────────────────────────
FROM base
COPY --from=install-go /out/ /
COPY --from=install-rust /out/ /
# The global puppeteer-core lands in /out/usr/local/lib/node_modules; COPY of a
# directory merges, so the global modules from `base` (typescript, pyright and
# any EXTRA_NPM_PACKAGES) are preserved, not replaced.
COPY --from=install-browser /out/ /
# Rust comes with cargo-audit, cargo-deny, cmake and sccache from Alpine, which
# ship prebuilt binaries and do not depend on Alpine's own rust or cargo, so
# they never shadow the rustup toolchain. cargo-deny needs git, which base has.
# perl is there for build scripts such as openssl-src that run perl's Configure.
ARG RUST_VERSION=""
RUN if [ -n "$RUST_VERSION" ]; then apk add --no-cache cargo-audit cargo-deny cmake perl sccache; fi
ENV RUSTUP_HOME=/usr/local/rustup
# The browser/E2E toolchain comes as Alpine packages: headless Chromium with
# software GL (swiftshader), fonts so rendered text is not tofu, and the ffmpeg
# CLI for media checks; chromium already pulls the libav libraries. The driver
# environment variables are added to the container by the controller's compose
# override, only when the toolchain is on: an always-set but empty
# PUPPETEER_EXECUTABLE_PATH would override a project's own .puppeteerrc, so
# with the toolchain off the image sets none of them. Playwright selects the
# system Chromium through `executablePath` because it has no executable-path
# variable of its own (see docs/setup.md).
ARG E2E_BROWSER_TOOLCHAIN=""
ENV E2E_BROWSER_TOOLCHAIN="${E2E_BROWSER_TOOLCHAIN}"
RUN if [ "$E2E_BROWSER_TOOLCHAIN" = yes ]; then apk add --no-cache chromium chromium-swiftshader font-freefont font-noto ffmpeg; fi
COPY --from=install-opencode /opt/harness-prefix/opencode/ /usr/local/
COPY --from=install-pi /opt/harness-prefix/pi/ /usr/local/
COPY --from=install-codex /opt/harness-prefix/codex/ /usr/local/
COPY --from=install-vibe /opt/uv-tools/ /opt/uv-tools/
COPY --from=install-vibe /opt/harness-prefix/vibe/bin/ /usr/local/bin/
COPY --from=install-claude --chown=${HOST_UID}:${HOST_UID} ${HOST_HOME}/.local/ ${HOST_HOME}/.local/
# Empty when GLIBC_PYTHON_VERSIONS is unset. The variable that makes uv prefer
# these interpreters comes from the controller's compose override, like the
# browser driver variables, so the image carries none of it with the list off.
COPY --from=install-glibc-python /out/ /
ENV OPENCODE_DISABLE_AUTOUPDATE=1
ENV UV_TOOL_DIR=/opt/uv-tools
ENV UV_TOOL_BIN_DIR=/usr/local/bin
ENV VIBE_ENABLE_SYSTEM_TRUST_STORE=true
# The image pins Claude Code; a rebuild updates it. DISABLE_AUTOUPDATER also
# stops Claude Code's background plugin update, so marketplaces that opt into
# auto-update would otherwise stay at the version installed last;
# FORCE_AUTOUPDATE_PLUGINS keeps that plugin update on.
ENV DISABLE_AUTOUPDATER=1
ENV FORCE_AUTOUPDATE_PLUGINS=1
ARG VIBE_VERSION=""

# ── Alpine package updates ──────────────────────────────────────
# `apk add` does not upgrade a package that a cached layer above already holds,
# so trust-store and other security fixes would otherwise wait for a --no-cache
# build. HARNESS_REFRESH changes at most once a day, on `rebuild --refresh`, and
# on --no-cache. The upgrade sits after the harness installs so that it never
# invalidates them; later layers are small.
ARG HARNESS_REFRESH=""
RUN apk upgrade --no-cache

# Each glibc Python must load the copied runtime rather than Alpine's musl
# libraries of the same names, resolve names and find the OS trust store. The
# check runs after the upgrade, which could otherwise change what it verified.
ARG GLIBC_PYTHON_VERSIONS=""
RUN --mount=type=bind,source=scripts/glibc-python-check.py,target=/tmp/glibc-python-check.py \
    set -eu; \
    for version in $GLIBC_PYTHON_VERSIONS; do "python$version" /tmp/glibc-python-check.py; done

# vibe.latest is recorded only for unpinned builds: there, resolving an older
# release shows the newer one is not installable on this image.
RUN set -eu; \
    mkdir -p /opt/harness-docker; \
    manifest=/opt/harness-docker/harness-versions; \
    : > "$manifest"; \
    capture_version() { \
      name="$1"; \
      shift; \
      output=$("$@" 2>/dev/null || true); \
      version=$(printf '%s\n' "$output" | sed -nE 's/^[^0-9]*([0-9]+([.][0-9]+)+[^[:space:]]*).*/\1/p' | head -n 1); \
      [ -n "$version" ] || version=unknown; \
      printf '%s=%s\n' "$name" "$version" >> "$manifest"; \
    }; \
    capture_version claude gosu "${HOST_USER}" env HOME="${HOST_HOME}" "${HOST_HOME}/.local/bin/claude" --version; \
    capture_version codex codex --version; \
    capture_version pi pi --version; \
    capture_version vibe gosu "${HOST_USER}" env HOME="${HOST_HOME}" vibe --version; \
    capture_version opencode opencode --version; \
    vibe_installed=$(uv tool list 2>/dev/null | sed -n 's/^mistral-vibe v//p' | head -n 1); \
    vibe_latest=$(curl -fsS --max-time 10 https://pypi.org/pypi/mistral-vibe/json 2>/dev/null \
      | python3 -c 'import json, sys; print(json.load(sys.stdin)["info"]["version"])' 2>/dev/null || true); \
    if [ -z "$VIBE_VERSION" ] && [ -n "$vibe_installed" ] && [ -n "$vibe_latest" ] \
      && [ "$vibe_installed" != "$vibe_latest" ]; then \
      printf 'vibe.latest=%s\n' "$vibe_latest" >> "$manifest"; \
    fi

ARG VERSION=""
LABEL org.opencontainers.image.version="$VERSION"

# ── Environment markers ───────────────────────────────────────────
RUN touch /this-is-claude-docker-env \
          /this-is-codex-docker-env \
          /this-is-pi-docker-env \
          /this-is-vibe-docker-env \
          /this-is-opencode-docker-env \
          /this-is-harness-docker-env

# ── Security wrappers (replace real binaries) ─────────────────────
RUN mkdir -p /usr/libexec/git-real    && mv /usr/bin/git    /usr/libexec/git-real/git \
 && mkdir -p /usr/libexec/docker-real && mv /usr/bin/docker /usr/libexec/docker-real/docker
COPY scripts/git-wrapper.sh    /usr/bin/git
COPY scripts/docker-wrapper.sh /usr/bin/docker
COPY scripts/harness-session.sh /usr/local/bin/harness-session
COPY scripts/entrypoint.sh     /usr/local/bin/entrypoint.sh
COPY docker/gitignore-global   /etc/gitignore_global
COPY docker/gitconfig-system   /etc/gitconfig
COPY scripts/profile-path.sh   /etc/profile.d/harness-path.sh
RUN chmod +x /usr/bin/git /usr/bin/docker /usr/local/bin/entrypoint.sh \
      /usr/local/bin/harness-session /etc/profile.d/harness-path.sh \
    && ln -sf harness-session /usr/local/bin/claude-session \
    && ln -sf harness-session /usr/local/bin/codex-session \
    && ln -sf harness-session /usr/local/bin/pi-session \
    && ln -sf harness-session /usr/local/bin/vibe-session \
    && ln -sf harness-session /usr/local/bin/opencode-session \
    && ln -sf /usr/local/bin/harness-notifier /usr/local/bin/claude-notifier \
    && ln -sf /usr/local/bin/harness-notifier /usr/local/bin/codex-notifier \
    && ln -sf /usr/local/bin/harness-notifier /usr/local/bin/pi-notifier \
    && ln -sf /usr/local/bin/harness-notifier /usr/local/bin/vibe-notifier \
    && ln -sf /usr/local/bin/harness-notifier /usr/local/bin/opencode-notifier

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["sleep", "infinity"]
