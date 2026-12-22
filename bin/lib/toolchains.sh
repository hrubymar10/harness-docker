# shellcheck shell=bash

# Language toolchains that the image can include (Go, Rust) plus the browser/E2E
# toolchain and the opt-in glibc Python interpreters. Go and Rust are switched
# by <NAME>_TOOLCHAIN=yes|auto|no (default auto) and resolved on the host before
# the build into a <NAME>_VERSION build argument; an empty version means the
# toolchain is not installed and the image gets stub commands instead. The
# browser toolchain has no version and no host tool to mirror, so it is
# switched by E2E_BROWSER_TOOLCHAIN=yes|no (default no). GLIBC_PYTHON_VERSIONS
# is a list of Python minor versions (default empty = off); it resolves no host
# version and does no network lookup. Sourced by harness-docker-ctrl, which runs
# under macOS bash 3.2: no associative arrays, no case modification, no letter
# ranges.

TOOLCHAIN_GO_FALLBACK=go1.26.0
TOOLCHAIN_GO_RE='^go[0-9]+\.[0-9]+(\.[0-9]+)?((rc|beta)[0-9]+)?$'

# Stable Go release from the Go project, e.g. go1.26.1; empty when unreachable.
toolchain_latest_go() {
  local out
  out=$(curl -fsS --max-time 10 'https://go.dev/VERSION?m=text' 2>/dev/null | head -n 1) || out=""
  [[ "$out" =~ $TOOLCHAIN_GO_RE ]] || out=""
  printf '%s' "$out"
}

