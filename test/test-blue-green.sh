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
touch "$TEST_ROOT/down-args" "$TEST_ROOT/images" "$TEST_ROOT/rmi-calls"

cat > "$TEST_ROOT/mock-bin/docker" <<'MOCK'
#!/bin/bash
set -euo pipefail
case "$1" in
  ps)
    project=""
    want_running=false
    for f in "$@"; do
      case "$f" in
        label=com.docker.compose.project=*) project="${f#label=com.docker.compose.project=}" ;;
        status=running) want_running=true ;;
      esac
    done
    # Every fixture row is a real Compose service container, so both the
    # service and the container-only oneoff label filters always match here.
    # A row's fourth column is its status; an empty one means running.
    if [[ -n "$project" ]]; then
      awk -F'|' -v project="$project" -v running="$want_running" \
        '$1 == project && (running == "false" || $4 == "" || $4 == "running") {print $2}' "$MOCK_CONTAINERS"
    else
      awk -F'|' '{print $1}' "$MOCK_CONTAINERS"
    fi
    ;;
  inspect)
    container="${*: -1}"
    # Every fixture container is a real Compose service container, so the
    # container-only oneoff label is always False. A fixture row's third
    # column is its image version label, its fourth the status, its fifth the
    # image ID.
    if [[ "$*" == *org.opencontainers.image.version* ]]; then
      awk -F'|' -v container="$container" '$2 == container {print $3}' "$MOCK_CONTAINERS"
    elif [[ "$*" == *'{{.Image}}'* ]]; then
      awk -F'|' -v container="$container" '$2 == container {print $5}' "$MOCK_CONTAINERS"
    elif [[ "$*" == *com.docker.compose.oneoff* ]]; then
      printf 'False\n'
    else
      awk -F'|' -v container="$container" '$2 == container {print $1}' "$MOCK_CONTAINERS"
    fi
    ;;
  image)
    if [[ "$2" == inspect && "$3" == --format ]]; then
      ref="${*: -1}"
      if [[ "$*" == *'{{len .RepoTags}}'* ]]; then
        awk -F'|' -v ref="$ref" '$2 == ref && $1 != "-" {n++} END {print n+0}' "$MOCK_IMAGES"
      else
        awk -F'|' -v ref="$ref" '$1 == ref || $2 == ref {print $2; found=1; exit} END {exit !found}' "$MOCK_IMAGES"
      fi
    else
      exit 2
    fi
    ;;
  rmi)
    echo "$2" >> "$MOCK_RMI_CALLS"
    # Like Docker: a reference that is gone (or was never there) fails.
    awk -F'|' -v ref="$2" '$1 == ref || $2 == ref {found=1; exit} END {exit !found}' "$MOCK_IMAGES" || exit 1
    [[ -z "${MOCK_RMI_FAIL:-}" || "$2" != "$MOCK_RMI_FAIL" ]] || exit 1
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
    printf '%s|%s\n' "$project" "$*" >> "$MOCK_DOWN_ARGS"
    [[ -z "${MOCK_DOWN_FAIL:-}" || "$project" != "$MOCK_DOWN_FAIL" ]] || exit 1
    # Newer Compose may remove the harness image itself during `--rmi local`,
    # because the image inherits the project label it selects by.
    if [[ "$*" == *'--rmi local'* && -n "${MOCK_DOWN_RMI_IMAGE:-}" ]]; then
      awk -F'|' -v id="$MOCK_DOWN_RMI_IMAGE" '$2 != id' "$MOCK_IMAGES" > "$MOCK_IMAGES.new"
      mv "$MOCK_IMAGES.new" "$MOCK_IMAGES"
    fi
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
export MOCK_DOWN_ARGS="$TEST_ROOT/down-args"
export MOCK_IMAGES="$TEST_ROOT/images"
export MOCK_RMI_CALLS="$TEST_ROOT/rmi-calls"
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

last_down_args() {
  tail -n 1 "$MOCK_DOWN_ARGS" | cut -d'|' -f2-
}

rmi_count() {
  wc -l < "$MOCK_RMI_CALLS" | tr -d ' '
}

