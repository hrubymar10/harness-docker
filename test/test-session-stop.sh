#!/bin/bash
# A launcher that receives TERM, INT or HUP ends its session in the container
# before it exits. The mock `docker exec` runs the real session wrapper on this
# machine in its own session, as Docker does, and like Docker it never forwards
# a signal to it.
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/test/bounded-wait.sh"
TMP=$(mktemp -d); source "$ROOT/test/fixture-root.sh"; make_fixture_root
POINTER="$ROOT/config/.current-generation"
ENV_FILE="$ROOT/config/.env"
restore() {
  local pid
  for pid in $(cat "$TMP"/harness-*.pid 2>/dev/null); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap restore EXIT
mkdir -p "$TMP/bin" "$TMP/session-bin" "$TMP/pids" "$TMP/work/project"; printf 'manual\n' > "$POINTER"
ln -s "$ROOT/scripts/harness-session.sh" "$TMP/session-bin/claude-session"

cat > "$TMP/bin/docker" <<'EOF'
#!/bin/bash
[[ -z "${DOCKER_LOG:-}" ]] || printf '%s\n' "$*" >> "$DOCKER_LOG"
case "$1" in
  info|compose) ;;
  ps) echo cid-pinned ;;
  inspect)
    case "$*" in
      *State.Status*) echo running ;;
      *Config.Env*) ;;
      *com.docker.compose.project*) echo harness-docker-gmanual ;;
      *) echo "$MOUNT" ;;
    esac
    ;;
  exec)
    shift; envs=(); wdir=.
    while (($#)); do
      case "$1" in
        -i|-t) shift ;;
        # Like Docker, a bare name takes its value from the client's environment.
        -e) if [[ "$2" == *=* ]]; then envs+=("$2"); elif [[ -n "${!2+x}" ]]; then envs+=("$2=${!2}"); fi; shift 2 ;;
        -u) shift 2 ;;
        -w) wdir=$2; shift 2 ;;
        *) break ;;
      esac
    done
    shift
    # A failing stop exec: the container cannot be reached to end the session.
    [[ "${MOCK_FAIL_STOP:-}" != 1 || "$*" != *.cancelled* ]] || exit 1
    if [[ "$1" == *-session ]]; then
      if command -v setsid >/dev/null 2>&1; then lead=(setsid)
      else lead=(python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])'); fi
      # Docker starts the session even when its client is killed during the start.
      # The session starts from its own environment, not the client's, as in a container.
      base=(PATH="$PATH")
      for name in HARNESS_PID_FILE IGNORE_TERM HELPER_DONE TOOL_PID_FILE; do
        [[ -z "${!name+x}" ]] || base+=("$name=${!name}")
      done
      (sleep "${SESSION_START_DELAY:-0}"; cd "$wdir"; exec env -i "${base[@]}" "${envs[@]}" "${lead[@]}" "$SESSION_BIN/$1" "${@:2}") <&0 &
      session=$!
      # Bash reports a killed job on stderr; the session's own stderr is kept.
      exec 2>/dev/null
      (sleep 15; kill -KILL "$session" 2>/dev/null || true) 4>&- 6>&- & timeout_pid=$!
      wait "$session"
      status=$?
      kill "$timeout_pid" 2>/dev/null || true
      wait "$timeout_pid" 2>/dev/null || true
      exit "$status"
    fi
    [[ "${MOCK_EXEC_FAIL:-}" != 1 ]] || exit 1
    # The container's wrapper from before command runs does not mention the variable.
    [[ "${MOCK_OLD_WRAPPER:-}" != 1 || "$*" != *'grep -q HARNESS_DOCKER_RUN_COMMAND'* ]] || exit 1
    exec env "${envs[@]}" "$@"
    ;;
  *) exit 2 ;;
