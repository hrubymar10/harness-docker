#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/launcher-env.sh
source "$ROOT/test/launcher-env.sh"
source "$ROOT/test/bounded-wait.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/harness-blue-green.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/config" "$TEST_ROOT/mock-bin" "$TEST_ROOT/sessions"
touch "$TEST_ROOT/docker-compose.yml" "$TEST_ROOT/containers" "$TEST_ROOT/down-calls"

cat > "$TEST_ROOT/mock-bin/docker" <<'MOCK'
#!/bin/bash
set -euo pipefail
case "$1" in
  ps)
    project=""
    all=false
    for f in "$@"; do
      case "$f" in
        -a) all=true ;;
        label=com.docker.compose.project=*) project="${f#label=com.docker.compose.project=}" ;;
      esac
    done
    # Every fixture row is a real Compose service container, so both the
    # service and the container-only oneoff label filters always match here.
    if [[ -n "$project" ]]; then
      awk -F'|' -v project="$project" '$1 == project {print $2}' "$MOCK_CONTAINERS"
    else
      awk -F'|' '{print $1}' "$MOCK_CONTAINERS"
    fi
    ;;
  inspect)
    container="${*: -1}"
    # Every fixture container is a real Compose service container, so the
    # container-only oneoff label is always False.
    if [[ "$*" == *com.docker.compose.oneoff* ]]; then
      printf 'False\n'
    else
      awk -F'|' -v container="$container" '$2 == container {print $1}' "$MOCK_CONTAINERS"
    fi
    ;;
  exec)
    shift
    while [[ "${1:-}" == -* ]]; do
      [[ "$1" == -u ]] && shift
      shift
    done
    container="$1"; shift
    if [[ "$*" == *'kill -HUP'* ]]; then
      pidfile="${*: -1}"
      rm -f "$MOCK_SESSIONS/$container/$(basename "$pidfile")"
      echo pidfile_found
    fi
    ;;
  compose)
    project=""
    while (($#)); do
      if [[ "$1" == -p ]]; then project="$2"; shift 2
      elif [[ "$1" == down ]]; then break
      else shift
      fi
    done
    echo "$project" >> "$MOCK_DOWN_CALLS"
    [[ -z "${MOCK_DOWN_DELAY:-}" ]] || sleep "$MOCK_DOWN_DELAY"
    awk -F'|' -v project="$project" '$1 != project' "$MOCK_CONTAINERS" > "$MOCK_CONTAINERS.new"
    mv "$MOCK_CONTAINERS.new" "$MOCK_CONTAINERS"
    ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$TEST_ROOT/mock-bin/docker"

export PATH="$TEST_ROOT/mock-bin:$PATH"
export MOCK_CONTAINERS="$TEST_ROOT/containers"
export MOCK_DOWN_CALLS="$TEST_ROOT/down-calls"
export MOCK_SESSIONS="$TEST_ROOT/sessions"
export HARNESS_DOCKER_ROOT="$TEST_ROOT"
export HARNESS_DOCKER_SESSION_PID_DIR="$TEST_ROOT/session-pids"
export HARNESS_COMPOSE_PROJECT_NAME=harness-docker

# shellcheck disable=SC1091
source "$ROOT/bin/lib/generations.sh"
# shellcheck disable=SC1091
source "$ROOT/bin/lib/session-cleanup.sh"

assert_eq() {
  [[ "$1" == "$2" ]] || { echo "assertion failed: got '$1', want '$2'" >&2; exit 1; }
}

down_count() {
  wc -l < "$MOCK_DOWN_CALLS" | tr -d ' '
}

wait_for_down_count() {
  local expected="$1" attempt
  for ((attempt = 0; attempt < 100; attempt++)); do
    [[ "$(down_count)" == "$expected" ]] && return 0
    sleep 0.1
  done
  echo "timed out waiting for $expected down calls; got $(down_count)" >&2
  return 1
}

wait_for_generation_gone() {
  local project="$1" attempt
  for ((attempt = 0; attempt < 100; attempt++)); do
    grep -q "^$project|" "$MOCK_CONTAINERS" || return 0
    sleep 0.1
  done
  echo "timed out waiting for $project to be removed" >&2
  return 1
}

heartbeat_mtime() {
  _heartbeat_mtime "$1"
}

# A launcher pins a container, and its generation comes from that container's
# immutable Compose label rather than the mutable current pointer.
printf '%s\n' 'harness-docker-gold|container-old' > "$MOCK_CONTAINERS"
mkdir -p "$MOCK_SESSIONS/container-old" "$MOCK_SESSIONS/container-new"
write_current_generation old
pinned=$(current_agent_container_id)
assert_eq "$(container_generation "$pinned")" old
write_current_generation new
assert_eq "$pinned" container-old

# The current pointer is protected even before its first session heartbeat.
write_current_generation old
reap_retired_generations
assert_eq "$(down_count)" 0

# A discovered non-current generation with no heartbeat is reaped without a
# retirement marker.
printf '%s\n' 'harness-docker-gold|container-old' 'harness-docker-gnew|container-new' > "$MOCK_CONTAINERS"
write_current_generation new
reap_retired_generations
assert_eq "$(down_count)" 1
assert_eq "$(tail -n 1 "$MOCK_DOWN_CALLS")" harness-docker-gold

# A fresh heartbeat protects a non-current generation and counts as one live
# session. Once stale, that same generation is reaped and its directory pruned.
printf '%s\n' 'harness-docker-gold|container-old' >> "$MOCK_CONTAINERS"
mkdir -p "$TEST_ROOT/config/.generations/old"
touch "$TEST_ROOT/config/.generations/old/live.hb"
assert_eq "$(generation_session_count old)" 1
heartbeat_age=$(generation_last_heartbeat_age old)
((heartbeat_age < _SESSION_HEARTBEAT_STALE_AFTER_SECONDS))
reap_retired_generations
assert_eq "$(down_count)" 1
touch -t 200001010000 "$TEST_ROOT/config/.generations/old/live.hb"
assert_eq "$(generation_session_count old)" 0
reap_retired_generations
assert_eq "$(down_count)" 2
[[ ! -d "$TEST_ROOT/config/.generations/old" ]]

# Reaping is idempotent after Compose no longer reports the generation.
reap_retired_generations
reap_retired_generations
assert_eq "$(down_count)" 2

# Normal cleanup removes its fresh heartbeat before reaping, so a session that
# exits cleanly never protects an abandoned generation for the stale timeout.
# A slow down must not delay the caller.
printf '%s\n' 'harness-docker-gold|container-old' >> "$MOCK_CONTAINERS"
mkdir -p "$TEST_ROOT/config/.generations/old"
touch "$TEST_ROOT/config/.generations/old/clean.hb"
touch "$MOCK_SESSIONS/container-old/claude-session-clean.pid"
export HARNESS=claude
before_clean_exit=$(down_count)
export MOCK_DOWN_DELAY=4
python3 "$ROOT/test/run-with-timeout.py" 2 bash -c '
  . "$1"; . "$2"; HARNESS=claude
  run_session_cleanup container-old clean old test-user
' sh "$ROOT/bin/lib/generations.sh" "$ROOT/bin/lib/session-cleanup.sh" </dev/null
[[ ! -f "$MOCK_SESSIONS/container-old/claude-session-clean.pid" ]]
[[ ! -f "$TEST_ROOT/config/.generations/old/clean.hb" ]]
wait_for_down_count "$((before_clean_exit + 1))"
wait_for_generation_gone harness-docker-gold
unset MOCK_DOWN_DELAY

# The watchdog creates a heartbeat before detaching, refreshes it on cadence
# only while the exact parent identity lives, then removes it before reaping.
printf '%s\n' 'harness-docker-gold|container-old' >> "$MOCK_CONTAINERS"
touch "$MOCK_SESSIONS/container-old/claude-session-wd-sess.pid"
_spawn_detached() { WD_SCRIPT="$1"; shift; WD_ARGS=("$@"); }
_SESSION_HEARTBEAT_INTERVAL_SECONDS=0.1
sleep 60 & wd_parent=$!
start_session_watchdog container-old wd-sess "$wd_parent" old test-user
heartbeat="$TEST_ROOT/config/.generations/old/wd-sess.hb"
[[ -f "$heartbeat" ]]
initial_mtime=$(heartbeat_mtime "$heartbeat")
bash -c "$WD_SCRIPT" sh "${WD_ARGS[@]}" >/dev/null 2>&1 & watchdog_runner=$!
sleep 1.1
refreshed_mtime=$(heartbeat_mtime "$heartbeat")
((refreshed_mtime > initial_mtime))
before_clean_exit=$(down_count)
kill "$wd_parent" 2>/dev/null || true
wait_bounded 15 "$wd_parent" 2>/dev/null || true
wait_bounded 15 "$watchdog_runner"
[[ ! -f "$heartbeat" ]]
assert_eq "$(down_count)" "$((before_clean_exit + 1))"
assert_eq "$(tail -n 1 "$MOCK_DOWN_CALLS")" harness-docker-gold

# A concurrent cleanup can prune the per-generation directory in the window
# between the heartbeat's mkdir and its touch: the directory is empty there,
# so the rmdir succeeds and the touch fails with ENOENT. That happens when one
# session ends while another starts in the same generation. Simulate exactly
# one such removal at the touch and require the heartbeat anyway.
touch_real=$(type -P touch)
cat > "$TEST_ROOT/mock-bin/touch" <<MOCK
#!$BASH
if [[ -n "\${MOCK_TOUCH_RACE:-}" && "\$*" == *"\$MOCK_TOUCH_RACE"* && ! -e "\$MOCK_TOUCH_MARKER" ]]; then
  : > "\$MOCK_TOUCH_MARKER"
  for touch_last_arg in "\$@"; do :; done
  rmdir "\$(dirname "\$touch_last_arg")" 2>/dev/null || true
  "$touch_real" "\$@" 2>/dev/null
  exit \$?
fi
exec "$touch_real" "\$@"
MOCK
chmod +x "$TEST_ROOT/mock-bin/touch"
hash -r   # the suite already resolved the real touch; pick the mock up now
race_heartbeat="$TEST_ROOT/config/.generations/race/race-sess.hb"
[[ ! -d "$(dirname "$race_heartbeat")" ]]
export MOCK_TOUCH_RACE="$race_heartbeat" MOCK_TOUCH_MARKER="$TEST_ROOT/touch-raced"
sleep 60 & wd_parent=$!
start_session_watchdog container-old race-sess "$wd_parent" race test-user || {
  echo 'start_session_watchdog failed while a cleanup pruned the generation directory' >&2
  exit 1
}
[[ -f "$race_heartbeat" ]] || { echo 'the heartbeat was not created while a cleanup pruned the generation directory' >&2; exit 1; }
[[ -f "$TEST_ROOT/touch-raced" ]] || { echo 'the simulated cleanup did not fire' >&2; exit 1; }
kill "$wd_parent" 2>/dev/null || true
wait_bounded 15 "$wd_parent" 2>/dev/null || true
unset MOCK_TOUCH_RACE MOCK_TOUCH_MARKER
rm -f "$TEST_ROOT/mock-bin/touch"
hash -r   # back to the real touch for the rest of the suite

# A generation being started is not current yet and has no session heartbeats,
# so without protection a concurrent reap composes it down mid-start. The
# builder heartbeat is a marker the reaper counts as a live session, kept
# fresh by a background child that dies with the controller.
_BUILDER_HEARTBEAT_INTERVAL_SECONDS=0.1
printf '%s\n' 'harness-docker-gstarting|container-starting' >> "$MOCK_CONTAINERS"
start_builder_heartbeat starting
builder_heartbeat="$TEST_ROOT/config/.generations/starting/builder-start.hb"
[[ -f "$builder_heartbeat" ]]
assert_eq "$(generation_session_count starting)" 1

# The refresher keeps the marker fresh on its cadence while the start runs.
initial_mtime=$(heartbeat_mtime "$builder_heartbeat")
sleep 1.2
(( $(heartbeat_mtime "$builder_heartbeat") > initial_mtime ))

# While the start is still in progress, a concurrent reap does not down the
# starting generation.
downs_before_start_reap=$(down_count)
reap_retired_generations
assert_eq "$(down_count)" "$downs_before_start_reap"
grep -q 'harness-docker-gstarting|' "$MOCK_CONTAINERS"

# After the pointer switches, the controller removes the marker and stops the
# refresher, which neither lingers nor recreates the marker.
refresher_pid=$BUILDER_HEARTBEAT_PID
stop_builder_heartbeat starting
[[ ! -f "$builder_heartbeat" ]]
wait "$refresher_pid" 2>/dev/null || true
if kill -0 "$refresher_pid" 2>/dev/null; then
  echo "builder heartbeat refresher outlived its controller" >&2; exit 1
fi
sleep 0.4
[[ ! -f "$builder_heartbeat" ]]

# The refresher ends on its own when the controller it watches is gone.
mkdir -p "$TEST_ROOT/config/.generations/watched"
watched_heartbeat="$TEST_ROOT/config/.generations/watched/builder-start.hb"
touch "$watched_heartbeat"
sleep 30 & watched_parent=$!
watched_parent_start=$(ps -o lstart= -p "$watched_parent")
bash -c "$_builder_heartbeat_script" sh "$watched_parent" "$watched_parent_start" \
  "$watched_heartbeat" 0.1 >/dev/null 2>&1 </dev/null &
watched_refresher=$!
sleep 0.4
[[ -f "$watched_heartbeat" ]]
watched_mtime=$(heartbeat_mtime "$watched_heartbeat")
sleep 1.2
(( $(heartbeat_mtime "$watched_heartbeat") > watched_mtime ))
kill "$watched_parent" 2>/dev/null || true
wait_bounded 15 "$watched_parent" 2>/dev/null || true
wait_bounded 15 "$watched_refresher"

# A refresher whose parent identity cannot be resolved never refreshes at all.
orphan_heartbeat="$TEST_ROOT/config/.generations/watched/orphan.hb"
bash -c "$_builder_heartbeat_script" sh 999999 "" "$orphan_heartbeat" 0.1 \
  >/dev/null 2>&1 </dev/null &
orphan_refresher=$!
wait_bounded 15 "$orphan_refresher"
[[ ! -f "$orphan_heartbeat" ]]

# A start abandoned with a dead controller leaves the marker behind, and the
# generation becomes reapable once that marker is stale.
start_builder_heartbeat starting
abandoned_refresher=$BUILDER_HEARTBEAT_PID
sleep 0.3
kill "$abandoned_refresher" 2>/dev/null || true
wait "$abandoned_refresher" 2>/dev/null || true
touch -t 200001010000 "$builder_heartbeat"
assert_eq "$(generation_session_count starting)" 0
downs_before_abandoned_reap=$(down_count)
reap_retired_generations
assert_eq "$((downs_before_abandoned_reap + 1))" "$(down_count)"
assert_eq "$(tail -n 1 "$MOCK_DOWN_CALLS")" harness-docker-gstarting
[[ ! -d "$TEST_ROOT/config/.generations/starting" ]]

# A failed build downs its own project and stops the heartbeat, and the empty
# generation directory goes with them instead of lingering unreferenced.
start_builder_heartbeat starting
docker compose -p harness-docker-gstarting -f "$TEST_ROOT/docker-compose.yml" down >/dev/null
stop_builder_heartbeat starting
[[ ! -d "$TEST_ROOT/config/.generations/starting" ]]

echo 'blue-green generation guarantees: ok'
