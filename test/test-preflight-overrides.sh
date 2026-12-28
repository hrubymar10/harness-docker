#!/bin/bash
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$ROOT"
source "$ROOT/test/bounded-wait.sh"
TMP=$(mktemp -d); source "$ROOT/test/fixture-root.sh"; make_fixture_root
LOCAL="$ROOT/config/docker-compose.local.yml"
restore() {
  if [[ -f "$TMP/lifecycle-home/.harness-docker-mcpbridge.pid" ]]; then
    kill "$(cat "$TMP/lifecycle-home/.harness-docker-mcpbridge.pid")" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap restore EXIT
mkdir -p "$TMP/bin" "$TMP/tmp"
cat > "$TMP/bin/docker" <<'EOF'
#!/bin/bash
printf '%q ' "$@" >> "$MOCK_LOG"; printf '\n' >> "$MOCK_LOG"
if [[ "$1" == compose ]] && [[ "$*" == *' build'* ]] && [[ "$MOCK_BUILD_FAIL" == 1 ]]; then exit 1; fi
if [[ "$1" == info ]]; then exit 0; fi
if [[ "$1" == version ]]; then echo "${MOCK_API:-1.44}"; exit 0; fi
if [[ "$1" == compose ]]; then
  for ((i=1;i<=$#;i++)); do if [[ "${!i}" == -f ]]; then j=$((i+1)); [[ -f "${!j}" ]] && sed 's/^/YAML:/' "${!j}" >> "$MOCK_LOG"; fi; done
  printf 'ENV: AGY_HOME_HOST=%s\n' "${AGY_HOME_HOST-unset}" >> "$MOCK_LOG"
  if [[ "$*" == *' config'* && "$*" != *' -q'* ]]; then printf 'services:\n  harness:\n    volumes:\n      - source: /allowed\n'; fi
  exit 0
fi
if [[ "$1" == tag ]]; then exit 0; fi
if [[ "$1" == ps ]]; then
  [[ "$*" != *--filter* ]] || echo mock-container
  exit 0
fi
if [[ "$1" == inspect ]]; then echo test-version; exit 0; fi
if [[ "$1" == exec ]]; then
  [[ "$*" != *curl* ]] || echo OK
  exit 0
fi
exit 2
EOF
cat > "$TMP/bin/git" <<'EOF'
#!/bin/bash
if [[ "$*" == *describe* ]]; then echo test-version; fi
exit 0
EOF
cat > "$TMP/bin/date" <<'EOF'
#!/bin/bash
if [[ "$*" == '+%s' ]]; then
  value=$(cat "$MOCK_DATE_COUNTER" 2>/dev/null || echo 1700000000)
  value=$((value + 1))
  echo "$value" > "$MOCK_DATE_COUNTER"
  echo "$value"
else
  /bin/date "$@"
fi
EOF
cat > "$TMP/bin/curl" <<'EOF'
#!/bin/bash
[[ "${MOCK_OFFLINE:-}" != 1 ]] || exit 1
case "$*" in
  *claude-code-releases/latest*) echo 4.5.6 ;;
  *pypi.org*) echo '{"info":{"version":"0.7.8"}}' ;;
  *antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/*.json) echo '{"version":"1.6.4"}' ;;
  *registry.npmjs.org/@openai%2fcodex/latest*) echo '{"version":"1.2.3"}' ;;
  *registry.npmjs.org/@earendil-works%2fpi-coding-agent/latest*) echo '{"version":"2.0.0"}' ;;
  *registry.npmjs.org/opencode-ai/latest*) echo '{"version":"3.1.0"}' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TMP/bin/docker" "$TMP/bin/git" "$TMP/bin/date" "$TMP/bin/curl"
export MOCK_LOG="$TMP/docker.log" MOCK_DATE_COUNTER="$TMP/date-counter"
common=(PATH="$TMP/bin:$PATH" TMPDIR="$TMP/tmp" HARNESS_DOCKER_SKIP_UPDATE_CHECK=1 ALLOWED_BIND_MOUNTS=/allowed HOST_UID=1000 HOST_USER=tester)

home="$TMP/home"; mkdir -p "$home/projects/secrets" "$home/.codex-custom/packages" "$home/.codex-custom/app-server-control"; touch "$home/projects/.env" "$home/AGENTS.md"
cat > "$LOCAL" <<EOF
services:
  harness:
    volumes:
      - $home/projects:$home/projects
x-excludes:
  - $home/projects/.env
  - $home/projects/secrets
EOF
env "${common[@]}" HOME="$home" HOST_HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude-custom" CODEX_HOME="$home/.codex-custom" PI_CODING_AGENT_DIR="$home/.pi/custom" PI_PACKAGE_DIR="$home/.pi/packages" VIBE_HOME="$home/.vibe-custom" OPENCODE_CONFIG_DIR="$home/.opencode-custom" XDG_CONFIG_HOME="$home/.config-custom" XDG_DATA_HOME="$home/.data-custom" DOCKER_GPU=all "$ROOT/bin/harness-docker-ctrl" build-image >/dev/null
for d in "$home/.claude-custom" "$home/.codex-custom" "$home/.pi/custom" "$home/.pi/packages" "$home/.vibe-custom" "$home/.opencode-custom" "$home/.data-custom/opencode" "$home/.gemini"; do [[ -d "$d" ]]; done
grep -Fxq "YAML:      - $home/AGENTS.md:$home/AGENTS.md" "$MOCK_LOG"
grep -Fxq "YAML:      - $home/.codex-custom/packages:ro,size=0" "$MOCK_LOG"
grep -Fxq "YAML:      - $home/.codex-custom/app-server-control:ro,size=0" "$MOCK_LOG"
grep -Fxq 'YAML:      - ${AGY_HOME_HOST}:${HOST_HOME}/.gemini' "$MOCK_LOG"
grep -Fxq "ENV: AGY_HOME_HOST=$home/.gemini" "$MOCK_LOG"
if grep -Fq "$home/.codex-custom/app-server-daemon" "$MOCK_LOG"; then exit 1; fi
grep -Fq 'count: all' "$MOCK_LOG"; grep -Fq "/dev/null:$home/projects/.env:ro" "$MOCK_LOG"; grep -Fq "$home/projects/secrets:ro,size=0" "$MOCK_LOG"
for variable in OPENCODE_CONFIG_DIR XDG_CONFIG_HOME XDG_DATA_HOME; do grep -Fq -- "- $variable" "$MOCK_LOG"; done

default_home="$TMP/default"; mkdir -p "$default_home"
env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u PI_CODING_AGENT_DIR -u PI_PACKAGE_DIR -u VIBE_HOME -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME -u XDG_DATA_HOME \
  "${common[@]}" HOME="$default_home" HOST_HOME="$default_home" "$ROOT/bin/harness-docker-ctrl" build-image > "$TMP/default.out" 2>&1
[[ -d "$default_home/.claude" && -d "$default_home/.codex" && -d "$default_home/.pi/agent" && -d "$default_home/.vibe" && -d "$default_home/.config/opencode" && -d "$default_home/.local/share/opencode" && -d "$default_home/.gemini" ]]
grep -Fq 'CLAUDE_CONFIG_DIR was not set' "$TMP/default.out"

# The Antigravity CLI reads its state from the container user's home, which is
# HOST_HOME: a host home that differs from $HOME still mounts at the same
# in-container path, and only the real host home is created.
: > "$MOCK_LOG"
split_home="$TMP/split-home"; split_host="$TMP/split-host"; mkdir -p "$split_home" "$split_host/projects"
env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u PI_CODING_AGENT_DIR -u PI_PACKAGE_DIR -u VIBE_HOME -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME -u XDG_DATA_HOME \
  "${common[@]}" HOME="$split_home" HOST_HOME="$split_host" "$ROOT/bin/harness-docker-ctrl" build-image > "$TMP/split.out" 2>&1
[[ ! -d "$split_home/.gemini" && -d "$split_host/.gemini" ]]
grep -Fxq "ENV: AGY_HOME_HOST=$split_host/.gemini" "$MOCK_LOG"

refuse_home="$TMP/refuse"; mkdir -p "$refuse_home"; touch "$refuse_home/.claude.json"
if env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u PI_CODING_AGENT_DIR -u PI_PACKAGE_DIR -u VIBE_HOME -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME -u XDG_DATA_HOME \
  "${common[@]}" HOME="$refuse_home" HOST_HOME="$refuse_home" "$ROOT/bin/harness-docker-ctrl" build-image > "$TMP/refuse.out" 2>&1; then exit 1; fi
grep -Fq 'Single-file bind mounts break' "$TMP/refuse.out"

if env "${common[@]}" HOME="$home" HOST_HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" CODEX_HOME=relative "$ROOT/bin/harness-docker-ctrl" build-image > "$TMP/absolute.out" 2>&1; then exit 1; fi
grep -Fq 'CODEX_HOME must be an absolute path' "$TMP/absolute.out"

if env "${common[@]}" HOME="$home" HOST_HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" XDG_DATA_HOME=relative "$ROOT/bin/harness-docker-ctrl" build-image > "$TMP/xdg-absolute.out" 2>&1; then exit 1; fi
grep -Fq 'XDG_DATA_HOME must be an absolute path' "$TMP/xdg-absolute.out"

: > "$MOCK_LOG"
if env "${common[@]}" HOME="$home" HOST_HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" AWS_AI_PROXY_ENABLED=false AWS_CRED_PROXY_PORT=1 HARNESS_DOCKER_AWS_PROXY_MIGRATION_CHOICE=s "$ROOT/bin/harness-docker-ctrl" build-image > "$TMP/aws.out" 2>&1; then exit 1; fi
grep -Fq 'Switch to aws-ai-proxy' "$TMP/aws.out"; if grep -q '^compose ' "$MOCK_LOG"; then exit 1; fi

if env "${common[@]}" HOME="$home" HOST_HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" MOCK_API=1.43 "$ROOT/bin/harness-docker-ctrl" build-image > "$TMP/api.out" 2>&1; then exit 1; fi
grep -Fq 'too old' "$TMP/api.out"

life_root="$TMP/controller-root"
mkdir -p "$life_root/config"
cp -R "$ROOT/bin" "$life_root/bin"
cp "$ROOT/docker-compose.yml" "$life_root/docker-compose.yml"
cp "$ROOT/config/harness-notifier.example" "$life_root/config/harness-notifier.example"
life_home="$TMP/lifecycle-home"; mkdir -p "$life_home"
life_common=("${common[@]}" HOME="$life_home" HOST_HOME="$life_home" CLAUDE_CONFIG_DIR="$life_home/.claude")

run_build_case() {
  local name="$1"; shift
  : > "$MOCK_LOG"
  env "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" "$@" > "$TMP/$name.out"
  grep '^compose .* build ' "$MOCK_LOG" > "$TMP/$name.build"
  grep -Fxq 'tag harness-docker:test-version harness-docker:latest ' "$MOCK_LOG"
}

run_build_case rebuild-one rebuild
grep -Fq -- '--build-arg HARNESS_REFRESH=' "$TMP/rebuild-one.build"
if grep -Fq -- '--no-cache' "$TMP/rebuild-one.build"; then exit 1; fi
first_refresh=$(sed -n 's/.*HARNESS_REFRESH=\([0-9][0-9]*\).*/\1/p' "$TMP/rebuild-one.build")
[[ -n "$first_refresh" && "$(cat "$life_root/config/.harness-refresh")" == "$first_refresh" ]]

# Per-harness cache keys carry each harness's latest version; the OS-upgrade
# token is reused while it is under a day old, so a rebuild with nothing new
# keeps every layer.
for key in CC_REFRESH=4.5.6 CODEX_REFRESH=1.2.3 PI_REFRESH=2.0.0 VIBE_REFRESH=0.7.8 OPENCODE_REFRESH=3.1.0 AGY_REFRESH=1.6.4; do
  grep -Fq -- "--build-arg $key" "$TMP/rebuild-one.build"
done
run_build_case rebuild-two rebuild
grep -Fq -- "HARNESS_REFRESH=$first_refresh" "$TMP/rebuild-two.build"
[[ "$(cat "$life_root/config/.harness-refresh")" == "$first_refresh" ]]

# An explicit --refresh or a stale token mints a new token.
run_build_case rebuild-refresh rebuild --refresh
refreshed=$(sed -n 's/.*HARNESS_REFRESH=\([0-9][0-9]*\).*/\1/p' "$TMP/rebuild-refresh.build")
[[ -n "$refreshed" && "$refreshed" != "$first_refresh" && "$(cat "$life_root/config/.harness-refresh")" == "$refreshed" ]]
echo 1000 > "$life_root/config/.harness-refresh"
run_build_case rebuild-stale rebuild
stale=$(sed -n 's/.*HARNESS_REFRESH=\([0-9][0-9]*\).*/\1/p' "$TMP/rebuild-stale.build")
[[ "$stale" != 1000 && "$(cat "$life_root/config/.harness-refresh")" == "$stale" ]]

# Offline: each unresolved harness is keyed to a value unique to the build, so
# it reinstalls, and says so.
: > "$MOCK_LOG"
env MOCK_OFFLINE=1 "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" rebuild > "$TMP/rebuild-offline.out" 2> "$TMP/rebuild-offline.err"
grep '^compose .* build ' "$MOCK_LOG" > "$TMP/rebuild-offline.build"
for key in CC CODEX PI VIBE OPENCODE AGY; do
  grep -Eq -- "--build-arg ${key}_REFRESH=unresolved-[0-9]+\\.[0-9]+" "$TMP/rebuild-offline.build"
done
[[ $(grep -c 'Could not resolve the latest' "$TMP/rebuild-offline.err") == 6 ]]

run_build_case rebuild-no-cache rebuild --no-cache
grep -Fq -- '--no-cache' "$TMP/rebuild-no-cache.build"
grep -Fq -- 'HARNESS_REFRESH=' "$TMP/rebuild-no-cache.build"
[[ "$(cat "$life_root/config/.harness-refresh")" =~ ^[0-9]+$ ]]

rm -f "$life_root/config/.harness-refresh"
rm -f "$life_root/config/.current-generation"
run_build_case start-default start
start_refresh=$(sed -n 's/.*HARNESS_REFRESH=\([0-9][0-9]*\).*/\1/p' "$TMP/start-default.build")
[[ -n "$start_refresh" && "$(cat "$life_root/config/.harness-refresh")" == "$start_refresh" ]]
if grep -Fq -- '--no-cache' "$TMP/start-default.build"; then exit 1; fi

# Now test start reuse
echo "1700000000" > "$life_root/config/.harness-refresh"
rm -f "$life_root/config/.current-generation"
run_build_case start-reuse start
grep -Fq -- 'HARNESS_REFRESH=1700000000' "$TMP/start-reuse.build"
[[ "$(cat "$life_root/config/.harness-refresh")" == 1700000000 ]]
if grep -Fq -- '--no-cache' "$TMP/start-reuse.build"; then echo "FAIL: start-reuse has no-cache"; exit 1; fi

rm -f "$life_root/config/.current-generation"
run_build_case start-no-cache start --no-cache
grep -Fq -- '--no-cache' "$TMP/start-no-cache.build"
grep -Fq -- 'HARNESS_REFRESH=' "$TMP/start-no-cache.build"
[[ "$(cat "$life_root/config/.harness-refresh")" =~ ^[0-9]+$ ]]

rm -f "$life_root/config/.harness-refresh"
rm -f "$life_root/config/.current-generation"
run_build_case image-default build-image
image_refresh=$(sed -n 's/.*HARNESS_REFRESH=\([0-9][0-9]*\).*/\1/p' "$TMP/image-default.build")
[[ -n "$image_refresh" && "$(cat "$life_root/config/.harness-refresh")" == "$image_refresh" ]]
if grep -Fq -- '--no-cache' "$TMP/image-default.build"; then exit 1; fi

for dropped_shell in mksh csh; do
  env "${life_common[@]}" CONTAINER_SHELL="/bin/$dropped_shell" "$life_root/bin/harness-docker-ctrl" build-image > "$TMP/dropped-$dropped_shell.out" 2>&1
  grep -Fq "Warning: shell '$dropped_shell' is not available in the Wolfi image; falling back to /bin/bash; see docs/migration.md." "$TMP/dropped-$dropped_shell.out"
done
env "${life_common[@]}" CONTAINER_SHELL=/bin/fish "$life_root/bin/harness-docker-ctrl" build-image > "$TMP/supported-shell.out" 2>&1
if grep -Fq 'is not available in the Wolfi image' "$TMP/supported-shell.out"; then exit 1; fi

echo invalid > "$life_root/config/.harness-refresh"
run_build_case image-invalid build-image
invalid_refresh=$(sed -n 's/.*HARNESS_REFRESH=\([0-9][0-9]*\).*/\1/p' "$TMP/image-invalid.build")
[[ -n "$invalid_refresh" && "$(cat "$life_root/config/.harness-refresh")" == "$invalid_refresh" ]]

# Now test image reuse
echo "1700000000" > "$life_root/config/.harness-refresh"
rm -f "$life_root/config/.current-generation"
run_build_case image-reuse build-image
grep -Fq -- 'HARNESS_REFRESH=1700000000' "$TMP/image-reuse.build"
[[ "$(cat "$life_root/config/.harness-refresh")" == 1700000000 ]]
if grep -Fq -- '--no-cache' "$TMP/image-reuse.build"; then echo "FAIL: image-reuse has no-cache"; exit 1; fi

rm -f "$life_root/config/.current-generation"
run_build_case image-no-cache build-image --no-cache
grep -Fq -- '--no-cache' "$TMP/image-no-cache.build"
grep -Fq -- 'HARNESS_REFRESH=' "$TMP/image-no-cache.build"
[[ "$(cat "$life_root/config/.harness-refresh")" =~ ^[0-9]+$ ]]

# Failed build must not update token
echo "1700000000" > "$life_root/config/.harness-refresh"
if env MOCK_BUILD_FAIL=1 "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" rebuild > "$TMP/rebuild-fail.out" 2>&1; then
  echo "FAIL: rebuild should fail" >&2
  exit 1
fi
[[ "$(cat "$life_root/config/.harness-refresh")" == "1700000000" ]]
unset MOCK_BUILD_FAIL

if env "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" rebuild --bogus > "$TMP/bogus.out" 2>&1; then exit 1; fi
grep -Fq 'usage: harness-docker-ctrl rebuild [--no-cache|--refresh]' "$TMP/bogus.out"

# Optional mcpbridge follows start/rebuild configuration and is always stopped.
mkdir -p "$life_root/mcpbridge"
cat > "$TMP/mcpbridge-mock" <<'EOF'
#!/bin/bash
set -euo pipefail
case "$1" in
  configured)
    [[ "$2" == --config ]]
    if grep -q 'INVALID' "$3"; then exit 2; fi
    if grep -Eq '"servers"[[:space:]]*:[[:space:]]*\[\]' "$3"; then exit 1; fi
    if grep -Eq '"enabled"[[:space:]]*:[[:space:]]*false' "$3"; then exit 1; fi
    ;;
  serve)
    [[ "$2" == --config && -f "$3" ]]
    printf 'mcpbridge stdout\n'
    printf 'mcpbridge stderr\n' >&2
    trap 'printf "stopped\n" >> "$MOCK_STOP_LOG"; exit 0' TERM INT
    while :; do sleep 1; done
    ;;
  *) exit 2 ;;