esac
EOF
# The harness echoes its input until EOF. With IGNORE_TERM=1 it outlives TERM.
# With HELPER_DONE set it starts a helper that needs half a second to finish on
# TERM and then creates that file.
cat > "$TMP/bin/claude" <<'EOF'
#!/bin/bash
[[ "${1:-}" == daemon ]] && exit 0
[[ "${IGNORE_TERM:-0}" == 1 ]] && trap '' TERM
if [[ -n "${HELPER_DONE:-}" ]]; then
  bash -c 'trap "sleep 0.5; : > \"$1\"; exit 0" TERM; while :; do sleep 0.1; done' sh "$HELPER_DONE" &
fi
echo $$ > "$HARNESS_PID_FILE"
# "tool" starts a long-running child, as a tool call would; "endtool" ends it.
while IFS= read -r line; do
  case "$line" in
    tool) sleep 3002 & echo $! > "$TOOL_PID_FILE" ;;
    endtool) kill "$(cat "$TOOL_PID_FILE")" ;;
  esac
  echo "got $line"
done
EOF
chmod +x "$TMP/bin/docker" "$TMP/bin/claude"
export PATH="$TMP/bin:$TMP/session-bin:$PATH" MOUNT="$TMP/work" SESSION_BIN="$TMP/session-bin" HARNESS_DOCKER_SKIP_UPDATE_CHECK=1 \
  HARNESS_DOCKER_USER=tester HARNESS_DOCKER_SESSION_PID_DIR="$TMP/pids" HARNESS_DOCKER_SESSION_DEBUG_LOG="$TMP/debug.log"
unset SSH_AUTH_SOCK

# A zombie counts as gone: it runs nothing and only waits for its parent.
running() { local state; state=$(ps -o stat= -p "$1" 2>/dev/null) || return 1; [[ -n "$state" && "$state" != Z* ]]; }
wait_for() { local i; for ((i = 0; i < 100; i++)); do eval "$1" && return 0; sleep 0.1; done; echo "timed out waiting for: $1" >&2; return 1; }
session_pidfile() { set -- "$TMP"/pids/claude-session-*.pid; [[ -f "$1" ]] && printf '%s' "$1"; }

# Stdin EOF still ends a session normally, with the harness's output and status.
export HARNESS_PID_FILE="$TMP/harness-eof.pid"
out=$(cd "$TMP/work/project"; printf 'hello\n' | "$ROOT/bin/claude-docker")
[[ "$out" == 'got hello' ]]
[[ -z "$(session_pidfile)" ]]

for signal in TERM INT HUP; do
  for ignore_term in 0 1; do
    export HARNESS_PID_FILE="$TMP/harness-$signal-$ignore_term.pid" IGNORE_TERM="$ignore_term"
    rm -f "$TMP/in"; mkfifo "$TMP/in"; exec 4<>"$TMP/in"
    # Job control keeps INT deliverable: a plain background job starts with INT ignored.
    set -m
    (cd "$TMP/work/project"; exec "$ROOT/bin/claude-docker" < "$TMP/in" > "$TMP/out") &
    launcher=$!
    set +m
    wait_for '[[ -s "$HARNESS_PID_FILE" && -n "$(session_pidfile)" ]]'
    harness=$(cat "$HARNESS_PID_FILE"); wrapper=$(cat "$(session_pidfile)")
    running "$harness"; running "$wrapper"
    start=$SECONDS
    kill -"$signal" "$launcher"
    status=0; wait_bounded 15 "$launcher" || status=$?
    # The launcher exits only after the session is gone, well before the watchdog's next heartbeat.
    [[ "$status" == $((128 + $(kill -l "$signal"))) ]] || { echo "$signal: launcher exited $status" >&2; exit 1; }
    if running "$harness" || running "$wrapper"; then echo "$signal: session outlived the launcher" >&2; exit 1; fi
    [[ -z "$(session_pidfile)" ]]
    ((SECONDS - start <= 6)) || { echo "$signal: stopping took $((SECONDS - start)) s" >&2; exit 1; }
    exec 4>&-
  done