# Stable Rust release from the channel manifest, e.g. 1.85.0; empty when
# unreachable. The version is the first `version = "X.Y.Z (...)"` line of the
# [pkg.rust] table.
toolchain_latest_rust() {
  local manifest out
  # The manifest is read in full before parsing: a parser that exits at the
  # first match would close the pipe on a large manifest, and curl's failure
  # would then discard a valid version under pipefail.
  manifest=$(curl -fsS --max-time 10 https://static.rust-lang.org/dist/channel-rust-stable.toml 2>/dev/null) || manifest=""
  out=$(printf '%s\n' "$manifest" \
    | awk '/^\[/ { in_rust = ($0 == "[pkg.rust]"); next }
           in_rust && !done && /^version = "/ { sub(/^version = "/, ""); sub(/[ "].*/, ""); print; done = 1 }') || out=""
  [[ "$out" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || out=""
  printf '%s' "$out"
}

# Host versions, empty when the tool is missing or prints something unexpected.
# Go prints release candidates and betas (go1.25rc1) as they are, and go.dev
# publishes them. A host rustc that is a nightly or beta names a stable release
# that may not exist yet, so it prints "prerelease" and the caller falls back to
# the latest stable.
toolchain_host_go() {
  local out
  command -v go >/dev/null 2>&1 || return 0
  out=$(go version 2>/dev/null | awk '{print $3}') || out=""
  [[ "$out" =~ $TOOLCHAIN_GO_RE ]] || out=""
  printf '%s' "$out"
}

toolchain_host_rust() {
  local out
  command -v rustc >/dev/null 2>&1 || return 0
  out=$(rustc --version 2>/dev/null | awk '{print $2}') || out=""
  if [[ "$out" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then printf '%s' "$out"
  elif [[ "$out" =~ ^[0-9]+\.[0-9]+\.[0-9]+- ]]; then printf prerelease
  fi
}

# Set TOOLCHAIN_RESULT to the version to install, or "" for not installed, and
# TOOLCHAIN_NOTE to why a version is missing when it is not simply off.
#   $1 label (Go|Rust)  $2 mode  $3 explicit pin  $4 host version  $5 latest-lookup function  $6 variable prefix (GO|RUST)
# An explicit pin means the toolchain is wanted at that version unless the mode
# is no. yes falls back to the latest stable when the host has none, and auto
# does so for a pre-release host rustc. Only Go has a built-in fallback for a
# failed lookup. Outside a build (TOOLCHAIN_BUILD not true) nothing touches the
# network and nothing is fatal: a version that would need a lookup stays empty
# with the note "unresolved".
toolchain_resolve_one() {
  local label="$1" mode="$2" pin="$3" host="$4" latest_fn="$5" prefix="$6" version="" build="${TOOLCHAIN_BUILD:-false}" need_latest=false
  TOOLCHAIN_RESULT=""
  TOOLCHAIN_NOTE=""
  case "$mode" in
    no)
      [[ -z "$pin" || "$build" != true ]] || echo "Note: ${prefix}_VERSION is ignored because ${prefix}_TOOLCHAIN=no." >&2
      return 0 ;;
    yes|auto)
      if [[ -n "$pin" ]]; then version="$pin"
      elif [[ -n "$host" && "$host" != prerelease ]]; then version="$host"
      elif [[ "$mode" == yes || "$host" == prerelease ]]; then need_latest=true
      fi ;;
    *)
      if [[ "$build" == true ]]; then die "${prefix}_TOOLCHAIN must be yes, auto, or no (got '$mode')"; fi
      TOOLCHAIN_NOTE="invalid mode"
      return 0 ;;
  esac
  if [[ "$need_latest" == true ]]; then
    if [[ "$build" != true ]]; then TOOLCHAIN_NOTE=unresolved; return 0; fi
    version=$("$latest_fn")
    if [[ -z "$version" ]]; then
      if [[ "$label" == Go ]]; then
        version="$TOOLCHAIN_GO_FALLBACK"
        echo "Warning: could not look up the latest Go release; using $version." >&2
      else
        die "could not look up the latest Rust release and the host has no stable rustc; set RUST_VERSION to pin one"
      fi
    fi
  fi
  TOOLCHAIN_RESULT="$version"
}

# Validate and resolve both toolchains, the browser toolchain and the glibc
# Python list; exports GO_TOOLCHAIN, RUST_TOOLCHAIN, GO_VERSION and RUST_VERSION
# (empty when off), E2E_BROWSER_TOOLCHAIN (yes or no), BROWSER_VERSION and
# GLIBC_PYTHON_VERSIONS (a normalised space-separated list of Python minor
# versions, empty when off; no host version and no network lookup). With the
# browser toolchain on, toolchain_compose_yaml adds the driver variables that
# point Node browser drivers at the system Chromium to the container
# environment, so a project's `npm install` does not download a browser it
# could not run on musl anyway. With the glibc Python list set, it also points
# uv at the PATH interpreters. Fails when an EXTRA_* package list is set for a
# toolchain that is off, or when glibc Python conflicts with EXTRA_PACKAGES.
resolve_toolchains() {
  GO_TOOLCHAIN="${GO_TOOLCHAIN:-auto}"
  RUST_TOOLCHAIN="${RUST_TOOLCHAIN:-auto}"
  E2E_BROWSER_TOOLCHAIN="${E2E_BROWSER_TOOLCHAIN:-no}"
  toolchain_resolve_one Go "$GO_TOOLCHAIN" "${GO_VERSION:-}" "$(toolchain_host_go)" toolchain_latest_go GO
  GO_VERSION="$TOOLCHAIN_RESULT"; GO_NOTE="$TOOLCHAIN_NOTE"
  toolchain_resolve_one Rust "$RUST_TOOLCHAIN" "${RUST_VERSION:-}" "$(toolchain_host_rust)" toolchain_latest_rust RUST
  RUST_VERSION="$TOOLCHAIN_RESULT"; RUST_NOTE="$TOOLCHAIN_NOTE"
  # The browser toolchain has no host version to resolve and no pin, so its
  # mode is only validated. Like the other toolchains, an invalid value stops
  # the build but only draws a note outside one. toolchain_compose_yaml adds
  # the driver variables that point Node at the system Chromium to the
  # container environment with the toolchain on; the image never carries them
  # set-but-empty, which would shadow a project's .puppeteerrc.
  BROWSER_VERSION=""
  case "$E2E_BROWSER_TOOLCHAIN" in
    yes)
      BROWSER_VERSION=chromium ;;
    no) ;;
    *)
      if [[ "${TOOLCHAIN_BUILD:-false}" == true ]]; then die "E2E_BROWSER_TOOLCHAIN must be yes or no (got '$E2E_BROWSER_TOOLCHAIN')"; fi
      BROWSER_NOTE="invalid mode" ;;
  esac
  GLIBC_PYTHON_NOTE=""
  local glibc_raw="${GLIBC_PYTHON_VERSIONS:-}" glibc_entry glibc_normalized="" glibc_valid=true glibc_pkg
  for glibc_entry in $glibc_raw; do
    if [[ ! "$glibc_entry" =~ ^3\.[0-9]+$ ]]; then
      if [[ "${TOOLCHAIN_BUILD:-false}" == true ]]; then
        die "GLIBC_PYTHON_VERSIONS must list Python minor versions such as 3.13 (got '$glibc_entry')"
      fi
      # The raw list stays as it was: `start` resolves once outside a build
      # and again inside it, and that second pass must still see the entry
      # to stop the build.
      GLIBC_PYTHON_NOTE="invalid list"
      glibc_valid=false
      break
    fi
    glibc_normalized+="$glibc_entry"$'\n'
  done
  if [[ "$glibc_valid" == true ]]; then
    if [[ -n "$glibc_normalized" ]]; then
      GLIBC_PYTHON_VERSIONS=$(printf '%s' "$glibc_normalized" \
        | sort -t. -k2,2n -u | tr '\n' ' ' | sed 's/ $//')
    else
      GLIBC_PYTHON_VERSIONS=""
    fi
  fi
  if [[ "$glibc_valid" == true && -n "$GLIBC_PYTHON_VERSIONS" ]]; then
    for glibc_pkg in ${EXTRA_PACKAGES:-}; do
      # apk also takes a package with a version constraint (gcompat=1.1.0-r4).
      case "${glibc_pkg%%[=<>~]*}" in
        gcompat|libc6-compat)
          if [[ "${TOOLCHAIN_BUILD:-false}" == true ]]; then
            die 'GLIBC_PYTHON_VERSIONS cannot be combined with gcompat or libc6-compat in EXTRA_PACKAGES: both install the glibc loader path'
          fi
          GLIBC_PYTHON_NOTE="conflicts with EXTRA_PACKAGES"
          break ;;
      esac
    done
  fi
  if [[ "${TOOLCHAIN_BUILD:-false}" == true ]]; then
    [[ -n "$GO_VERSION" || -z "${EXTRA_GO_PACKAGES:-}" ]] \
      || die 'EXTRA_GO_PACKAGES is set but the Go toolchain is not installed; set GO_TOOLCHAIN=yes (or have Go on the host with auto), or unset EXTRA_GO_PACKAGES'
    [[ -n "$RUST_VERSION" || -z "${EXTRA_CARGO_PACKAGES:-}" ]] \
      || die 'EXTRA_CARGO_PACKAGES is set but the Rust toolchain is not installed; set RUST_TOOLCHAIN=yes (or have Rust on the host with auto), or unset EXTRA_CARGO_PACKAGES'
  fi
  export GO_TOOLCHAIN RUST_TOOLCHAIN GO_VERSION RUST_VERSION
  export E2E_BROWSER_TOOLCHAIN BROWSER_VERSION GLIBC_PYTHON_VERSIONS
}