last_rmi() {
  tail -n 1 "$MOCK_RMI_CALLS"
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

# Retired-image removal. The reaper reads the retired container's tag and image
# ID while it still exists (stopped containers included), runs `down --rmi
# local`, then removes the image by ID unless the current generation or :latest
# still runs that ID.
retired_fixture() {
  local retired_version="$1" retired_id="$2" current_id="$3" latest_id="$4"
  local retired_status="${5:-running}" current_version="${6:-2.0.0}" current_status="${7:-running}"
  printf '%s\n' \
    "harness-docker-gnew|container-new|$current_version|$current_status|$current_id" \
    "harness-docker-gold|container-old|$retired_version|$retired_status|$retired_id" > "$MOCK_CONTAINERS"
  # The current tag is written first. When both generations share a version the
  # tag resolves to the rebuilt (current) image and the retired image is left
  # untagged, modelled here by a "-" tag.
  printf '%s\n' \
    "harness-docker:$current_version|$current_id" \
    "harness-docker:latest|$latest_id" > "$MOCK_IMAGES"
  if [[ "$retired_version" == "$current_version" ]]; then
    printf '%s\n' "-|$retired_id" >> "$MOCK_IMAGES"
  else
    printf '%s\n' "harness-docker:$retired_version|$retired_id" >> "$MOCK_IMAGES"
  fi
  : > "$MOCK_RMI_CALLS"
  : > "$MOCK_DOWN_ARGS"
  write_current_generation new
  rm -rf "$TEST_ROOT/config/.generations/old"
}

# A retired tag distinct from the current and :latest images is removed after a
# successful down, and the reap asks Compose for its locally built images too.
retired_fixture 1.0.0 sha256:old sha256:new sha256:new
before_reap=$(down_count)
reap_retired_generations
assert_eq "$((before_reap + 1))" "$(down_count)"
assert_eq "$(last_down_args)" 'down --rmi local'
assert_eq "$(rmi_count)" 1
assert_eq "$(last_rmi)" 'harness-docker:1.0.0'

# A newer Compose may remove the harness image during `down --rmi local`. The
# reap then has nothing left to remove and must stay silent instead of warning
# about an image that is already gone.
retired_fixture 1.0.0 sha256:old sha256:new sha256:new
export MOCK_DOWN_RMI_IMAGE=sha256:old
set +e
compose_rmi_output=$(reap_retired_generations 2>&1)
compose_rmi_rc=$?
set -e
unset MOCK_DOWN_RMI_IMAGE
assert_eq "$compose_rmi_rc" 0
assert_eq "$(rmi_count)" 0
[[ -z "$compose_rmi_output" ]] || {
  echo "unexpected image warning: $compose_rmi_output" >&2
  exit 1
}

# A same-version rebuild reuses the tag but has a different image ID: the tag
# now resolves to the rebuilt image, so the old untagged image is removed by ID
# and the current image is kept.
retired_fixture 2.0.0 sha256:old sha256:current sha256:current
reap_retired_generations
assert_eq "$(rmi_count)" 1
assert_eq "$(last_rmi)" 'sha256:old'

# A retired image that still carries another tag, such as a user's, is left
# alone: removing it by ID would delete that last tag too.
retired_fixture 2.0.0 sha256:old sha256:current sha256:current
printf '%s\n' \
  'harness-docker:2.0.0|sha256:current' \
  'harness-docker:latest|sha256:current' \
  'backup:stable|sha256:old' > "$MOCK_IMAGES"
set +e
tagged_output=$(reap_retired_generations 2>&1)
tagged_rc=$?
set -e
assert_eq "$tagged_rc" 0
assert_eq "$(rmi_count)" 0
[[ -z "$tagged_output" ]] || {
  echo "unexpected warning for a still-tagged image: $tagged_output" >&2
  exit 1
}

# A stopped retired container still yields its image; the running-only lookup
# would have lost it once down removed the container.
retired_fixture 1.0.0 sha256:old sha256:new sha256:new exited
reap_retired_generations
assert_eq "$(rmi_count)" 1
assert_eq "$(last_rmi)" 'harness-docker:1.0.0'

# The current generation's image ID is kept even when its tag differs.
retired_fixture 1.0.0 sha256:new sha256:new sha256:other
reap_retired_generations
assert_eq "$(rmi_count)" 0
assert_eq "$(last_down_args)" 'down --rmi local'

# :latest is never removed.
retired_fixture latest sha256:latest sha256:new sha256:latest
reap_retired_generations
assert_eq "$(rmi_count)" 0

# A different tag for the same image as :latest is kept.
retired_fixture 1.0.0 sha256:shared sha256:new sha256:shared
reap_retired_generations
assert_eq "$(rmi_count)" 0

# An rmi failure only warns: the reap still succeeds and later generations are
# not blocked. Target the ID, as a same-version rebuild does.
retired_fixture 2.0.0 sha256:old sha256:current sha256:current
export MOCK_RMI_FAIL=sha256:old
set +e
rmi_warning=$(reap_retired_generations 2>&1)
rmi_rc=$?
set -e
unset MOCK_RMI_FAIL
assert_eq "$rmi_rc" 0
assert_eq "$(rmi_count)" 1
[[ "$rmi_warning" == *'could not remove retired harness image sha256:old'* ]] || {
  echo "missing rmi warning: $rmi_warning" >&2
  exit 1
}

# KEEP_IMAGES=yes keeps the old behavior exactly: plain down, no rmi.
retired_fixture 1.0.0 sha256:old sha256:new sha256:new
export HARNESS_DOCKER_KEEP_IMAGES=yes
reap_retired_generations
unset HARNESS_DOCKER_KEEP_IMAGES
assert_eq "$(rmi_count)" 0
assert_eq "$(last_down_args)" 'down'

# Any other value warns and is treated as no.
retired_fixture 1.0.0 sha256:old sha256:new sha256:new
export HARNESS_DOCKER_KEEP_IMAGES=bogus
set +e
keep_warning=$(reap_retired_generations 2>&1)
keep_rc=$?
set -e
unset HARNESS_DOCKER_KEEP_IMAGES
assert_eq "$keep_rc" 0
assert_eq "$(rmi_count)" 1
assert_eq "$(last_down_args)" 'down --rmi local'
[[ "$keep_warning" == *'HARNESS_DOCKER_KEEP_IMAGES must be yes or no'* ]] || {
  echo "missing keep-images warning: $keep_warning" >&2
  exit 1
}

# A failed down leaves the container and image alone and reports failure.
retired_fixture 1.0.0 sha256:old sha256:new sha256:new
export MOCK_DOWN_FAIL=harness-docker-gold
set +e
reap_retired_generations
down_failed_rc=$?
set -e
unset MOCK_DOWN_FAIL
assert_eq "$down_failed_rc" 1
assert_eq "$(rmi_count)" 0
grep -q '^harness-docker-gold|' "$MOCK_CONTAINERS"

echo 'blue-green generation guarantees: ok'