done
grep -q 'stop_session_now .* result=stopped' "$TMP/debug.log"

# A signal that arrives while the session is still starting cancels it, however
# long the start takes: the session exits before it starts the harness.
export HARNESS_PID_FILE="$TMP/harness-starting.pid" IGNORE_TERM=0 SESSION_START_DELAY=3
: > "$TMP/debug.log"
rm -f "$TMP/in"; mkfifo "$TMP/in"; exec 4<>"$TMP/in"
(cd "$TMP/work/project"; exec "$ROOT/bin/claude-docker" < "$TMP/in" > "$TMP/out") &
launcher=$!
wait_for 'grep -q start_watchdog "$TMP/debug.log"'
kill -TERM "$launcher"
status=0; wait_bounded 15 "$launcher" || status=$?
[[ "$status" == 143 ]]
grep -q 'stop_session_now .* result=cancelled_before_start' "$TMP/debug.log"
# Let the session come up after the launcher has exited.
sleep 3.5
[[ ! -e "$HARNESS_PID_FILE" ]] || { echo "a starting session ran its harness after the launcher exited" >&2; exit 1; }
[[ -z "$(session_pidfile)" ]]
set -- "$TMP"/pids/*.cancelled; [[ ! -e "$1" ]] || { echo "the cancel marker was left behind" >&2; exit 1; }
exec 4>&-
unset SESSION_START_DELAY

# Other processes of the session get their own time to finish on TERM, even
# when the harness exits at once.
export HARNESS_PID_FILE="$TMP/harness-helper.pid" HELPER_DONE="$TMP/helper-done"
rm -f "$TMP/in"; mkfifo "$TMP/in"; exec 4<>"$TMP/in"
set -m
(cd "$TMP/work/project"; exec "$ROOT/bin/claude-docker" < "$TMP/in" > "$TMP/out") &
launcher=$!
set +m
wait_for '[[ -s "$HARNESS_PID_FILE" && -n "$(session_pidfile)" ]]'
kill -TERM "$launcher"
status=0; wait_bounded 15 "$launcher" || status=$?
[[ "$status" == 143 ]]
[[ -e "$HELPER_DONE" ]] || { echo "a helper of the session was killed before it finished" >&2; exit 1; }
exec 4>&-
unset HELPER_DONE

# A command run starts no harness: it streams stdout and stderr, reads no input,
# passes its exit status through, and gets only the session variables, whatever
# the caller or config/.env lists for forwarding. The launcher never touches the marker.
export DOCKER_LOG="$TMP/docker.log" HARNESS_PID_FILE="$TMP/harness-command.pid"
project="$TMP/work/project"; mkdir -p "$project/sub"
printf 'HARNESS_DOCKER_FORWARD_ENV=FWD_SECRET\nCLAUDE_LAUNCH_FLAGS=--bogus\n' > "$ENV_FILE"
: > "$DOCKER_LOG"; rm -f "$TMP/err"
status=0
out=$(cd "$project"; SUPERVISOR_AGENT_KEY=agent-key-value FWD_SECRET=fwd-value HARNESS_DOCKER_FORWARD_ENV=FWD_SECRET \
  HARNESS_DOCKER_RUN_COMMAND='echo out-line; echo err-line >&2; echo "input=$(cat | wc -c | tr -d "[:space:]")"; env | grep -E "^(SUPERVISOR_AGENT_KEY|FWD_SECRET|HARNESS_DOCKER_RUN_COMMAND)=" ; pwd; exit 7' \
  HARNESS_DOCKER_CWD=sub HARNESS_DOCKER_EXIT_MARKER="$project/.marker" \
  "$ROOT/bin/claude-docker" --version 2>"$TMP/err" <<< 'typed input') || status=$?
rm -f "$ENV_FILE"
[[ "$status" == 7 ]] || { echo "command exited $status, not 7" >&2; exit 1; }
# BSD wc pads its count, so the command strips it; mktemp directories may sit behind a symlink
# (macOS /var is /private/var) and pwd inside the command reports the physical path.
[[ "$out" == $'out-line\ninput=0\n'"$(cd "$project/sub" && pwd -P)" ]] || { echo "unexpected command output: $out" >&2; exit 1; }
[[ "$(cat "$TMP/err")" == err-line ]]
[[ ! -e "$project/.marker" && ! -e "$HARNESS_PID_FILE" ]]
[[ -z "$(session_pidfile)" ]]
grep -q -- "-e HARNESS_DOCKER_RUN_COMMAND " "$DOCKER_LOG"
grep -q -- "-w $project/sub " "$DOCKER_LOG"
for unwanted in 'echo out-line' agent-key-value fwd-value FWD_SECRET SUPERVISOR_AGENT_KEY --bogus ' -t ' ' -i '; do
  if grep -q -e "$unwanted" "$DOCKER_LOG"; then echo "docker saw '$unwanted' for a command" >&2; exit 1; fi
done
# A command killed by a signal reports 128 plus its number; an empty directory means the checkout.
status=0
(cd "$project"; HARNESS_DOCKER_RUN_COMMAND='kill -9 $$' HARNESS_DOCKER_CWD='' "$ROOT/bin/claude-docker") || status=$?
[[ "$status" == 137 ]] || { echo "killed command exited $status, not 137" >&2; exit 1; }

# A working directory or marker that is not allowed is refused before Docker is involved.
refuse() {
  : > "$DOCKER_LOG"; local status=0
  (cd "$project"; env HARNESS_DOCKER_RUN_COMMAND='echo hi' "$@" "$ROOT/bin/claude-docker" >/dev/null 2>"$TMP/err") || status=$?
  [[ "$status" != 0 && -s "$TMP/err" && ! -s "$DOCKER_LOG" ]] || { echo "not refused: $*" >&2; exit 1; }
}
refuse HARNESS_DOCKER_CWD=/etc
refuse HARNESS_DOCKER_CWD=../other
refuse HARNESS_DOCKER_CWD=sub/../../other
refuse HARNESS_DOCKER_CWD=sub/..
refuse HARNESS_DOCKER_CWD=missing
refuse HARNESS_DOCKER_EXIT_MARKER=relative/marker
refuse HARNESS_DOCKER_EXIT_MARKER=/etc/marker
refuse HARNESS_DOCKER_EXIT_MARKER="$project/../marker"
refuse HARNESS_DOCKER_EXIT_MARKER="$project/sub/../../marker"
refuse HARNESS_DOCKER_EXIT_MARKER="$project"
refuse HARNESS_DOCKER_RUN_COMMAND=

# A container whose session wrapper predates command runs would start the
# harness instead, so the launcher refuses with 126 before it starts a session.
: > "$DOCKER_LOG"; status=0
(cd "$project"; MOCK_OLD_WRAPPER=1 HARNESS_DOCKER_RUN_COMMAND='echo hi' "$ROOT/bin/claude-docker" >/dev/null 2>"$TMP/err") || status=$?
[[ "$status" == 126 ]] && grep -q 'rebuild' "$TMP/err" || { echo "old wrapper: exit $status: $(cat "$TMP/err")" >&2; exit 1; }
if grep -q -- '-e HARNESS_DOCKER_RUN_COMMAND' "$DOCKER_LOG"; then echo "a session was started" >&2; exit 1; fi

# TERM ends a command in the container and the launcher exits 143, quickly even
# when the command ignores TERM. When the stop cannot be confirmed, it exits 125.
for variant in plain ignore-term unconfirmed; do
  export HARNESS_PID_FILE="$TMP/harness-command-$variant.pid"; kill_marker="$TMP/ended-$variant"
  case "$variant" in
    plain) command='sleep 3001' ;;
    ignore-term) command='trap "" TERM HUP; while :; do sleep 1; done' ;;
    unconfirmed) command='sleep 3001' ;;
  esac
  [[ "$variant" != unconfirmed ]] || export MOCK_FAIL_STOP=1
  set -m
  (cd "$project"; exec env HARNESS_DOCKER_RUN_COMMAND="$command" "$ROOT/bin/claude-docker" >/dev/null 2>&1) &
  launcher=$!
  set +m
  wait_for '[[ -n "$(session_pidfile)" ]]'
  wrapper=$(cat "$(session_pidfile)")
  sleep 0.5
  start=$SECONDS
  kill -TERM "$launcher"
  status=0; wait_bounded 15 "$launcher" || status=$?
  elapsed=$((SECONDS - start))
  if [[ "$variant" == unconfirmed ]]; then
    [[ "$status" == 125 ]] || { echo "unconfirmed stop: launcher exited $status, not 125" >&2; exit 1; }
    running "$wrapper" || { echo "unconfirmed stop: the session should still be running" >&2; exit 1; }
    kill -HUP "$wrapper"
    wait_for '! running "$wrapper"'
    unset MOCK_FAIL_STOP
  else
    [[ "$status" == 143 ]] || { echo "$variant: launcher exited $status, not 143" >&2; exit 1; }
    if running "$wrapper"; then echo "$variant: command outlived the launcher" >&2; exit 1; fi
    [[ -z "$(session_pidfile)" ]]
    ((elapsed < 8)) || { echo "$variant: TERM to exit took $elapsed s" >&2; exit 1; }
  fi
  if pgrep -f 'sleep 3001' >/dev/null; then echo "$variant: a command process is left" >&2; exit 1; fi
done
[[ ! -e "$HARNESS_PID_FILE" ]]

# The exec ID line is printed only when asked for, before the session starts.
for report in 0 1; do
  for mode in harness command; do
    export HARNESS_PID_FILE="$TMP/harness-report.pid"
    extra=(); [[ "$mode" == harness ]] || extra=(HARNESS_DOCKER_RUN_COMMAND=true)
    (cd "$project"; printf 'x\n' | env HARNESS_DOCKER_REPORT_EXEC_ID="$report" ${extra[@]+"${extra[@]}"} "$ROOT/bin/claude-docker" >/dev/null 2>"$TMP/err")
    if [[ "$report" == 1 ]]; then
      [[ "$(cat "$TMP/err")" =~ ^HARNESS_DOCKER_EXEC_ID=cid-pinned:[0-9]+-[0-9]+-[0-9]+$ ]] || { echo "$mode: no exec id line" >&2; exit 1; }
    else
      [[ ! -s "$TMP/err" ]] || { echo "$mode: unexpected stderr" >&2; exit 1; }
    fi
  done
done

# The probe tells whether a tool started under the harness of a session after a
# given time is still running. It reads the container and starts nothing.
if [[ -d /proc/self ]]; then
  export HARNESS_PID_FILE="$TMP/harness-probe.pid" TOOL_PID_FILE="$TMP/tool.pid" IGNORE_TERM=0
  rm -f "$TMP/in" "$TMP/err" "$TOOL_PID_FILE"; mkfifo "$TMP/in"; exec 4<>"$TMP/in"
  (cd "$project"; HARNESS_DOCKER_REPORT_EXEC_ID=1 exec "$ROOT/bin/claude-docker" < "$TMP/in" > "$TMP/out" 2> "$TMP/err" 4>&-) &
  launcher=$!
  wait_for '[[ -s "$HARNESS_PID_FILE" && -n "$(session_pidfile)" ]]'
  token=$(sed -n 's/^HARNESS_DOCKER_EXEC_ID=//p' "$TMP/err")
  probe() { HARNESS_DOCKER_PROBE="${token_override-$token}" HARNESS_DOCKER_SINCE="$1" "$ROOT/bin/claude-docker"; }
  [[ "$(probe "$(date +%s)")" == idle ]]
  echo tool >&4
  wait_for '[[ -s "$TOOL_PID_FILE" ]]'
  now=$(date +%s)
  : > "$DOCKER_LOG"
  [[ "$(probe "$now")" == busy ]]
  [[ "$(probe $((now - 3600)))" == busy ]]
  # A tool that began before the time asked about does not count.
  [[ "$(probe $((now + 10)))" == idle ]]
  # The probe is one exec into the token's container: no `docker info`, no inspect, no compose.
  [[ "$(grep -c '^exec ' "$DOCKER_LOG")" == 3 ]] && ! grep -qE '^(info|inspect|ps|compose)' "$DOCKER_LOG" \
    || { echo "the probe did more than one exec each" >&2; exit 1; }
  # A leading zero is decimal, not octal.
  [[ "$(probe "0$now")" == busy && "$(probe "00$((now + 10))")" == idle ]]
  echo endtool >&4
  wait_for '! running "$(cat "$TOOL_PID_FILE")"'
  [[ "$(probe "$(date +%s)")" == idle ]]
  # Tokens that name nothing, or nothing valid, fail without an answer.
  for token_override in '' cid-pinned:1-2-3 garbage 'cid pinned:1-2-3' 'cid-pinned:../x'; do
    status=0; answer=$(probe "$(date +%s)" 2>"$TMP/probe-err") || status=$?
    [[ "$status" == 1 && -z "$answer" && -s "$TMP/probe-err" ]] || { echo "token '$token_override' not refused" >&2; exit 1; }
  done
  unset token_override
  status=0; answer=$(MOCK_EXEC_FAIL=1 probe "$(date +%s)" 2>/dev/null) || status=$?
  [[ "$status" == 1 && -z "$answer" ]]
  for since in '' abc -5 1.5; do
    status=0; answer=$(probe "$since" 2>/dev/null) || status=$?
    [[ "$status" == 2 && -z "$answer" ]] || { echo "SINCE '$since' gave status $status" >&2; exit 1; }
  done
  mkfifo "$TMP/in2"; exec 6<>"$TMP/in2"
  # A session that has not started yet answers starting; a cancelled one does not.
  export SESSION_START_DELAY=3 HARNESS_PID_FILE="$TMP/harness-starting2.pid"
  rm -f "$TMP/err"
  (cd "$project"; HARNESS_DOCKER_REPORT_EXEC_ID=1 exec "$ROOT/bin/claude-docker" < "$TMP/in2" > /dev/null 2> "$TMP/err" 4>&- 6>&-) &
  starting=$!
  wait_for 'grep -q EXEC_ID "$TMP/err"'
  token=$(sed -n 's/^HARNESS_DOCKER_EXEC_ID=//p' "$TMP/err")
  [[ "$(probe "$(date +%s)")" == starting ]]
  wait_for '[[ -f "$TMP/pids/claude-session-${token#*:}.pid" ]]'
  [[ "$(probe "$(date +%s)")" == idle ]]
  exec 6>&-
  wait_bounded 15 "$starting"
  unset SESSION_START_DELAY
  # An ended session's token fails instead of reporting idle.
  exec 4>&-
  wait_bounded 15 "$launcher"
  status=0; answer=$(probe "$(date +%s)" 2>/dev/null) || status=$?
  [[ "$status" == 1 && -z "$answer" ]]
fi

# The probe tells a supervisor that this launcher stops its session on a signal.
HARNESS_DOCKER_PRINT_FEATURES=1 "$ROOT/bin/codex-docker" --version | grep -qx stop_on_signal
for feature in run_command turn_activity; do
  HARNESS_DOCKER_PRINT_FEATURES=1 "$ROOT/bin/codex-docker" --version | grep -qx "$feature"
done
echo "session stop tests passed"