toolchain_status_line() {
  local label="$1" mode="$2" version="$3" note="${4:-}"
  printf '%-7s mode=%-4s version=%s\n' "$label" "$mode" "${version:-${note:-not installed}}"
}

print_toolchain_summary() {
  echo 'Toolchains (configured):'
  toolchain_status_line Go "$GO_TOOLCHAIN" "$GO_VERSION" "${GO_NOTE:-}" | sed 's/^/  /'
  toolchain_status_line Rust "$RUST_TOOLCHAIN" "$RUST_VERSION" "${RUST_NOTE:-}" | sed 's/^/  /'
  toolchain_status_line Browser "$E2E_BROWSER_TOOLCHAIN" "${BROWSER_VERSION:-}" "${BROWSER_NOTE:-}" | sed 's/^/  /'
  local python_mode=off python_version="$GLIBC_PYTHON_VERSIONS"
  [[ -z "$GLIBC_PYTHON_VERSIONS" || "${GLIBC_PYTHON_NOTE:-}" == 'invalid list' ]] || python_mode=glibc
  # A note replaces the list on the status line.
  [[ -z "${GLIBC_PYTHON_NOTE:-}" ]] || python_version=""
  toolchain_status_line Python "$python_mode" "$python_version" "${GLIBC_PYTHON_NOTE:-}" | sed 's/^/  /'
}

