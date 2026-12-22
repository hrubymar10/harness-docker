#!/bin/bash
# Go and Rust toolchain switches: mode resolution, EXTRA_* guards, stubs, and
# the compose override. Docker, curl and the host tools are mocked.
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# Resolved before any HOME override: the compose plugin may live only under the real ~/.docker.
DOCKER_CONFIG_REAL="${DOCKER_CONFIG:-$HOME/.docker}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/hostgo" "$TMP/hostrust" "$TMP/tools"
# A PATH holding only what the resolver needs, so a real go or rustc on the
# machine running the test cannot leak in as a host tool.
for tool in bash awk sed head tr sort grep wc printf cat mkdir install ln dirname; do
  src=$(command -v "$tool" 2>/dev/null || true)
  [[ "$src" == /* ]] && ln -s "$src" "$TMP/tools/$tool"
done

assert_eq() { [[ "$1" == "$2" ]] || { printf 'assertion failed: got [%s] want [%s] (%s)\n' "$1" "$2" "${3:-}" >&2; exit 1; }; }

# Network: only the two latest-version endpoints, unless MOCK_OFFLINE=1.
cat > "$TMP/bin/curl" <<'MOCK'
#!/bin/bash
[[ "${MOCK_OFFLINE:-}" != 1 ]] || exit 1
case "$*" in
  *go.dev/VERSION*) printf 'go1.30.2\ntime 2030-01-01T00:00:00Z\n' ;;
  *channel-rust-stable.toml*) printf '[date]\ndate = "2030-01-01"\n\n[pkg.cargo]\nversion = "0.99.0 (abc 2030-01-01)"\n\n[pkg.rust]\nversion = "1.99.4 (def 2030-01-01)"\n' ;;
  *) exit 1 ;;
esac
MOCK
printf '#!/bin/bash\necho "${MOCK_GO_OUT:-go version go1.24.3 darwin/arm64}"\n' > "$TMP/hostgo/go"
printf '#!/bin/bash\necho "${MOCK_RUSTC_OUT:-rustc 1.83.0 (90b35a623 2024-11-26)}"\n' > "$TMP/hostrust/rustc"
chmod +x "$TMP/bin/curl" "$TMP/hostgo/go" "$TMP/hostrust/rustc"

# Resolve in a subshell with a PATH that has the host tools or not. A minimal
# PATH keeps any real go/rustc out of the test.
resolve() { # <host go: y|n> <host rust: y|n> VAR=value... -> "GO|RUST|GOMODE|RUSTMODE"
  local hostpath="$TMP/bin:$TMP/tools"
  [[ "$1" != y ]] || hostpath="$TMP/hostgo:$hostpath"
  [[ "$2" != y ]] || hostpath="$TMP/hostrust:$hostpath"
  shift 2
  (
    unset GO_TOOLCHAIN RUST_TOOLCHAIN GO_VERSION RUST_VERSION EXTRA_GO_PACKAGES EXTRA_CARGO_PACKAGES \
      E2E_BROWSER_TOOLCHAIN BROWSER_VERSION GLIBC_PYTHON_VERSIONS GLIBC_PYTHON_NOTE EXTRA_PACKAGES
    export PATH="$hostpath" TOOLCHAIN_BUILD=true
    for kv in "$@"; do export "${kv?}"; done
    die() { echo "Error: $*" >&3; exit 1; }  # fd 3 keeps errors while notes are dropped
    # shellcheck source=bin/lib/toolchains.sh
    source "$ROOT/bin/lib/toolchains.sh"
    resolve_toolchains 2>/dev/null
    printf '%s|%s|%s|%s' "$GO_VERSION" "$RUST_VERSION" "$GO_TOOLCHAIN" "$RUST_TOOLCHAIN"
  ) 3>&2
}

# Browser resolution in the same subshell shape: MODE|BROWSER_VERSION.
resolve_browser() { # VAR=value... -> "E2E_BROWSER_TOOLCHAIN|BROWSER_VERSION"
  (
    unset GO_TOOLCHAIN RUST_TOOLCHAIN GO_VERSION RUST_VERSION EXTRA_GO_PACKAGES EXTRA_CARGO_PACKAGES \
      E2E_BROWSER_TOOLCHAIN BROWSER_VERSION GLIBC_PYTHON_VERSIONS GLIBC_PYTHON_NOTE EXTRA_PACKAGES
    export PATH="$TMP/bin:$TMP/tools" TOOLCHAIN_BUILD=true
    for kv in "$@"; do export "${kv?}"; done
    die() { echo "Error: $*" >&3; exit 1; }
    # shellcheck source=bin/lib/toolchains.sh
    source "$ROOT/bin/lib/toolchains.sh"
    resolve_toolchains 2>/dev/null
    printf '%s|%s' "$E2E_BROWSER_TOOLCHAIN" "$BROWSER_VERSION"
  ) 3>&2
}

# Glibc Python resolution in the same subshell shape:
# "GLIBC_PYTHON_VERSIONS|GLIBC_PYTHON_NOTE".
resolve_glibc_python() { # VAR=value... -> "VERSIONS|NOTE"
  (
    unset GO_TOOLCHAIN RUST_TOOLCHAIN GO_VERSION RUST_VERSION EXTRA_GO_PACKAGES EXTRA_CARGO_PACKAGES \
      E2E_BROWSER_TOOLCHAIN BROWSER_VERSION GLIBC_PYTHON_VERSIONS GLIBC_PYTHON_NOTE EXTRA_PACKAGES
    export PATH="$TMP/bin:$TMP/tools" TOOLCHAIN_BUILD=true
    for kv in "$@"; do export "${kv?}"; done
    die() { echo "Error: $*" >&3; exit 1; }
    # shellcheck source=bin/lib/toolchains.sh
    source "$ROOT/bin/lib/toolchains.sh"
    resolve_toolchains 2>/dev/null
    printf '%s|%s' "$GLIBC_PYTHON_VERSIONS" "${GLIBC_PYTHON_NOTE:-}"
  ) 3>&2
}

# auto is the default: the host version, or not installed.
assert_eq "$(resolve y y)" 'go1.24.3|1.83.0|auto|auto' 'auto with host tools'
assert_eq "$(resolve n n)" '||auto|auto' 'auto without host tools'
assert_eq "$(resolve y n)" 'go1.24.3||auto|auto' 'auto, host Go only'
# yes: host version, else latest stable.
assert_eq "$(resolve y y GO_TOOLCHAIN=yes RUST_TOOLCHAIN=yes)" 'go1.24.3|1.83.0|yes|yes' 'yes with host tools'
assert_eq "$(resolve n n GO_TOOLCHAIN=yes RUST_TOOLCHAIN=yes)" 'go1.30.2|1.99.4|yes|yes' 'yes without host tools'
# no: never installed, even with host tools.
assert_eq "$(resolve y y GO_TOOLCHAIN=no RUST_TOOLCHAIN=no)" '||no|no' 'no with host tools'
# An explicit pin wins when the toolchain is on, and is ignored for no.
assert_eq "$(resolve y y GO_VERSION=go1.22.1 RUST_VERSION=1.70.0)" 'go1.22.1|1.70.0|auto|auto' 'pin with host tools'
assert_eq "$(resolve n n GO_TOOLCHAIN=yes RUST_TOOLCHAIN=yes GO_VERSION=go1.22.1 RUST_VERSION=1.70.0)" 'go1.22.1|1.70.0|yes|yes' 'pin with yes'
assert_eq "$(resolve y y GO_TOOLCHAIN=no RUST_TOOLCHAIN=no GO_VERSION=go1.22.1 RUST_VERSION=1.70.0)" '||no|no' 'pin with no'
# The real manifest is large: the answer must survive a producer that is still
# writing after the version line, under pipefail.
cat > "$TMP/bin/curl" <<'MOCK'
#!/bin/bash
case "$*" in
  *channel-rust-stable.toml*)
    printf '[pkg.rust]\nversion = "1.99.4 (def 2030-01-01)"\n'
    for ((i = 0; i < 3000; i++)); do printf '[pkg.other]\nversion = "0.0.1 (xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx)"\n'; done ;;
  *) exit 1 ;;
esac
MOCK
assert_eq "$(resolve n n RUST_TOOLCHAIN=yes)" '|1.99.4|auto|yes' 'large manifest'
cat > "$TMP/bin/curl" <<'MOCK'
#!/bin/bash
[[ "${MOCK_OFFLINE:-}" != 1 ]] || exit 1
case "$*" in
  *go.dev/VERSION*) printf 'go1.30.2\n' ;;
  *channel-rust-stable.toml*) printf '[pkg.rust]\nversion = "1.99.4 (def 2030-01-01)"\n' ;;
  *) exit 1 ;;
esac
MOCK

# Pre-release host rustc falls back to the latest stable, under yes and auto; a pin still wins.
for mode in auto yes; do
  assert_eq "$(resolve n y "RUST_TOOLCHAIN=$mode" 'MOCK_RUSTC_OUT=rustc 1.87.0-nightly (abc 2025-03-01)')" "|1.99.4|auto|$mode" "nightly host, $mode"
  assert_eq "$(resolve n y "RUST_TOOLCHAIN=$mode" 'MOCK_RUSTC_OUT=rustc 1.86.0-beta.5 (abc 2025-03-01)')" "|1.99.4|auto|$mode" "beta host, $mode"
done
assert_eq "$(resolve n y 'MOCK_RUSTC_OUT=rustc 1.87.0-nightly (abc 2025-03-01)' RUST_VERSION=1.80.0)" '|1.80.0|auto|auto' 'pin beats nightly host'
assert_eq "$(resolve n y RUST_TOOLCHAIN=no 'MOCK_RUSTC_OUT=rustc 1.87.0-nightly (abc 2025-03-01)')" '||auto|no' 'no with nightly host'
if out=$(resolve n y 'MOCK_RUSTC_OUT=rustc 1.87.0-nightly (abc 2025-03-01)' MOCK_OFFLINE=1 2>&1); then echo 'nightly offline unexpectedly succeeded' >&2; exit 1; fi
grep -Fq 'could not look up the latest Rust release' <<< "$out"
# Go release candidates and betas pass through as the host prints them.
assert_eq "$(resolve y n 'MOCK_GO_OUT=go version go1.25rc1 linux/amd64')" 'go1.25rc1||auto|auto' 'go rc host'
assert_eq "$(resolve y n 'MOCK_GO_OUT=go version go1.25beta1 linux/amd64')" 'go1.25beta1||auto|auto' 'go beta host'
assert_eq "$(resolve y n 'MOCK_GO_OUT=go version devel go1.26-abc linux/amd64')" '||auto|auto' 'go devel host is not used'

# Outside a build nothing uses the network and nothing is fatal; an unresolved
# version is reported as such.
assert_eq "$(resolve n n TOOLCHAIN_BUILD=false RUST_TOOLCHAIN=yes MOCK_OFFLINE=1)" '||auto|yes' 'non-build yes, no host'
assert_eq "$(resolve n n TOOLCHAIN_BUILD=false GO_TOOLCHAIN=maybe EXTRA_GO_PACKAGES=a)" '||maybe|auto' 'non-build bad mode is not fatal'
assert_eq "$(resolve y y TOOLCHAIN_BUILD=false)" 'go1.24.3|1.83.0|auto|auto' 'non-build host versions'
out=$( (export TOOLCHAIN_BUILD=false RUST_TOOLCHAIN=yes PATH="$TMP/bin:$TMP/tools"; die() { exit 1; }; source "$ROOT/bin/lib/toolchains.sh"; unset GO_TOOLCHAIN GO_VERSION RUST_VERSION E2E_BROWSER_TOOLCHAIN; resolve_toolchains; print_toolchain_summary) )
grep -Fq 'Rust    mode=yes  version=unresolved' <<< "$out"
grep -Fq 'Go      mode=auto version=not installed' <<< "$out"
grep -Fq 'Browser mode=no   version=not installed' <<< "$out"
grep -Fq 'Toolchains (configured):' <<< "$out"

# A failed latest lookup: Go keeps its fallback, Rust has none.
assert_eq "$(resolve n n GO_TOOLCHAIN=yes MOCK_OFFLINE=1)" 'go1.26.0||yes|auto' 'go fallback offline'
assert_eq "$(resolve y y GO_TOOLCHAIN=yes RUST_TOOLCHAIN=yes MOCK_OFFLINE=1)" 'go1.24.3|1.83.0|yes|yes' 'host version needs no lookup'
if out=$(resolve n n RUST_TOOLCHAIN=yes MOCK_OFFLINE=1 2>&1); then echo 'rust yes offline unexpectedly succeeded' >&2; exit 1; fi
grep -Fq 'could not look up the latest Rust release' <<< "$out"
# A bad latest answer is rejected rather than passed to the build.
printf '#!/bin/bash\necho "<html>nope</html>"\n' > "$TMP/bin/curl"
assert_eq "$(resolve n n GO_TOOLCHAIN=yes)" 'go1.26.0||yes|auto' 'garbage answer falls back for go'
cat > "$TMP/bin/curl" <<'MOCK'
#!/bin/bash
[[ "${MOCK_OFFLINE:-}" != 1 ]] || exit 1
case "$*" in
  *go.dev/VERSION*) printf 'go1.30.2\n' ;;
  *channel-rust-stable.toml*) printf '[pkg.rust]\nversion = "1.99.4 (def 2030-01-01)"\n' ;;
  *) exit 1 ;;
esac
MOCK

# Invalid mode and EXTRA_* with the toolchain off fail clearly.
for bad in GO_TOOLCHAIN=maybe RUST_TOOLCHAIN=Yes RUST_TOOLCHAIN=true; do
  if out=$(resolve n n "$bad" 2>&1); then echo "$bad unexpectedly succeeded" >&2; exit 1; fi
  grep -Fq "${bad%%=*} must be yes, auto, or no" <<< "$out"
done
if out=$(resolve n n EXTRA_GO_PACKAGES=example.invalid/x@v1 2>&1); then echo 'extra go unexpectedly succeeded' >&2; exit 1; fi
grep -Fq 'EXTRA_GO_PACKAGES is set but the Go toolchain is not installed' <<< "$out"
if out=$(resolve y y RUST_TOOLCHAIN=no EXTRA_CARGO_PACKAGES=ripgrep 2>&1); then echo 'extra cargo unexpectedly succeeded' >&2; exit 1; fi
grep -Fq 'EXTRA_CARGO_PACKAGES is set but the Rust toolchain is not installed' <<< "$out"
assert_eq "$(resolve n n GO_TOOLCHAIN=yes EXTRA_GO_PACKAGES=a RUST_TOOLCHAIN=yes EXTRA_CARGO_PACKAGES=b)" 'go1.30.2|1.99.4|yes|yes' 'extras allowed when on'

# The browser toolchain: no auto, no host lookup and no pin. The driver
# environment for Puppeteer and Playwright comes from the compose override,
# checked below, never from the image.
assert_eq "$(resolve_browser)" 'no|' 'browser default is no'
assert_eq "$(resolve_browser E2E_BROWSER_TOOLCHAIN=no)" 'no|' 'browser no installs nothing'
assert_eq "$(resolve_browser E2E_BROWSER_TOOLCHAIN=yes)" 'yes|chromium' 'browser yes resolves chromium'
assert_eq "$(resolve_browser E2E_BROWSER_TOOLCHAIN=yes GO_TOOLCHAIN=no RUST_TOOLCHAIN=no MOCK_OFFLINE=1)" 'yes|chromium' 'browser yes needs no network'
if out=$(resolve_browser E2E_BROWSER_TOOLCHAIN=maybe 2>&1); then echo 'browser maybe unexpectedly succeeded' >&2; exit 1; fi
grep -Fq "E2E_BROWSER_TOOLCHAIN must be yes or no (got 'maybe')" <<< "$out"
assert_eq "$(resolve_browser E2E_BROWSER_TOOLCHAIN=maybe TOOLCHAIN_BUILD=false)" 'maybe|' 'non-build bad browser mode is not fatal'
out=$( (export TOOLCHAIN_BUILD=false E2E_BROWSER_TOOLCHAIN=yes PATH="$TMP/bin:$TMP/tools"; die() { exit 1; }; source "$ROOT/bin/lib/toolchains.sh"; unset GO_TOOLCHAIN GO_VERSION RUST_VERSION; resolve_toolchains; print_toolchain_summary) )
grep -Fq 'Browser mode=yes  version=chromium' <<< "$out"

# The glibc Python list: no host version and no network lookup.
assert_eq "$(resolve_glibc_python)" '|' 'glibc python unset'
assert_eq "$(resolve_glibc_python GLIBC_PYTHON_VERSIONS=3.13)" '3.13|' 'glibc python single'
assert_eq "$(resolve_glibc_python 'GLIBC_PYTHON_VERSIONS= 3.14  3.13 3.13 ')" '3.13 3.14|' 'glibc python normalised'
assert_eq "$(resolve_glibc_python 'GLIBC_PYTHON_VERSIONS=3.13 3.9')" '3.9 3.13|' 'glibc python numeric sort'
assert_eq "$(resolve_glibc_python GLIBC_PYTHON_VERSIONS=3.13 MOCK_OFFLINE=1)" '3.13|' 'glibc python needs no network'
for bad in 3 3.13.1 python3.13 2.7; do
  if out=$(resolve_glibc_python "GLIBC_PYTHON_VERSIONS=$bad" 2>&1); then echo "glibc python $bad unexpectedly succeeded" >&2; exit 1; fi
  grep -Fq "GLIBC_PYTHON_VERSIONS must list Python minor versions such as 3.13 (got '$bad')" <<< "$out"
  assert_eq "$(resolve_glibc_python "GLIBC_PYTHON_VERSIONS=$bad" TOOLCHAIN_BUILD=false)" "$bad|invalid list" "non-build invalid glibc python $bad"
done
# `start` resolves outside a build first and inside it second, in one shell:
# the build pass must still reject the entry the first pass flagged.
if out=$( (unset GO_TOOLCHAIN GO_VERSION RUST_VERSION E2E_BROWSER_TOOLCHAIN GLIBC_PYTHON_NOTE EXTRA_PACKAGES; export GLIBC_PYTHON_VERSIONS='3.13 3.13.1' PATH="$TMP/bin:$TMP/tools"; die() { echo "Error: $*" >&2; exit 1; }; source "$ROOT/bin/lib/toolchains.sh"; TOOLCHAIN_BUILD=false; resolve_toolchains 2>/dev/null; TOOLCHAIN_BUILD=true; resolve_toolchains 2>&1 >/dev/null) 2>&1); then echo 'invalid glibc python list survived a non-build resolve' >&2; exit 1; fi
grep -Fq "GLIBC_PYTHON_VERSIONS must list Python minor versions such as 3.13 (got '3.13.1')" <<< "$out"
for pkg in gcompat libc6-compat gcompat=1.1.0-r4 'libc6-compat>=1.2'; do
  if out=$(resolve_glibc_python GLIBC_PYTHON_VERSIONS=3.13 "EXTRA_PACKAGES=curl $pkg" 2>&1); then echo "glibc python with $pkg unexpectedly succeeded" >&2; exit 1; fi
  grep -Fq 'GLIBC_PYTHON_VERSIONS cannot be combined with gcompat or libc6-compat in EXTRA_PACKAGES: both install the glibc loader path' <<< "$out"
  assert_eq "$(resolve_glibc_python GLIBC_PYTHON_VERSIONS=3.13 "EXTRA_PACKAGES=curl $pkg" TOOLCHAIN_BUILD=false)" '3.13|conflicts with EXTRA_PACKAGES' "non-build $pkg conflict"
done
assert_eq "$(resolve_glibc_python EXTRA_PACKAGES=gcompat)" '|' 'gcompat without glibc python'
assert_eq "$(resolve_glibc_python GLIBC_PYTHON_VERSIONS=3.13 EXTRA_PACKAGES=gcompat-extra)" '3.13|' 'gcompat prefix does not conflict'
out=$( (unset GO_TOOLCHAIN GO_VERSION RUST_VERSION E2E_BROWSER_TOOLCHAIN GLIBC_PYTHON_NOTE EXTRA_PACKAGES; export TOOLCHAIN_BUILD=false GLIBC_PYTHON_VERSIONS='3.13 3.14' PATH="$TMP/bin:$TMP/tools"; die() { exit 1; }; source "$ROOT/bin/lib/toolchains.sh"; resolve_toolchains; print_toolchain_summary) )
assert_eq "$(grep -F 'Python  ' <<< "$out")" '  Python  mode=glibc version=3.13 3.14' 'glibc python status line'
out=$( (unset GO_TOOLCHAIN GO_VERSION RUST_VERSION E2E_BROWSER_TOOLCHAIN GLIBC_PYTHON_VERSIONS GLIBC_PYTHON_NOTE EXTRA_PACKAGES; export TOOLCHAIN_BUILD=false PATH="$TMP/bin:$TMP/tools"; die() { exit 1; }; source "$ROOT/bin/lib/toolchains.sh"; resolve_toolchains; print_toolchain_summary) )
assert_eq "$(grep -F 'Python  ' <<< "$out")" '  Python  mode=off  version=not installed' 'python off status line'
out=$( (unset GO_TOOLCHAIN GO_VERSION RUST_VERSION E2E_BROWSER_TOOLCHAIN GLIBC_PYTHON_NOTE EXTRA_PACKAGES; export TOOLCHAIN_BUILD=false GLIBC_PYTHON_VERSIONS=3 PATH="$TMP/bin:$TMP/tools"; die() { exit 1; }; source "$ROOT/bin/lib/toolchains.sh"; resolve_toolchains; print_toolchain_summary) )
assert_eq "$(grep -F 'Python  ' <<< "$out")" '  Python  mode=off  version=invalid list' 'python invalid status line'
# Stubs: one line on stderr, exit 1, named for the right setting.
mkdir -p "$TMP/stubs"
for cmd in go gofmt gopls cargo rustc rustup rustfmt cargo-clippy clippy-driver rust-analyzer chromium chromium-browser; do
  ln -s "$ROOT/scripts/toolchain-stub.sh" "$TMP/stubs/$cmd"
  rc=0; err=$("$TMP/stubs/$cmd" --version 2>&1 >/dev/null) || rc=$?
  assert_eq "$rc" 1 "$cmd exit"
  assert_eq "$(printf '%s\n' "$err" | wc -l | tr -d ' ')" 1 "$cmd lines"
  case "$cmd" in go*) tc=go; var=GO_TOOLCHAIN ;; chromium*) tc=browser; var=E2E_BROWSER_TOOLCHAIN ;; *) tc=rust; var=RUST_TOOLCHAIN ;; esac
  assert_eq "$err" "$tc toolchain is not installed in harness-docker; set $var=yes in config/.env and run harness-docker-ctrl rebuild" "$cmd message"
done

# Stub installation skips a command the image already provides.
mkdir -p "$TMP/existing" "$TMP/out"
printf '#!/bin/sh\necho real cargo\n' > "$TMP/existing/cargo"; chmod +x "$TMP/existing/cargo"
PATH="$TMP/existing:$TMP/tools" "$ROOT/scripts/install-toolchain-stubs.sh" "$TMP/out" cargo rustc >"$TMP/stubs.out"
[[ ! -e "$TMP/out/usr/local/bin/cargo" ]]
[[ -L "$TMP/out/usr/local/bin/rustc" ]]
grep -Fq 'no stub for cargo' "$TMP/stubs.out"
rc=0; err=$("$TMP/out/usr/local/bin/rustc" 2>&1) || rc=$?
assert_eq "$rc" 1 'installed stub exit'
grep -Fq 'rust toolchain is not installed' <<< "$err"

# Compose override: resolved toolchains create and mount their host caches.
home="$TMP/home"; mkdir -p "$home"/{.claude,.codex,.pi/agent,.vibe,.config/opencode,.local/share/opencode}
render() { # VAR=value... -> compose config of the base file plus the toolchain override
  (
    export HOST_HOME="$home" HOME="$home"
    unset GOPATH CARGO_HOME SCCACHE SCCACHE_DIR SCCACHE_CACHE_SIZE GO_VERSION RUST_VERSION \
      E2E_BROWSER_TOOLCHAIN PUPPETEER_SKIP_DOWNLOAD PUPPETEER_EXECUTABLE_PATH PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD \
      GLIBC_PYTHON_VERSIONS GLIBC_PYTHON_NOTE EXTRA_PACKAGES UV_PYTHON_PREFERENCE
    for kv in "$@"; do export "${kv?}"; done
    # shellcheck source=bin/lib/toolchains.sh
    source "$ROOT/bin/lib/toolchains.sh"
    yaml=$(toolchain_compose_yaml)
    files=(-f "$ROOT/docker-compose.yml")
    if [[ -n "$yaml" ]]; then printf '%s\n' "$yaml" > "$TMP/override.yml"; files+=(-f "$TMP/override.yml"); fi
    env -i PATH="$PATH" HOME="$home" DOCKER_CONFIG="$DOCKER_CONFIG_REAL" HOST_UID=1000 HOST_USER=tester HOST_HOME="$home" \
      CLAUDE_CONFIG_DIR_HOST="$home/.claude" CODEX_HOME_HOST="$home/.codex" PI_CODING_AGENT_DIR_HOST="$home/.pi/agent" \
      VIBE_HOME_HOST="$home/.vibe" OPENCODE_CONFIG_DIR_HOST="$home/.config/opencode" OPENCODE_DATA_DIR_HOST="$home/.local/share/opencode" \
      GO_VERSION="${GO_VERSION:-}" RUST_VERSION="${RUST_VERSION:-}" \
      docker compose --env-file /dev/null "${files[@]}" config
  )
}
out=$(render)
if grep -Fq "go/pkg" <<< "$out"; then echo 'go cache mounted while Go is off' >&2; exit 1; fi
if grep -Fq 'CARGO_HOME' <<< "$out"; then echo 'CARGO_HOME set while Rust is off' >&2; exit 1; fi
for var in PUPPETEER_SKIP_DOWNLOAD PUPPETEER_EXECUTABLE_PATH PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD; do
  if grep -Eq "^      $var:" <<< "$out"; then echo "$var set while the browser toolchain is off" >&2; exit 1; fi
done
if grep -Eq '^      UV_PYTHON_PREFERENCE:' <<< "$out"; then echo 'UV_PYTHON_PREFERENCE set while glibc Python is off' >&2; exit 1; fi
[[ ! -e "$home/go" && ! -e "$home/.cargo" ]]
grep -Eq '^        GO_VERSION: ""$|^        GO_VERSION: ' <<< "$out"

# Browser on: the driver environment reaches the container through the compose
# override, and the image itself (docker-compose.yml build args, Dockerfile
# ARG/ENV) carries no driver variable at all.
out=$(render E2E_BROWSER_TOOLCHAIN=yes)
for var in 'PUPPETEER_SKIP_DOWNLOAD: "true"' 'PUPPETEER_EXECUTABLE_PATH: /usr/bin/chromium-browser' 'PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD: "1"'; do
  grep -Fq "$var" <<< "$out" || { echo "browser driver env missing: $var" >&2; exit 1; }
done
# The driver vars still combine with the Rust environment in one override.
out=$(render E2E_BROWSER_TOOLCHAIN=yes RUST_VERSION=1.85.0)
grep -Fq 'RUSTC_WRAPPER: sccache' <<< "$out"
grep -Fq 'PUPPETEER_EXECUTABLE_PATH: /usr/bin/chromium-browser' <<< "$out"
grep -Fq 'ARG PUPPETEER' "$ROOT/Dockerfile" && { echo 'driver variable must not be an image ARG' >&2; exit 1; }
grep -Fq 'ENV PUPPETEER' "$ROOT/Dockerfile" && { echo 'driver variable must not be an image ENV' >&2; exit 1; }
if grep -Eq 'PUPPETEER|PLAYWRIGHT' "$ROOT/docker-compose.yml"; then echo 'driver variable must not be a compose build arg or environment entry' >&2; exit 1; fi

out=$(render GO_VERSION=go1.26.0 "GOPATH=$home/go")
grep -Fq "source: $home/go/pkg" <<< "$out"
grep -Fq "target: $home/go/pkg" <<< "$out"
[[ -d "$home/go/pkg" ]]
if grep -Fq 'CARGO_HOME' <<< "$out"; then echo 'CARGO_HOME set while Rust is off' >&2; exit 1; fi
# A failed Go cache creation warns once and leaves the rest of the override usable.
printf 'file\n' > "$TMP/go-fail"
out=$(render GO_VERSION=go1.26.0 "GOPATH=$TMP/go-fail" 2>"$TMP/go-warn")
if grep -Fq "source: $TMP/go-fail/pkg" <<< "$out"; then echo 'failed go cache mounted' >&2; exit 1; fi
[[ $(wc -l < "$TMP/go-warn" | tr -d ' ') == 1 ]]
grep -Fq "Warning: could not create toolchain cache directory $TMP/go-fail/pkg" "$TMP/go-warn"

# Rust on creates and mounts both cache directories, even without host Rust.
out=$(render RUST_VERSION=1.85.0)
[[ -d "$home/.cargo/registry" && -d "$home/.cargo/git" ]]
grep -Fq "source: $home/.cargo/registry" <<< "$out"
grep -Fq "target: $home/.cargo/registry" <<< "$out"
grep -Fq "source: $home/.cargo/git" <<< "$out"
grep -Fq "target: $home/.cargo/git" <<< "$out"
grep -Fq "CARGO_HOME: $home/.cargo" <<< "$out"
if grep -Fq "go/pkg" <<< "$out"; then echo 'go cache mounted while Go is off' >&2; exit 1; fi
# An off toolchain creates and mounts nothing, even after a resolved render.
rm -rf "$home/.cargo" "$home/go"
out=$(render)
[[ ! -e "$home/go" && ! -e "$home/.cargo" ]]
if grep -Fq "$home/.cargo/" <<< "$out"; then echo 'cargo cache mounted while Rust is off' >&2; exit 1; fi
if grep -Fq "$home/go/pkg" <<< "$out"; then echo 'go cache mounted while Go is off' >&2; exit 1; fi
# A custom host CARGO_HOME is mirrored at the same path.
out=$(render RUST_VERSION=1.85.0 "CARGO_HOME=$TMP/cargo-custom")
[[ -d "$TMP/cargo-custom/registry" && -d "$TMP/cargo-custom/git" ]]
grep -Fq "source: $TMP/cargo-custom/registry" <<< "$out"
grep -Fq "source: $TMP/cargo-custom/git" <<< "$out"
grep -Fq "target: $TMP/cargo-custom/registry" <<< "$out"
grep -Fq "target: $TMP/cargo-custom/git" <<< "$out"
grep -Fq "CARGO_HOME: $TMP/cargo-custom" <<< "$out"
grep -Fq "$TMP/cargo-custom/bin:" <<< "$out"   # PATH carries the mirrored cargo bin directory
grep -Fxq "      PATH: $home/.local/bin:/usr/local/custom-bin:$home/.local/share/mise/shims:/usr/local/go/bin:/usr/local/cargo/bin:$TMP/cargo-custom/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" <<< "$out"
# A failed cache directory creation skips that mount without losing the other.
mkdir -p "$TMP/cargo-fail"
printf 'file\n' > "$TMP/cargo-fail/registry"
out=$(render RUST_VERSION=1.85.0 "CARGO_HOME=$TMP/cargo-fail" 2>"$TMP/cargo-warn")
grep -Fq "source: $TMP/cargo-fail/git" <<< "$out"
if grep -Fq "source: $TMP/cargo-fail/registry" <<< "$out"; then echo 'failed cargo cache mounted' >&2; exit 1; fi
[[ $(wc -l < "$TMP/cargo-warn" | tr -d ' ') == 1 ]]
grep -Fq "Warning: could not create toolchain cache directory $TMP/cargo-fail/registry" "$TMP/cargo-warn"

# sccache: Rust on creates, mounts and configures the shared compile cache,
# even when the cargo caches cannot be mirrored.
rm -rf "$home/.cache"
out=$(render RUST_VERSION=1.85.0)
[[ -d "$home/.cache/sccache" ]]
grep -Fq "source: $home/.cache/sccache" <<< "$out"
grep -Fq "target: $home/.cache/sccache" <<< "$out"
grep -Fq 'RUSTC_WRAPPER: sccache' <<< "$out"
grep -Fq "SCCACHE_DIR: $home/.cache/sccache" <<< "$out"
grep -Eq 'CARGO_INCREMENTAL: "?0"?' <<< "$out"
grep -Fq 'SCCACHE_CACHE_SIZE: 20G' <<< "$out"
out=$(render RUST_VERSION=1.85.0 "CARGO_HOME=$TMP/cargo-fail" 2>"$TMP/cargo-fail-warn2")
grep -Fq 'RUSTC_WRAPPER: sccache' <<< "$out"
grep -Fq "SCCACHE_DIR: $home/.cache/sccache" <<< "$out"
grep -Fq "Warning: could not create toolchain cache directory $TMP/cargo-fail/registry" "$TMP/cargo-fail-warn2"
# Overrides for the directory and the size cap are respected.
rm -rf "$TMP/sccache-custom"
out=$(render RUST_VERSION=1.85.0 "SCCACHE_DIR=$TMP/sccache-custom" SCCACHE_CACHE_SIZE=10G)
[[ -d "$TMP/sccache-custom" ]]
grep -Fq "source: $TMP/sccache-custom" <<< "$out"
grep -Fq "target: $TMP/sccache-custom" <<< "$out"
grep -Fq "SCCACHE_DIR: $TMP/sccache-custom" <<< "$out"
grep -Fq 'SCCACHE_CACHE_SIZE: 10G' <<< "$out"
if grep -Fq "$home/.cache/sccache" <<< "$out"; then echo 'default sccache dir used despite override' >&2; exit 1; fi
# A failed sccache directory creation warns, adds no mount and, unlike the
# cargo caches, no sccache environment at all: the CARGO_HOME/PATH part stays
# as before and Rust builds normally without the wrapper.
printf 'file\n' > "$TMP/sccache-fail"
out=$(render RUST_VERSION=1.85.0 "SCCACHE_DIR=$TMP/sccache-fail" "CARGO_HOME=$TMP/cargo-ok" 2>"$TMP/sccache-warn")
if grep -Fq "source: $TMP/sccache-fail" <<< "$out"; then echo 'failed sccache cache mounted' >&2; exit 1; fi
if grep -Eq 'RUSTC_WRAPPER|SCCACHE_|CARGO_INCREMENTAL' <<< "$out"; then echo 'sccache env set despite unusable cache dir' >&2; exit 1; fi
grep -Fq "CARGO_HOME: $TMP/cargo-ok" <<< "$out"
grep -Fq "$TMP/cargo-ok/bin:" <<< "$out"
grep -Fq "Warning: could not create toolchain cache directory $TMP/sccache-fail" "$TMP/sccache-warn"
out=$(render RUST_VERSION=1.85.0 "SCCACHE_DIR=$TMP/sccache-fail" 2>"$TMP/sccache-warn2")
if grep -Eq 'RUSTC_WRAPPER|SCCACHE_|CARGO_INCREMENTAL' <<< "$out"; then echo 'sccache env set despite unusable cache dir' >&2; exit 1; fi
grep -Fq "CARGO_HOME: $home/.cargo" <<< "$out"
grep -Fq "Warning: could not create toolchain cache directory $TMP/sccache-fail" "$TMP/sccache-warn2"
# Rust off: no sccache directory, mount or environment variable.
rm -rf "$home/.cache" "$TMP/sccache-custom"
out=$(render)
[[ ! -e "$home/.cache/sccache" && ! -e "$TMP/sccache-custom" ]]
if grep -Fq 'SCCACHE' <<< "$out"; then echo 'sccache set while Rust is off' >&2; exit 1; fi
if grep -Fq 'RUSTC_WRAPPER' <<< "$out"; then echo 'RUSTC_WRAPPER set while Rust is off' >&2; exit 1; fi
if grep -Fq 'CARGO_INCREMENTAL' <<< "$out"; then echo 'CARGO_INCREMENTAL set while Rust is off' >&2; exit 1; fi
# SCCACHE=no opts out entirely: no directory, no mount, none of the four
# environment variables, even with a usable default path.
rm -rf "$home/.cache"
out=$(render RUST_VERSION=1.85.0 SCCACHE=no)
[[ ! -e "$home/.cache/sccache" ]]
if grep -Eq 'RUSTC_WRAPPER|SCCACHE_|CARGO_INCREMENTAL' <<< "$out"; then echo 'sccache env set despite SCCACHE=no' >&2; exit 1; fi
if grep -Fq "$home/.cache/sccache" <<< "$out"; then echo 'sccache mounted despite SCCACHE=no' >&2; exit 1; fi
# An invalid SCCACHE value warns and is treated as yes.
out=$(render RUST_VERSION=1.85.0 SCCACHE=maybe 2>"$TMP/sccache-mode-warn")
grep -Fq 'RUSTC_WRAPPER: sccache' <<< "$out"
[[ -d "$home/.cache/sccache" ]]
[[ $(wc -l < "$TMP/sccache-mode-warn" | tr -d ' ') == 1 ]]
grep -Fq "Warning: SCCACHE must be yes or no (got 'maybe')" "$TMP/sccache-mode-warn"
rm -rf "$home/.cache"

# The entrypoint hands the container's CARGO_HOME to the mirrored user, and
# only that directory; mounted host cache directories are never chowned. A
# bind mount landing below $HOST_HOME/.cache would otherwise leave that parent
# root-owned, so the entrypoint creates and chowns exactly that directory
# (non-recursively) and never the sccache directory itself.
grep -Fq 'chown "$HOST_USER:$HOST_USER" "$CARGO_HOME"' "$ROOT/scripts/entrypoint.sh"
grep -Fq 'mkdir -p "$HOST_HOME/.cache"' "$ROOT/scripts/entrypoint.sh"
grep -Fq 'chown "$HOST_USER:$HOST_USER" "$HOST_HOME/.cache"' "$ROOT/scripts/entrypoint.sh"
if grep -Eq 'chown.*-R.*"\$HOST_HOME/\.cache"' "$ROOT/scripts/entrypoint.sh"; then echo 'entrypoint must not chown .cache recursively' >&2; exit 1; fi
if grep -Fq 'SCCACHE_DIR' "$ROOT/scripts/entrypoint.sh"; then echo 'entrypoint must not touch the sccache directory' >&2; exit 1; fi
# cargo-audit, cargo-deny, cmake, perl and sccache come only with Rust, as
# Alpine packages. perl is needed by build scripts such as openssl-src.
grep -Fq 'if [ -n "$RUST_VERSION" ]; then apk add --no-cache cargo-audit cargo-deny cmake perl sccache; fi' "$ROOT/Dockerfile"
if grep -E 'cargo install[^#]*(cargo-audit|cargo-deny)' "$ROOT/Dockerfile" >/dev/null; then echo 'cargo-audit/deny must not be cargo-installed' >&2; exit 1; fi
# The browser packages come only with the browser toolchain on, as Alpine
# packages. With the toolchain on, a global puppeteer-core installs in the
# browser stage into /out: scripts only, so no browser download and no
# postinstall can run, keyed on the daily HARNESS_REFRESH, with a require
# smoke check. Nothing may npm-install any playwright variant globally, and
# the full `puppeteer` package must never appear, not even on a line that
# also installs puppeteer-core, so puppeteer is checked word by word.
grep -Fq 'if [ "$E2E_BROWSER_TOOLCHAIN" = yes ]; then apk add --no-cache chromium chromium-swiftshader font-freefont font-noto ffmpeg; fi' "$ROOT/Dockerfile"
grep -Fq 'npm install -g --ignore-scripts --prefix /out/usr/local puppeteer-core' "$ROOT/Dockerfile"
grep -Fq 'require("/out/usr/local/lib/node_modules/puppeteer-core")' "$ROOT/Dockerfile"
if grep -E 'npm install[^#]*playwright' "$ROOT/Dockerfile" >/dev/null; then echo 'playwright must not be npm-installed' >&2; exit 1; fi
if grep 'npm install' "$ROOT/Dockerfile" | sed 's/#.*//' | tr ' ' '\n' | grep -Fxq puppeteer; then echo 'the full puppeteer package must not be npm-installed' >&2; exit 1; fi
# The stub stage writes the stubs only when the toolchain is off; a Chromium
# that EXTRA_PACKAGES brought into `base` is present in this stage too, so the
# stub installer leaves it alone.
grep -Fq 'install-toolchain-stubs.sh /out chromium chromium-browser' "$ROOT/Dockerfile"
# The image keeps the host-mirrored bin directories ahead of the toolchains.
awk '/^ENV PATH="\/usr\/local\/go\/bin/ {g=NR} /^ENV PATH="\$\{HOST_HOME\}\/.local\/bin/ {l=NR} END {exit !(g && l && l > g)}' "$ROOT/Dockerfile"

# Glibc Python: uv prefers the PATH interpreters only when the list is set,
# and the variable comes from the override, never from the image.
out=$(render GLIBC_PYTHON_VERSIONS=3.13)
grep -Fq 'UV_PYTHON_PREFERENCE: system' <<< "$out"
if grep -Fq 'UV_PYTHON_PREFERENCE' "$ROOT/Dockerfile" || grep -Fq 'UV_PYTHON_PREFERENCE' "$ROOT/docker-compose.yml"; then
  echo 'UV_PYTHON_PREFERENCE must not be an image ARG/ENV or a compose entry' >&2; exit 1
fi
out=$(render GLIBC_PYTHON_VERSIONS=3.13 E2E_BROWSER_TOOLCHAIN=yes RUST_VERSION=1.85.0)
grep -Fq 'UV_PYTHON_PREFERENCE: system' "$TMP/override.yml"
grep -Fq 'PUPPETEER_EXECUTABLE_PATH: /usr/bin/chromium-browser' "$TMP/override.yml"
grep -Fq 'RUSTC_WRAPPER: sccache' "$TMP/override.yml"
awk '/PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD/ {p=NR} /UV_PYTHON_PREFERENCE/ {u=NR} END {exit !(p && u && u > p)}' "$TMP/override.yml"
# Dockerfile structure of the glibc Python stage.
grep -Fq 'FROM debian:trixie-slim AS install-glibc-python' "$ROOT/Dockerfile"
grep -Fq 'COPY --from=install-glibc-python /out/ /' "$ROOT/Dockerfile"
grep -Fq 'uv python install --no-cache --no-bin --install-dir' "$ROOT/Dockerfile"
awk '/^FROM .* AS install-glibc-python/ {g=1} g && /dpkg -L libc6 libgcc-s1 libstdc\+\+6 zlib1g/ {d=NR} g && /^ARG GLIBC_PYTHON_VERSIONS/ {a=NR} END {exit !(g && d && a && a > d)}' "$ROOT/Dockerfile"

# Both off: nothing extra at all.
assert_eq "$( (export HOST_HOME="$home" HOME="$home"; unset GO_VERSION RUST_VERSION GOPATH E2E_BROWSER_TOOLCHAIN GLIBC_PYTHON_VERSIONS; source "$ROOT/bin/lib/toolchains.sh"; toolchain_compose_yaml) )" '' 'both off emits nothing'
assert_eq "$( (export HOST_HOME="$home" HOME="$home" E2E_BROWSER_TOOLCHAIN=yes; unset GO_VERSION RUST_VERSION GOPATH GLIBC_PYTHON_VERSIONS; source "$ROOT/bin/lib/toolchains.sh"; toolchain_compose_yaml) )" "$(printf 'services:\n  harness:\n    environment:\n      PUPPETEER_SKIP_DOWNLOAD: \x27true\x27\n      PUPPETEER_EXECUTABLE_PATH: /usr/bin/chromium-browser\n      PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD: \x271\x27')" 'browser-only override is exactly the driver environment'
assert_eq "$( (export HOST_HOME="$home" HOME="$home" GLIBC_PYTHON_VERSIONS=3.13; unset GO_VERSION RUST_VERSION GOPATH E2E_BROWSER_TOOLCHAIN GLIBC_PYTHON_NOTE; source "$ROOT/bin/lib/toolchains.sh"; toolchain_compose_yaml) )" "$(printf 'services:\n  harness:\n    environment:\n      UV_PYTHON_PREFERENCE: system')" 'glibc python-only override is exactly the preference'
assert_eq "$( (export HOST_HOME="$home" HOME="$home" GLIBC_PYTHON_VERSIONS=3 PATH="$TMP/bin:$TMP/tools"; unset GO_TOOLCHAIN RUST_TOOLCHAIN GO_VERSION RUST_VERSION GOPATH E2E_BROWSER_TOOLCHAIN GLIBC_PYTHON_NOTE EXTRA_PACKAGES; source "$ROOT/bin/lib/toolchains.sh"; TOOLCHAIN_BUILD=false; resolve_toolchains 2>/dev/null; toolchain_compose_yaml) )" '' 'invalid glibc python list adds no preference'
echo 'toolchains: ok'
