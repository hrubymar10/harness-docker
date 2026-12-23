#!/bin/bash
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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
for d in "$home/.claude-custom" "$home/.codex-custom" "$home/.pi/custom" "$home/.pi/packages" "$home/.vibe-custom" "$home/.opencode-custom" "$home/.data-custom/opencode"; do [[ -d "$d" ]]; done
grep -Fxq "YAML:      - $home/AGENTS.md:$home/AGENTS.md" "$MOCK_LOG"
grep -Fxq "YAML:      - $home/.codex-custom/packages:ro,size=0" "$MOCK_LOG"
grep -Fxq "YAML:      - $home/.codex-custom/app-server-control:ro,size=0" "$MOCK_LOG"
if grep -Fq "$home/.codex-custom/app-server-daemon" "$MOCK_LOG"; then exit 1; fi
grep -Fq 'count: all' "$MOCK_LOG"; grep -Fq "/dev/null:$home/projects/.env:ro" "$MOCK_LOG"; grep -Fq "$home/projects/secrets:ro,size=0" "$MOCK_LOG"
for variable in OPENCODE_CONFIG_DIR XDG_CONFIG_HOME XDG_DATA_HOME; do grep -Fq -- "- $variable" "$MOCK_LOG"; done

default_home="$TMP/default"; mkdir -p "$default_home"
env -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u PI_CODING_AGENT_DIR -u PI_PACKAGE_DIR -u VIBE_HOME -u OPENCODE_CONFIG_DIR -u XDG_CONFIG_HOME -u XDG_DATA_HOME \
  "${common[@]}" HOME="$default_home" HOST_HOME="$default_home" "$ROOT/bin/harness-docker-ctrl" build-image > "$TMP/default.out" 2>&1
[[ -d "$default_home/.claude" && -d "$default_home/.codex" && -d "$default_home/.pi/agent" && -d "$default_home/.vibe" && -d "$default_home/.config/opencode" && -d "$default_home/.local/share/opencode" ]]
grep -Fq 'CLAUDE_CONFIG_DIR was not set' "$TMP/default.out"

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
for key in CC_REFRESH=4.5.6 CODEX_REFRESH=1.2.3 PI_REFRESH=2.0.0 VIBE_REFRESH=0.7.8 OPENCODE_REFRESH=3.1.0; do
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
for key in CC CODEX PI VIBE OPENCODE; do
  grep -Eq -- "--build-arg ${key}_REFRESH=unresolved-[0-9]+\\.[0-9]+" "$TMP/rebuild-offline.build"
done
[[ $(grep -c 'Could not resolve the latest' "$TMP/rebuild-offline.err") == 5 ]]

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

: > "$MOCK_LOG"
env "${life_common[@]}" EXTRA_PACKAGES="python3 github-cli" "$life_root/bin/harness-docker-ctrl" build-image > "$TMP/packages.out" 2>&1
grep -Fq 'Warning: EXTRA_PACKAGES uses names from the former Alpine image: python3 github-cli; see docs/migration.md#package-names.' "$TMP/packages.out"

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
echo 'controller preflight overrides: ok'