# Compose override for the toolchain caches, the browser driver variables and
# the uv Python preference. Resolved toolchains create and mount their host
# caches; an uncreatable directory is skipped with a warning. With the browser
# toolchain on, the driver variables that point Node at the system Chromium are
# added to the container environment here rather than in the image, so the
# image carries none of them (not even set-but-empty) when the toolchain is
# off. With GLIBC_PYTHON_VERSIONS set, the environment makes uv prefer the
# Python interpreters on PATH. This also
# runs during status/configuration, where creating empty cache dirs is
# harmless and keeps the rendered mount allowlist consistent with builds.
# Prints YAML on stdout, nothing when there is nothing to add.
# The cargo registry/git, Go package and sccache caches are mounted read-write
# from the host (see docs/security.md, Known limitations).
toolchain_compose_yaml() {
  local volumes="" env="" cargo_home dir quote sccache_dir sccache_size sccache_ok mirror_cargo
  # The browser driver variables come from here rather than the image so the
  # image never carries them set-but-empty with the toolchain off: an empty
  # PUPPETEER_EXECUTABLE_PATH would still override a project's .puppeteerrc.
  if [[ "${E2E_BROWSER_TOOLCHAIN:-no}" == yes ]]; then
    env=$'\n    environment:'
    env+=$'\n      PUPPETEER_SKIP_DOWNLOAD: \'true\''
    env+=$'\n      PUPPETEER_EXECUTABLE_PATH: /usr/bin/chromium-browser'
    env+=$'\n      PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD: \'1\''
  fi
  # uv prefers its own managed Pythons by default, and a musl one left in the
  # mirrored home would win and refuse manylinux wheels. uv ignores glibc
  # Pythons stored as managed installs on a musl host, so PATH is the only
  # channel; the variable comes from the override, not the image, so with the
  # list off the image carries none of it. An invalid list keeps its raw value
  # for the build to reject, so it adds nothing here.
  if [[ -n "${GLIBC_PYTHON_VERSIONS:-}" && "${GLIBC_PYTHON_NOTE:-}" != 'invalid list' ]]; then
    [[ -n "$env" ]] || env=$'\n    environment:'
    env+=$'\n      UV_PYTHON_PREFERENCE: system'
  fi
  if [[ -n "${GO_VERSION:-}" && -n "${GOPATH:-}" ]]; then
    if mkdir -p "$GOPATH/pkg" 2>/dev/null; then
      volumes+=$'\n      - '"$GOPATH/pkg:$HOST_HOME/go/pkg"
    else
      echo "Warning: could not create toolchain cache directory $GOPATH/pkg; skipping mount." >&2
    fi
  fi
  if [[ -n "${RUST_VERSION:-}" ]]; then
    cargo_home="${CARGO_HOME:-$HOME/.cargo}"
    local mounted=false
    for dir in registry git; do
      if mkdir -p "$cargo_home/$dir" 2>/dev/null; then
        volumes+=$'\n      - '"$cargo_home/$dir:$cargo_home/$dir"
        mounted=true
      else
        echo "Warning: could not create toolchain cache directory $cargo_home/$dir; skipping mount." >&2
      fi
    done
    # Shared sccache compile cache: create and mount the host directory like
    # the cargo caches. Only a directory that could be created gets a mount
    # and the sccache environment: without the mount the container-side cache
    # would be unsynchronized and an unusable path would break the entrypoint,
    # so Rust then builds normally without the wrapper. SCCACHE=no skips all
    # of it; anything else but yes warns and is treated as yes.
    sccache_dir="${SCCACHE_DIR:-$HOST_HOME/.cache/sccache}"
    sccache_size="${SCCACHE_CACHE_SIZE:-20G}"
    sccache_ok=false
    case "${SCCACHE:-yes}" in
      yes) ;;
      no) ;;
      *)
        echo "Warning: SCCACHE must be yes or no (got '${SCCACHE}'); treating it as yes." >&2 ;;
    esac
    if [[ "${SCCACHE:-yes}" != no ]]; then
      if mkdir -p "$sccache_dir" 2>/dev/null; then
        volumes+=$'\n      - '"$sccache_dir:$sccache_dir"
        sccache_ok=true
      else
        echo "Warning: could not create toolchain cache directory $sccache_dir; skipping mount and sccache." >&2
      fi
    fi
    quote="'"
    mirror_cargo=false
    if [[ "$mounted" == true || "$cargo_home" == "$HOST_HOME"/* ]]; then
      mirror_cargo=true
    fi
    if [[ "$sccache_ok" == true || "$mirror_cargo" == true ]]; then
      [[ -n "$env" ]] || env=$'\n    environment:'
      # The sccache settings apply whenever Rust is on, whether or not the
      # cargo caches could be mirrored: the wrapper is what makes builds share
      # results.
      if [[ "$sccache_ok" == true ]]; then
        env+=$'\n      RUSTC_WRAPPER: sccache'
        env+=$'\n      SCCACHE_DIR: '"'${sccache_dir//$quote/$quote$quote}'"
        env+=$'\n      CARGO_INCREMENTAL: \'0\''
        env+=$'\n      SCCACHE_CACHE_SIZE: '"'${sccache_size//$quote/$quote$quote}'"
      fi
      # Point cargo at the mirrored directory when it is mounted or lives in
      # the home directory, where the container user can create it.
      if [[ "$mirror_cargo" == true ]]; then
        # PATH is spelled out because a Compose environment cannot extend the
        # image's PATH; it matches the image's order, mise shims included, with
        # this directory added after /usr/local/cargo/bin, so cargo install
        # --root binaries resolve.
        env+=$'\n      CARGO_HOME: '"'${cargo_home//$quote/$quote$quote}'"
        env+=$'\n      PATH: '"'$HOST_HOME/.local/bin:/usr/local/custom-bin:$HOST_HOME/.local/share/mise/shims:/usr/local/go/bin:/usr/local/cargo/bin:${cargo_home//$quote/$quote$quote}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'"
      fi
    fi
  fi
  [[ -n "$volumes$env" ]] || return 0
  printf 'services:\n  harness:'
  [[ -z "$volumes" ]] || printf '\n    volumes:%s' "$volumes"
  printf '%s\n' "$env"
}