esac
EOF
cat > "$TMP/bin/go" <<'EOF'
#!/bin/bash
set -euo pipefail
[[ "$1" == build ]]
printf 'build\n' >> "$MOCK_GO_LOG"
while (($#)); do
  if [[ "$1" == -o ]]; then output="$2"; break; fi
  shift
done
cp "$MOCK_MCPBRIDGE_TEMPLATE" "$output.tmp"
chmod +x "$output.tmp"
mv "$output.tmp" "$output"
EOF
chmod +x "$TMP/mcpbridge-mock" "$TMP/bin/go"
export MOCK_MCPBRIDGE_TEMPLATE="$TMP/mcpbridge-mock"
export MOCK_GO_LOG="$TMP/mcpbridge-go.log"
export MOCK_STOP_LOG="$TMP/mcpbridge-stop.log"
: > "$MOCK_STOP_LOG"
mcp_pid_file="$life_home/.harness-docker-mcpbridge.pid"

wait_for_stop_count() {
  local want="$1" count attempts=20
  while ((attempts-- > 0)); do
    count=$(wc -l < "$MOCK_STOP_LOG" 2>/dev/null || true)
    [[ "${count:-0}" -ge "$want" ]] && return 0
    sleep 0.1
  done
  return 1
}

# An absent config stops a stale process without attempting a build.
cp "$TMP/mcpbridge-mock" "$life_root/mcpbridge/mcpbridge"
chmod +x "$life_root/mcpbridge/mcpbridge"
"$life_root/mcpbridge/mcpbridge" serve --config "$ROOT/config/mcpbridge.jsonc.example" >/dev/null 2>&1 &
absent_mcp_pid=$!
printf '%s\n' "$absent_mcp_pid" > "$mcp_pid_file"
env "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" start > "$TMP/mcp-absent.out"
wait_bounded 15 "$absent_mcp_pid" || true
wait_for_stop_count 1
[[ ! -f "$mcp_pid_file" ]] && ! kill -0 "$absent_mcp_pid" 2>/dev/null

printf '%s\n' '{"servers":[{"name":"fake","command":"fake"}]}' > "$life_root/config/mcpbridge.jsonc"
if ! env "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" start > "$TMP/mcp-start.out" 2>&1; then
  cat "$TMP/mcp-start.out" >&2
  exit 1
fi
[[ -f "$mcp_pid_file" ]] || { cat "$TMP/mcp-start.out" >&2; exit 1; }
kill -0 "$(cat "$mcp_pid_file")"
first_mcp_pid=$(cat "$mcp_pid_file")
grep -Fq 'mcpbridge stdout' "$life_root/config/logs/mcpbridge.log"
grep -Fq 'mcpbridge stderr' "$life_root/config/logs/mcpbridge.log"
[[ "$(wc -l < "$MOCK_GO_LOG")" -eq 1 ]]
env "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" start > "$TMP/mcp-start-again.out"
[[ "$(cat "$mcp_pid_file")" == "$first_mcp_pid" ]]
[[ "$(wc -l < "$MOCK_GO_LOG")" -eq 1 ]]
# Against a running generation, start does no toolchain resolution: an invalid
# mode and an EXTRA_* list for an off toolchain are not fatal there.
env "${life_common[@]}" MOCK_OFFLINE=1 GO_TOOLCHAIN=maybe RUST_TOOLCHAIN=no EXTRA_CARGO_PACKAGES=ripgrep \
  "$life_root/bin/harness-docker-ctrl" start > "$TMP/start-running-toolchains.out" 2>&1
grep -Fq 'is already running' "$TMP/start-running-toolchains.out"

printf '%s\n' '{"servers":[]}' > "$life_root/config/mcpbridge.jsonc"
env "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" start > "$TMP/mcp-empty.out"
wait_for_stop_count 2
[[ ! -f "$mcp_pid_file" ]]

printf '%s\n' '{"servers":[{"name":"fake","command":"fake"}]}' > "$life_root/config/mcpbridge.jsonc"
if ! env "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" rebuild > "$TMP/mcp-rebuild.out" 2>&1; then
  cat "$TMP/mcp-rebuild.out" >&2
  exit 1
fi
[[ -f "$mcp_pid_file" ]] || { cat "$TMP/mcp-rebuild.out" >&2; exit 1; }
kill -0 "$(cat "$mcp_pid_file")"
rebuild_mcp_pid=$(cat "$mcp_pid_file")
[[ "$(wc -l < "$MOCK_GO_LOG")" -eq 2 ]]

printf '%s\n' 'INVALID' > "$life_root/config/mcpbridge.jsonc"
if env "${life_common[@]}" "$life_root/bin/harness-docker-ctrl" start > "$TMP/mcp-invalid.out" 2>&1; then exit 1; fi
grep -Fq 'invalid mcpbridge config' "$TMP/mcp-invalid.out"
kill -0 "$rebuild_mcp_pid"

if env "${life_common[@]}" MOCK_API=1.43 "$life_root/bin/harness-docker-ctrl" stop > "$TMP/mcp-stop.out" 2>&1; then exit 1; fi
wait_for_stop_count 3
[[ ! -f "$mcp_pid_file" ]]

mkdir -p "$TMP/migration-root/config"
migration_root=$(cd "$TMP/migration-root" && pwd -P)
cp -R "$ROOT/bin" "$migration_root/bin"
cp "$ROOT/docker-compose.yml" "$migration_root/docker-compose.yml"
cp "$ROOT/config/harness-notifier.example" "$migration_root/config/harness-notifier.example"
migration_home="$TMP/migration-home"; mkdir -p "$migration_home"
migration_common=("${common[@]}" HOME="$migration_home" HOST_HOME="$migration_home" CLAUDE_CONFIG_DIR="$migration_home/.claude" WOLFI_MIGRATION_DONE=)
notice_header='Notice: the harness-docker image now uses Wolfi instead of Alpine.'
notice_path="CONTAINER_SHELL in $migration_root/config/.env: docs/migration.md#package-names"
check_migration_notice() {
  grep -Fq "$notice_header" "$1"
  grep -Fq 'Some packages were renamed or dropped, so check EXTRA_PACKAGES and' "$1"
  grep -Fq "$notice_path" "$1"
}
expected_env="$TMP/migration-expected.env"
printf '\n\nWOLFI_MIGRATION_DONE=1\n' > "$expected_env"

run_migration_build() {
  local name="$1"; shift
  : > "$MOCK_LOG"
  env "${migration_common[@]}" "$migration_root/bin/harness-docker-ctrl" "$@" > "$TMP/migration-$name.out" 2>&1
  check_migration_notice "$TMP/migration-$name.out"
  grep -q '^compose .* build ' "$MOCK_LOG"
}

# Non-interactive builds print the notice, continue, and never touch config/.env.
rm -f "$migration_root/config/.env"
run_migration_build build-image build-image
[[ ! -e "$migration_root/config/.env" ]]
run_migration_build rebuild rebuild
[[ ! -e "$migration_root/config/.env" ]]
rm -f "$migration_root/config/.current-generation"
run_migration_build start-build start
[[ ! -e "$migration_root/config/.env" ]]
: > "$MOCK_LOG"
env "${migration_common[@]}" "$migration_root/bin/harness-docker-ctrl" start > "$TMP/migration-start-running.out" 2>&1
grep -Fq 'is already running' "$TMP/migration-start-running.out"
if grep -Fq "$notice_header" "$TMP/migration-start-running.out"; then echo 'migration notice shown without a build' >&2; exit 1; fi
if grep -q '^compose .* build ' "$MOCK_LOG"; then echo 'start rebuilt a running generation' >&2; exit 1; fi

# Environment and config/.env both suppress the notice.
rm -f "$migration_root/config/.env"
: > "$MOCK_LOG"
env "${migration_common[@]}" WOLFI_MIGRATION_DONE=1 "$migration_root/bin/harness-docker-ctrl" build-image > "$TMP/migration-env-done.out" 2>&1
if grep -Fq "$notice_header" "$TMP/migration-env-done.out"; then echo 'WOLFI_MIGRATION_DONE=1 did not suppress notice' >&2; exit 1; fi
[[ ! -e "$migration_root/config/.env" ]]
env "${migration_common[@]}" WOLFI_MIGRATION_DONE=yes "$migration_root/bin/harness-docker-ctrl" build-image > "$TMP/migration-env-yes.out" 2>&1
if grep -Fq "$notice_header" "$TMP/migration-env-yes.out"; then echo 'WOLFI_MIGRATION_DONE=yes did not suppress notice' >&2; exit 1; fi
printf 'WOLFI_MIGRATION_DONE=1\n' > "$migration_root/config/.env"
env "${migration_common[@]}" "$migration_root/bin/harness-docker-ctrl" build-image > "$TMP/migration-file-done.out" 2>&1
if grep -Fq "$notice_header" "$TMP/migration-file-done.out"; then echo 'config/.env WOLFI_MIGRATION_DONE=1 did not suppress notice' >&2; exit 1; fi
printf 'WOLFI_MIGRATION_DONE=TRUE\n' > "$migration_root/config/.env"
env "${migration_common[@]}" "$migration_root/bin/harness-docker-ctrl" build-image > "$TMP/migration-file-true.out" 2>&1
if grep -Fq "$notice_header" "$TMP/migration-file-true.out"; then echo 'config/.env WOLFI_MIGRATION_DONE=TRUE did not suppress notice' >&2; exit 1; fi
rm -f "$migration_root/config/.env"

run_migration_pty() {
  local name="$1" input="${2-}"
  : > "$MOCK_LOG"
  if [[ -n "$input" ]]; then
    env "${migration_common[@]}" HARNESS_DOCKER_WOLFI_MIGRATION_TIMEOUT=1 PTY_INPUT="$input" \
      python3 "$TEST_ROOT/test/pty-run.py" "$migration_root/bin/harness-docker-ctrl" build-image \
      > "$TMP/migration-$name.out" 2>&1
  else
    env "${migration_common[@]}" HARNESS_DOCKER_WOLFI_MIGRATION_TIMEOUT=1 \
      python3 "$TEST_ROOT/test/pty-run.py" "$migration_root/bin/harness-docker-ctrl" build-image \
      > "$TMP/migration-$name.out" 2>&1
  fi
}

rm -f "$migration_root/config/.env"
run_migration_pty y $'y\n'
check_migration_notice "$TMP/migration-y.out"
grep -Fq 'Continue? [Y/n] (continues in 60s)' "$TMP/migration-y.out"
grep -q '^compose .* build ' "$MOCK_LOG"
cmp -s "$expected_env" "$migration_root/config/.env" || { echo 'y did not append the exact WOLFI_MIGRATION_DONE line' >&2; exit 1; }
: > "$MOCK_LOG"
env "${migration_common[@]}" "$migration_root/bin/harness-docker-ctrl" build-image > "$TMP/migration-second.out" 2>&1
if grep -Fq "$notice_header" "$TMP/migration-second.out"; then echo 'second build repeated the migration notice' >&2; exit 1; fi
cmp -s "$expected_env" "$migration_root/config/.env" || { echo 'second build changed config/.env' >&2; exit 1; }

rm -f "$migration_root/config/.env"
run_migration_pty enter $'\n'
grep -Fq 'Continue? [Y/n] (continues in 60s)' "$TMP/migration-enter.out"
cmp -s "$expected_env" "$migration_root/config/.env" || { echo 'Enter did not append the exact WOLFI_MIGRATION_DONE line' >&2; exit 1; }

rm -f "$migration_root/config/.env"
run_migration_pty timeout
check_migration_notice "$TMP/migration-timeout.out"
grep -Fq 'Continue? [Y/n] (continues in 60s)' "$TMP/migration-timeout.out"
grep -q '^compose .* build ' "$MOCK_LOG"
cmp -s "$expected_env" "$migration_root/config/.env" || { echo 'timeout did not append the exact WOLFI_MIGRATION_DONE line' >&2; exit 1; }

# bash 3.2 reports read -t timeout as status 1, like EOF; exercise that with a
# slow read wrapper while keeping the elapsed-time check.
printf '%s\n' \
  'read() {' \
  '  local arg' \
  '  for arg in "$@"; do' \
  '    if [[ "$arg" == -t ]]; then' \
  '      : > "$BASH32_READ_MARKER"' \
  '      sleep 1' \
  '      return 1' \
  '    fi' \
  '  done' \
  '  builtin read "$@"' \
  '}' > "$TMP/bash32-read.sh"
rm -f "$migration_root/config/.env"
: > "$MOCK_LOG"
env "${migration_common[@]}" BASH_ENV="$TMP/bash32-read.sh" BASH32_READ_MARKER="$TMP/bash32-read-used" HARNESS_DOCKER_WOLFI_MIGRATION_TIMEOUT=1 \
  python3 "$TEST_ROOT/test/pty-run.py" "$migration_root/bin/harness-docker-ctrl" build-image \
  > "$TMP/migration-timeout-status1.out" 2>&1
[[ -f "$TMP/bash32-read-used" ]]
check_migration_notice "$TMP/migration-timeout-status1.out"
grep -Fq 'Continue? [Y/n] (continues in 60s)' "$TMP/migration-timeout-status1.out"
grep -q '^compose .* build ' "$MOCK_LOG"
cmp -s "$expected_env" "$migration_root/config/.env" || { echo 'status-1 timeout did not append the exact WOLFI_MIGRATION_DONE line' >&2; exit 1; }

printf 'KEEP=1\n' > "$TMP/migration-sentinel.env"
cp "$TMP/migration-sentinel.env" "$migration_root/config/.env"
: > "$MOCK_LOG"
if env "${migration_common[@]}" HARNESS_DOCKER_WOLFI_MIGRATION_TIMEOUT=1 PTY_INPUT=$'n\n' \
  python3 "$TEST_ROOT/test/pty-run.py" "$migration_root/bin/harness-docker-ctrl" build-image \
  > "$TMP/migration-n.out" 2>&1; then
  echo 'migration prompt accepted n' >&2; exit 1
fi
check_migration_notice "$TMP/migration-n.out"
grep -Fq 'Continue? [Y/n] (continues in 60s)' "$TMP/migration-n.out"
cmp -s "$TMP/migration-sentinel.env" "$migration_root/config/.env" || { echo 'n changed config/.env' >&2; exit 1; }
if grep -q '^compose .* build ' "$MOCK_LOG"; then echo 'migration prompt built after n' >&2; exit 1; fi
rm -f "$migration_root/config/.env"

# Restart asks before stopping anything; refusing leaves the running generation
# and its pointer untouched.
printf 'migration-running\n' > "$migration_root/config/.current-generation"
: > "$MOCK_LOG"
if env "${migration_common[@]}" HARNESS_DOCKER_WOLFI_MIGRATION_TIMEOUT=1 PTY_INPUT=$'n\n' \
  python3 "$TEST_ROOT/test/pty-run.py" "$migration_root/bin/harness-docker-ctrl" restart \
  > "$TMP/migration-restart-n.out" 2>&1; then
  echo 'migration restart prompt accepted n' >&2; exit 1
fi
check_migration_notice "$TMP/migration-restart-n.out"
grep -Fq 'Continue? [Y/n] (continues in 60s)' "$TMP/migration-restart-n.out"
[[ "$(cat "$migration_root/config/.current-generation")" == migration-running ]]
if grep -q '^compose .* down' "$MOCK_LOG"; then echo 'restart downed a generation after n' >&2; exit 1; fi
[[ ! -e "$migration_root/config/.env" ]]

# A read-only config/.env must warn but not abort an accepted build.
printf 'KEEP=1\n' > "$migration_root/config/.env"
chmod 444 "$migration_root/config/.env"
: > "$MOCK_LOG"
if ! env "${migration_common[@]}" HARNESS_DOCKER_WOLFI_MIGRATION_TIMEOUT=1 PTY_INPUT=$'y\n' \
  python3 "$TEST_ROOT/test/pty-run.py" "$migration_root/bin/harness-docker-ctrl" build-image \
  > "$TMP/migration-readonly.out" 2>&1; then
  echo 'read-only config/.env aborted the build' >&2; exit 1
fi
check_migration_notice "$TMP/migration-readonly.out"
grep -Fq "Could not record WOLFI_MIGRATION_DONE=1 in $migration_root/config/.env; set it manually." "$TMP/migration-readonly.out"
grep -q '^compose .* build ' "$MOCK_LOG"
grep -Fxq 'KEEP=1' "$migration_root/config/.env"
if grep -Fq 'WOLFI_MIGRATION_DONE' "$migration_root/config/.env"; then echo 'read-only config/.env changed' >&2; exit 1; fi
chmod 644 "$migration_root/config/.env"
rm -f "$migration_root/config/.env"

# A non-interactive restart shows the notice and AWS migration warning once.
: > "$MOCK_LOG"
env "${migration_common[@]}" AWS_AI_PROXY_ENABLED=false AWS_CRED_PROXY_PORT=1 HARNESS_DOCKER_AWS_PROXY_MIGRATION_CHOICE=i \
  "$migration_root/bin/harness-docker-ctrl" restart > "$TMP/migration-restart-noninteractive.out" 2>&1
[[ "$(grep -Fc 'legacy AWS_CRED_PROXY_* settings are ignored' "$TMP/migration-restart-noninteractive.out" || true)" == 1 ]]
[[ "$(grep -Fc "$notice_header" "$TMP/migration-restart-noninteractive.out" || true)" == 1 ]]
grep -q '^compose .* down' "$MOCK_LOG"
grep -q '^compose .* build ' "$MOCK_LOG"

echo 'controller preflight overrides: ok'
