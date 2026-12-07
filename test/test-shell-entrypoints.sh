#!/bin/bash
# Probe real launchers through every available calling shell.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The override and the bound exist so that test-shell-entrypoints-alpine.sh can
# drive the Alpine probe with a mock docker; normal runs use neither.
REAL_DOCKER="${HARNESS_TEST_REAL_DOCKER:-$(command -v docker || true)}"
# A cold or busy VM can take well over 30 seconds to start the first container,
# so the version probe gets the same bound as the image pull.
ALPINE_PROBE_TIMEOUT="${HARNESS_TEST_ALPINE_PROBE_TIMEOUT:-120}"
mkdir -p "$ROOT/.tmp"
TMP=$(mktemp -d "$ROOT/.tmp/shell-entrypoints.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FIXTURE="$TMP/checkout"
mkdir -p "$FIXTURE/config" "$TMP/bin" "$TMP/work/project" "$TMP/home"
# Keep the test's generation pointer and generated state away from the live
# checkout, even while the optional image pull or package install is pending.
cp -R "$ROOT/bin" "$ROOT/scripts" "$ROOT/test" "$FIXTURE/"
cp "$ROOT/docker-compose.yml" "$FIXTURE/"
cp "$ROOT/config/harness-notifier.example" "$FIXTURE/config/"
printf 'manual\n' > "$FIXTURE/config/.current-generation"
cat > "$TMP/bin/docker" <<'EOF'
#!/bin/bash
case "$1" in
  info) ;;
  version) echo 1.44 ;;
  ps) [[ "$*" == *'service=harness'* ]] && echo cid-pinned || true ;;
  inspect)
    case "$*" in
      *State.Status*) echo running ;;
      *Config.Env*) ;;
      *com.docker.compose.oneoff*) echo False ;;
      *com.docker.compose.project*) echo harness-docker-gmanual ;;
      *) echo "$MOUNT" ;;
    esac ;;
  exec) [[ "$*" == *-session* ]] && echo harness-mock || true ;;
  compose) ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH" MOUNT="$TMP/work" HOME="$TMP/home"
export HARNESS_DOCKER_ROOT="$FIXTURE" HARNESS_DOCKER_SKIP_UPDATE_CHECK=1 HARNESS_DOCKER_USER=tester
unset SSH_AUTH_SOCK

summary=() failed=0
record_probe() {
  local label="$1"; shift
  if python3 "$ROOT/test/run-with-timeout.py" 30 /bin/bash "$FIXTURE/test/shell-entrypoint-probe.sh" "$@" > "$TMP/probe.log" 2>&1; then
    summary+=("* $label - PASSED")
  else
    cat "$TMP/probe.log"
    summary+=("* $label - FAILED")
    failed=1
  fi
}
shell_version() { "$1" --version | head -n 1 | sed -E "$2"; }

if command -v fish >/dev/null 2>&1; then
  version=$(shell_version fish 's/^fish, version ([^ ]+).*/\1/')
  record_probe "fish v$version" fish
else summary+=('* fish - NOT PRESENT'); fi
if command -v bash >/dev/null 2>&1; then
  version=$(shell_version bash 's/^GNU bash, version ([^ (]+).*/\1/')
  record_probe "bash v$version ($(command -v bash))" bash
else summary+=('* bash - NOT PRESENT'); fi
if [[ -x /bin/bash ]] && { ! command -v bash >/dev/null 2>&1 || [[ ! /bin/bash -ef $(command -v bash) ]]; }; then
  version=$(shell_version /bin/bash 's/^GNU bash, version ([^ (]+).*/\1/')
  record_probe "bash v$version (/bin/bash)" /bin/bash
fi
if command -v zsh >/dev/null 2>&1; then
  version=$(shell_version zsh 's/^zsh ([^ ]+).*/\1/')
  record_probe "zsh v$version" zsh
else summary+=('* zsh - NOT PRESENT'); fi

# Only the throwaway Alpine probe may use the network. Keep the image pull and
# package install bounded so a stalled registry or mirror cannot hang tests.
if [[ -z "$REAL_DOCKER" ]] || ! python3 "$ROOT/test/run-with-timeout.py" 15 "$REAL_DOCKER" info >/dev/null 2>&1; then
  summary+=('* alpine ash - NOT PRESENT (Docker unavailable)')
else
  # The wrapper permits run but may block `docker image inspect`.
  version=$(python3 "$ROOT/test/run-with-timeout.py" "$ALPINE_PROBE_TIMEOUT" "$REAL_DOCKER" run --rm --pull=never alpine:latest ash -c 'printf "%s %s\n" "$(cat /etc/alpine-release)" "$(busybox | head -n 1 | awk '\''{print $2}'\'' | sed s/^v//)"' 2> "$TMP/version.err") || version=''
  pull_failed=0
  if [[ -z "$version" ]]; then
    if python3 "$ROOT/test/run-with-timeout.py" 120 "$REAL_DOCKER" pull alpine:latest > "$TMP/pull.log" 2>&1; then
      version=$(python3 "$ROOT/test/run-with-timeout.py" "$ALPINE_PROBE_TIMEOUT" "$REAL_DOCKER" run --rm --pull=never alpine:latest ash -c 'printf "%s %s\n" "$(cat /etc/alpine-release)" "$(busybox | head -n 1 | awk '\''{print $2}'\'' | sed s/^v//)"' 2> "$TMP/version.err") || version=''
    else
      pull_failed=1
    fi
  fi
  if [[ -z "$version" ]]; then
    if ((pull_failed)); then
      summary+=('* alpine ash - NOT PRESENT (image pull failed)')
    elif grep -Fq 'timed out after' "$TMP/version.err"; then
      # A probe that never answered says nothing about the shell code; a
      # non-zero exit or a wrong answer is still a failure.
      summary+=('* alpine ash - NOT PRESENT (docker run timed out)')
    else
      cat "$TMP/version.err" >&2
      summary+=('* alpine ash - FAILED')
      failed=1
    fi
  else
    read -r alpine_version busybox_version <<< "$version"
    if python3 "$ROOT/test/run-with-timeout.py" 180 "$REAL_DOCKER" run --rm --pull=never \
      -v "$TMP:$TMP" -w "$FIXTURE" alpine:latest ash -c '
        if ! apk add --no-cache bash zsh procps >/dev/null 2>&1; then
          echo APK_ADD_FAILED
          exit 1
        fi
        echo APK_ADD_OK
        if [ "$3" = 0 ]; then
          probe_user=root
        else
          printf "probe:x:%s:%s::%s:/bin/ash\n" "$3" "$4" "$2/home" >> /etc/passwd
          probe_user=probe
        fi
        export HARNESS_DOCKER_ROOT="$1" MOUNT="$2/work" HOME="$2/home"
        export HARNESS_DOCKER_SKIP_UPDATE_CHECK=1 HARNESS_DOCKER_USER=tester PATH="$2/bin:$PATH"
        export PROBE_UID="$3" PROBE_GID="$4"
        su -p -s /bin/bash "$probe_user" -c '\''
          test "$(id -u)" = "$PROBE_UID" && test "$(id -g)" = "$PROBE_GID" &&
          bash "$HARNESS_DOCKER_ROOT/test/shell-entrypoint-probe.sh" ash
        '\''
      ' ash "$FIXTURE" "$TMP" "$(id -u)" "$(id -g)" > "$TMP/ash.log" 2>&1; then
      summary+=("* alpine v$alpine_version ash (busybox v$busybox_version) - PASSED")
    elif grep -Fxq APK_ADD_FAILED "$TMP/ash.log" || { grep -Fq 'timed out after 180 seconds' "$TMP/ash.log" && ! grep -Fxq APK_ADD_OK "$TMP/ash.log"; }; then
      summary+=('* alpine ash - NOT PRESENT (apk add failed or timed out)')
    else
      cat "$TMP/ash.log"
      summary+=("* alpine v$alpine_version ash (busybox v$busybox_version) - FAILED")
      failed=1
    fi
  fi
fi
echo '------------------------------'
printf '%s\n' "${summary[@]}"
echo '------------------------------'
exit "$failed"
