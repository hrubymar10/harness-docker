#!/bin/bash
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_CODE_ROOT="$ROOT"
source "$ROOT/test/bounded-wait.sh"
TMP=$(mktemp -d); source "$ROOT/test/fixture-root.sh"; make_fixture_root
POINTER="$ROOT/config/.current-generation"
ENV_FILE="$ROOT/config/.env"
restore() {
  ps -eo pid=,command= 2>/dev/null | awk -v mock="$TMP/bin/socat" '$3 == mock {print $1}' | xargs kill 2>/dev/null || true
  rm -rf "$TMP"
}
trap restore EXIT
mkdir -p "$TMP/bin" "$TMP/work/project"; printf 'manual\n' > "$POINTER"
cat > "$TMP/bin/docker" <<'EOF'
#!/bin/bash
printf '%q ' "$@" >> "$LOG"; printf '\n' >> "$LOG"
case "$1" in
  info) ;;
  ps) [[ "$*" == *'service=harness'* ]] && echo cid-pinned ;;
  inspect)
    [[ -z "${MOCK_INSPECT_FAIL:-}" ]] || { echo 'Error: No such object' >&2; exit 1; }
    case "$*" in
      *State.Status*) echo "${MOCK_STATUS:-running}" ;;
      *Config.Env*)
        [[ -z "${MOCK_RELAY_PORT:-}" ]] || printf 'SSH_RELAY_HOST=host.docker.internal\nSSH_RELAY_PORT=%s\n' "$MOCK_RELAY_PORT"
        [[ -z "${MOCK_CODEX_HOME+x}" ]] || printf 'CODEX_HOME=%s\n' "$MOCK_CODEX_HOME" ;;
      *com.docker.compose.oneoff*) echo False ;;
      *com.docker.compose.project*) echo harness-docker-gmanual ;;
      *) echo "$MOUNT" ;;
    esac
    ;;
  exec)
    if [[ "$*" == *'echo "$#"'* ]]; then echo 0
    elif [[ "$*" == *-session* && "$*" != *'sh -c'* ]]; then echo harness-mock
    fi
    ;;
  compose) ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH" LOG="$TMP/log" MOUNT="$TMP/work" HARNESS_DOCKER_SKIP_UPDATE_CHECK=1 HARNESS_DOCKER_USER=tester
unset SSH_AUTH_SOCK
# shellcheck disable=SC1091
source "$ROOT/bin/lib/harness.sh"
for harness in claude codex pi vibe opencode; do
  case "$harness" in
    claude) expected_env=CLAUDE_SESSION_ID; expected_wrapper=claude-session; expected_flags='--dangerously-skip-permissions' ;;
    codex) expected_env=CODEX_SESSION_ID; expected_wrapper=codex-session; expected_flags='--dangerously-bypass-approvals-and-sandbox --no-daemon' ;;
    pi) expected_env=PI_SESSION_ID; expected_wrapper=pi-session; expected_flags='' ;;
    vibe) expected_env=VIBE_SESSION_ID; expected_wrapper=vibe-session; expected_flags='--yolo' ;;
    opencode) expected_env=OPENCODE_SESSION_ID; expected_wrapper=opencode-session; expected_flags='--auto' ;;
  esac
  : > "$LOG"
  (cd "$TMP/work/project"; "$ROOT/bin/$harness-docker" --version > "$TMP/out")
  load_harness_spec "$harness"
  [[ "$HARNESS_SESSION_ENV" == "$expected_env" && "$HARNESS_SESSION_WRAPPER" == "$expected_wrapper" ]]
  [[ "${HARNESS_LAUNCH_FLAGS[*]-}" == "$expected_flags" ]]
  [[ "${#HARNESS_STATE_DIR_ENVS[@]}" == "${#HARNESS_STATE_DIR_SUFFIXES[@]}" ]]
  if [[ "$harness" == opencode ]]; then
    [[ "${HARNESS_STATE_DIR_ENVS[*]}" == 'OPENCODE_CONFIG_DIR XDG_DATA_HOME' ]]
    [[ "${HARNESS_STATE_DIR_SUFFIXES[*]}" == ' opencode' ]]
  fi
  [[ "$(HARNESS_DOCKER_ROOT="$ROOT" bash -c 'source "$HARNESS_DOCKER_ROOT/bin/lib/harness.sh"; harness_from_launcher "$0"' "$ROOT/bin/$harness-docker")" == "$harness" ]]
  grep -q '^harness-mock$' "$TMP/out"
  grep -Eq "exec -i .*${HARNESS_SESSION_ENV}=.* -e HARNESS_DOCKER_SESSION_PID_DIR=/tmp -u tester -w .*/work/project cid-pinned ${HARNESS_SESSION_WRAPPER}" "$LOG"
  for flag in ${HARNESS_LAUNCH_FLAGS[@]+"${HARNESS_LAUNCH_FLAGS[@]}"}; do grep -Fq -- "$flag" "$LOG"; done
done

: > "$LOG"
(cd "$TMP/work/project"; CLAUDE_LAUNCH_FLAGS='--permission-mode auto --settings /etc/claude/hooks.json' "$ROOT/bin/claude-docker" --version >/dev/null)
grep -q 'cid-pinned claude-session --permission-mode auto --settings /etc/claude/hooks.json --version' "$LOG"
if grep -q -- '--dangerously-skip-permissions' "$LOG"; then exit 1; fi

# The terminal's identity crosses into the container only when the host has one.
: > "$LOG"
(cd "$TMP/work/project"; TERM_PROGRAM=iTerm.app TERM_PROGRAM_VERSION=3.7.3 LC_TERMINAL=iTerm2 LC_TERMINAL_VERSION=3.7.3 "$ROOT/bin/claude-docker" --version >/dev/null)
grep -q -- '-e TERM_PROGRAM=iTerm.app -e TERM_PROGRAM_VERSION=3.7.3 -e LC_TERMINAL=iTerm2 -e LC_TERMINAL_VERSION=3.7.3 -e ' "$LOG"
: > "$LOG"
(cd "$TMP/work/project"; env -u TERM_PROGRAM -u TERM_PROGRAM_VERSION -u LC_TERMINAL -u LC_TERMINAL_VERSION "$ROOT/bin/claude-docker" --version >/dev/null)
if grep -q -- 'TERM_PROGRAM\|LC_TERMINAL' "$LOG"; then exit 1; fi
: > "$LOG"
(cd "$TMP/work/project"; VIBE_LAUNCH_FLAGS='' "$ROOT/bin/vibe-docker" --version >/dev/null)
grep -q 'cid-pinned vibe-session --version' "$LOG"
printf 'OPENCODE_LAUNCH_FLAGS="--auto --model example/quoted"\n' > "$ENV_FILE"
: > "$LOG"
(cd "$TMP/work/project"; "$ROOT/bin/opencode-docker" --version >/dev/null)
grep -q 'cid-pinned opencode-session --auto --model example/quoted --version' "$LOG"
printf 'VIBE_LAUNCH_FLAGS=--yolo\n' > "$ENV_FILE"
: > "$LOG"
(cd "$TMP/work/project"; VIBE_LAUNCH_FLAGS='' "$ROOT/bin/vibe-docker" --version >/dev/null)
grep -q 'cid-pinned vibe-session --version' "$LOG"
if grep -q -- '--yolo' "$LOG"; then exit 1; fi
rm -f "$ENV_FILE"

# The feature probe starts nothing (the codex one only reads the container's configuration); a launcher without it would run the harness.
: > "$LOG"
(cd "$TMP/work/project"; HARNESS_DOCKER_PRINT_FEATURES=1 "$ROOT/bin/opencode-docker" --version > "$TMP/out")
[[ "$(cat "$TMP/out")" == $'forward_env\nstop_on_signal\nrun_command\nrun_command_forward_env\nturn_activity\nsession_end_report' ]]
[[ ! -s "$LOG" ]]
# Claude and Codex advertise their host-shared credential directories.
: > "$LOG"
(cd "$TMP/work/project"; HARNESS_DOCKER_PRINT_FEATURES=1 "$ROOT/bin/claude-docker" --version > "$TMP/out")
[[ "$(cat "$TMP/out")" == $'forward_env\nstop_on_signal\nrun_command\nrun_command_forward_env\nturn_activity\nsession_end_report\nclaude_home_shared' ]]
[[ ! -s "$LOG" ]]
(cd "$TMP/work/project"; MOCK_CODEX_HOME=/abs/.codex HARNESS_DOCKER_PRINT_FEATURES=1 "$ROOT/bin/codex-docker" --version > "$TMP/out" 2>"$TMP/err")
[[ "$(cat "$TMP/out")" == $'forward_env\nstop_on_signal\nrun_command\nrun_command_forward_env\nturn_activity\nsession_end_report\ncodex_home_shared\ncodex_home=/abs/.codex' ]]
[[ ! -s "$TMP/err" ]]
if grep -q '^exec ' "$LOG"; then exit 1; fi
# The codex_home line needs a running container and an absolute CODEX_HOME; otherwise the probe stays quiet and succeeds.
for case_env in 'MOCK_STATUS=exited MOCK_CODEX_HOME=/abs/.codex' 'MOCK_INSPECT_FAIL=1 MOCK_CODEX_HOME=/abs/.codex' 'MOCK_CODEX_HOME=relative/.codex' 'MOCK_CODEX_HOME=' 'MOCK_UNSET=1'; do
  : > "$LOG"
  (cd "$TMP/work/project"; env $case_env HARNESS_DOCKER_PRINT_FEATURES=1 "$ROOT/bin/codex-docker" --version > "$TMP/out" 2>"$TMP/err")
  [[ "$(cat "$TMP/out")" == $'forward_env\nstop_on_signal\nrun_command\nrun_command_forward_env\nturn_activity\nsession_end_report\ncodex_home_shared' ]]
  [[ ! -s "$TMP/err" ]]
  if grep -q '^exec ' "$LOG"; then exit 1; fi
done
# HARNESS_DOCKER_CONTAINER selects the container the same way a session does.
: > "$LOG"
(cd "$TMP/work/project"; HARNESS_DOCKER_CONTAINER=other-cid MOCK_CODEX_HOME=/abs/.codex HARNESS_DOCKER_PRINT_FEATURES=1 "$ROOT/bin/codex-docker" --version > "$TMP/out")
[[ "$(tail -n 1 "$TMP/out")" == codex_home=/abs/.codex ]]
grep -q 'inspect .*other-cid' "$LOG"
if grep -q '^exec ' "$LOG"; then exit 1; fi
: > "$LOG"
(cd "$TMP/work/project"; HARNESS_DOCKER_PRINT_FEATURES=0 "$ROOT/bin/opencode-docker" --version >/dev/null)
grep -q 'exec ' "$LOG"

# Listed host variables reach the harness by name only, and the launcher's flags can be cleared at the same time.
secret='Bearer aak_secret_value_never_in_argv'
: > "$LOG"
(cd "$TMP/work/project"; OPENCODE_DB=/mirrored/state/opencode.db OPENCODE_CONFIG_CONTENT="$secret" OPENCODE_LAUNCH_FLAGS='' \
  HARNESS_DOCKER_FORWARD_ENV='OPENCODE_DB, OPENCODE_CONFIG_CONTENT,NOT_SET_ON_THE_HOST' "$ROOT/bin/opencode-docker" run --pure >/dev/null)
grep -Eq -- ' -e OPENCODE_DB -e OPENCODE_CONFIG_CONTENT -e OPENCODE_SESSION_ID=.* cid-pinned opencode-session run --pure' "$LOG"
if grep -Eq -- 'aak_secret|/mirrored/state|NOT_SET_ON_THE_HOST|--auto' "$LOG"; then exit 1; fi
# The list can also come from config/.env, like the launch flags.
printf 'HARNESS_DOCKER_FORWARD_ENV=OPENCODE_DB\n' > "$ENV_FILE"
: > "$LOG"
(cd "$TMP/work/project"; OPENCODE_DB=/mirrored/state/opencode.db "$ROOT/bin/opencode-docker" --version >/dev/null)
grep -q -- ' -e OPENCODE_DB -e OPENCODE_SESSION_ID=' "$LOG"
rm -f "$ENV_FILE"
# Nothing is forwarded unless it is listed.
: > "$LOG"
(cd "$TMP/work/project"; OPENCODE_DB=/mirrored/state/opencode.db "$ROOT/bin/opencode-docker" --version >/dev/null)
if grep -q -- 'OPENCODE_DB' "$LOG"; then exit 1; fi
# A list that names something that is not a variable, or something the launcher or the container's start depends on, fails before Docker.
# A file in the working directory that is named like a variable proves a pattern is refused as written, not expanded into it.
: > "$TMP/work/project/GLOBBED"
for bad in 'CLAUDE_CONFIG_DIR' 'CODEX_HOME' 'BAD-NAME' '*' 'GLOB*' '?LOBBED' 'GLOBBE[D]' 'PATH' 'OPENCODE_SESSION_ID' 'HARNESS_DOCKER_USER' 'LD_PRELOAD' 'DOCKER_HOST' 'HOME' 'SSH_AUTH_SOCK' '1BAD'; do
  : > "$LOG"
  if (cd "$TMP/work/project"; GLOBBED=value HARNESS_DOCKER_FORWARD_ENV="$bad" "$ROOT/bin/opencode-docker" --version >/dev/null 2>"$TMP/err"); then echo "forwarding '$bad' was allowed" >&2; exit 1; fi
  grep -q 'HARNESS_DOCKER_FORWARD_ENV' "$TMP/err"
  [[ ! -s "$LOG" ]]
done
# State-directory variables of harnesses without a shared home stay forwardable.
: > "$LOG"
(cd "$TMP/work/project"; XDG_CONFIG_HOME=/x XDG_DATA_HOME=/y OPENCODE_CONFIG_DIR=/z HARNESS_DOCKER_FORWARD_ENV='XDG_CONFIG_HOME XDG_DATA_HOME OPENCODE_CONFIG_DIR' "$ROOT/bin/opencode-docker" --version >/dev/null)
grep -q -- ' -e XDG_CONFIG_HOME -e XDG_DATA_HOME -e OPENCODE_CONFIG_DIR -e OPENCODE_SESSION_ID=' "$LOG"
# Empty entries between separators are skipped.
: > "$LOG"
(cd "$TMP/work/project"; OPENCODE_DB=/mirrored/state/opencode.db GLOBBED=value HARNESS_DOCKER_FORWARD_ENV=',OPENCODE_DB,,GLOBBED, ' "$ROOT/bin/opencode-docker" --version >/dev/null)
grep -q -- ' -e OPENCODE_DB -e GLOBBED -e OPENCODE_SESSION_ID=' "$LOG"
# Naming the file's name outright forwards it, with a newline or a tab between names.
: > "$LOG"
(cd "$TMP/work/project"; GLOBBED=value HARNESS_DOCKER_FORWARD_ENV='GLOBBED
	OPENCODE_DB' OPENCODE_DB=/mirrored/state/opencode.db "$ROOT/bin/opencode-docker" --version >/dev/null)
grep -q -- ' -e GLOBBED -e OPENCODE_DB -e OPENCODE_SESSION_ID=' "$LOG"
rm -f "$TMP/work/project/GLOBBED"
too_many=$(printf 'V%s ' $(seq 1 65))
: > "$LOG"
if (cd "$TMP/work/project"; HARNESS_DOCKER_FORWARD_ENV="$too_many" "$ROOT/bin/opencode-docker" --version >/dev/null 2>"$TMP/err"); then exit 1; fi
grep -q 'at most 64' "$TMP/err"
[[ ! -s "$LOG" ]]

# SSH relay heal: the launcher restores the relay with the port the container
# was started with, detached from its own stdio, without duplicating a relay
# that another caller holds.
# The mock holds a per-port lock so a second listener fails like a real bind.
cat > "$TMP/bin/socat" <<'EOF'
#!/bin/bash
port="${1#TCP-LISTEN:}"; port="${port%%,*}"; lock="$SOCAT_LOCK_DIR/$port"
mkdir "$lock" 2>/dev/null || { echo 'E bind: Address already in use' >&2; exit 1; }
release() { kill "$sleeper" 2>/dev/null; rmdir "$lock" 2>/dev/null; exit 0; }
printf '%s\n' "$*" >> "$SOCAT_LOG"; sleep 60 & sleeper=$!; trap release TERM; wait "$sleeper"
EOF
cat > "$TMP/bin/lsof" <<'EOF'
#!/bin/bash
[[ "${LSOF_PORT_SERVED:-0}" == 1 ]]
EOF
chmod +x "$TMP/bin/socat" "$TMP/bin/lsof"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$TMP/agent.sock"
# Two free ports chosen per run: the relay is mocked, so no real port is bound,
# but the numbers must not depend on what else runs on this machine (a real
# relay on 19922, or another run of this test).
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
RELAY_PORT=$(free_port); RELAY_PORT2=$(free_port)
while [[ "$RELAY_PORT2" == "$RELAY_PORT" ]]; do RELAY_PORT2=$(free_port); done
export SOCAT_LOG="$TMP/socat.log" SOCAT_LOCK_DIR="$TMP/socat-locks" MOCK_RELAY_PORT=$RELAY_PORT; : > "$SOCAT_LOG"; mkdir -p "$SOCAT_LOCK_DIR"
relay_home="$TMP/relay-home"; mkdir -p "$relay_home"; PID_FILE="$relay_home/.harness-docker-ssh-relay.pid"
AGENT_SOCK="$TMP/agent.sock"
socat_lines() { wc -l < "$SOCAT_LOG" | tr -d ' '; }
wait_for() { local i; for ((i = 0; i < 300; i++)); do eval "$1" && return 0; sleep 0.1; done; echo "timed out waiting for: $1" >&2; return 1; }
launch() { (cd "$TMP/work/project"; HOME="$relay_home" SSH_AUTH_SOCK="$AGENT_SOCK" "$ROOT/bin/pi-docker" --version); }
relay_line() { printf 'TCP-LISTEN:%s,fork,reuseaddr,bind=127.0.0.1 UNIX-CONNECT:%s' "$1" "$2"; }

# Quiet launcher heals suppress non-fatal relay warnings; controller-style
# calls without --quiet retain them.
HOME="$relay_home" SSH_AUTH_SOCK="$AGENT_SOCK" bash -c '
  source "$1/bin/lib/ssh-relay.sh"
  command() { if [[ "$1" == -v && "$2" == socat ]]; then return 1; fi; builtin command "$@"; }
  start_ssh_relay --quiet
' sh "$ROOT" > "$TMP/missing-quiet.out" 2>&1
[[ ! -s "$TMP/missing-quiet.out" ]]
HOME="$relay_home" SSH_AUTH_SOCK="$AGENT_SOCK" bash -c '
  source "$1/bin/lib/ssh-relay.sh"
  command() { if [[ "$1" == -v && "$2" == socat ]]; then return 1; fi; builtin command "$@"; }
  start_ssh_relay
' sh "$ROOT" > "$TMP/missing-loud.out" 2>&1
grep -Fq 'Warning: socat not found; SSH relay disabled.' "$TMP/missing-loud.out"

printf '123\n' > "$TMP/stuck-relay.pid"
HOME="$relay_home" SSH_AUTH_SOCK="$AGENT_SOCK" SSH_RELAY_PID_FILE="$TMP/stuck-relay.pid" bash -c '
  source "$1/bin/lib/ssh-relay.sh"
  _ssh_relay_is_relay() { return 0; }
  _ssh_relay_usable() { return 1; }
  kill() { return 0; }
  _ssh_relay_wait_exit() { return 1; }
  start_ssh_relay --quiet
' sh "$ROOT" > "$TMP/stuck-quiet.out" 2>&1
[[ ! -s "$TMP/stuck-quiet.out" ]]
HOME="$relay_home" SSH_AUTH_SOCK="$AGENT_SOCK" SSH_RELAY_PID_FILE="$TMP/stuck-relay.pid" bash -c '
  source "$1/bin/lib/ssh-relay.sh"
  _ssh_relay_is_relay() { return 0; }
  _ssh_relay_usable() { return 1; }
  kill() { return 0; }
  _ssh_relay_wait_exit() { return 1; }
  start_ssh_relay
' sh "$ROOT" > "$TMP/stuck-loud.out" 2>&1
grep -Fq 'Warning: relay 123 did not stop; SSH relay not restarted.' "$TMP/stuck-loud.out"
rm -f "$TMP/stuck-relay.pid"

(cd "$TMP/work/project"; env -u SSH_AUTH_SOCK HOME="$relay_home" "$ROOT/bin/pi-docker" --version >/dev/null)
[[ ! -s "$SOCAT_LOG" && ! -f "$PID_FILE" ]]
MOCK_RELAY_PORT= launch >/dev/null
[[ ! -s "$SOCAT_LOG" && ! -f "$PID_FILE" ]]

# First heal: the piped launcher must still deliver EOF once the session ends.
( launch | cat > "$TMP/pipe.out" ) & pipe_pid=$!
wait_for '! kill -0 "$pipe_pid" 2>/dev/null' || { kill "$pipe_pid" 2>/dev/null; echo 'relay kept the launcher stdout open' >&2; exit 1; }
grep -q '^harness-mock$' "$TMP/pipe.out"
wait_for '[[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null'
wait_for '[[ "$(socat_lines)" == 1 ]]'
grep -Fxq "$(relay_line "$RELAY_PORT" "$AGENT_SOCK")" "$SOCAT_LOG"
relay_pid=$(cat "$PID_FILE")

launch >/dev/null; sleep 0.3
[[ "$(socat_lines)" == 1 && "$(cat "$PID_FILE")" == "$relay_pid" ]]

kill "$relay_pid"; wait_for '! kill -0 "$relay_pid" 2>/dev/null'
launch >/dev/null
wait_for '[[ "$(socat_lines)" == 2 ]]'
wait_for '[[ -f "$PID_FILE" ]] && [[ "$(cat "$PID_FILE")" != "$relay_pid" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null'
relay_pid=$(cat "$PID_FILE")

# The agent socket moved: the relay forwarding to the old path is replaced.
rm -f "$AGENT_SOCK"; AGENT_SOCK="$TMP/agent2.sock"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$AGENT_SOCK"
launch >/dev/null
wait_for '! kill -0 "$relay_pid" 2>/dev/null'
wait_for '[[ "$(socat_lines)" == 3 ]]'
grep -Fxq "$(relay_line "$RELAY_PORT" "$AGENT_SOCK")" "$SOCAT_LOG"
wait_for '[[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null'
relay_pid=$(cat "$PID_FILE")

# The agent crashed without unlinking its socket, then restarted at a new path.
stale_agent_sock="$AGENT_SOCK"; AGENT_SOCK="$TMP/agent3.sock"
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$AGENT_SOCK"
[[ -S "$stale_agent_sock" ]]
launch >/dev/null
wait_for '! kill -0 "$relay_pid" 2>/dev/null'
wait_for '[[ "$(socat_lines)" == 4 ]]'
grep -Fxq "$(relay_line "$RELAY_PORT" "$AGENT_SOCK")" "$SOCAT_LOG"
wait_for '[[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null'
relay_pid=$(cat "$PID_FILE")

# Launchers racing on a dead relay: only the spawn that holds the port records itself.
kill "$relay_pid"; wait_for '! kill -0 "$relay_pid" 2>/dev/null'
launch >/dev/null & first=$!; launch >/dev/null & second=$!; wait_bounded 15 "$first"; wait_bounded 15 "$second"
wait_for '[[ "$(socat_lines)" == 5 ]]'
wait_for '[[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null'
sleep 0.5; [[ "$(socat_lines)" == 5 ]]
relay_pid=$(cat "$PID_FILE")
live_relays=$(ps -eo pid=,command= | awk -v mock="$TMP/bin/socat" '$3 == mock {print $1}')
[[ "$live_relays" == "$relay_pid" ]]
if compgen -G "$PID_FILE.*" >/dev/null; then exit 1; fi

# A port served by another process is reused, quietly, and never recorded.
kill "$relay_pid"; wait_for '! kill -0 "$relay_pid" 2>/dev/null'; rm -f "$PID_FILE"
LSOF_PORT_SERVED=1 launch > "$TMP/reuse.out" 2>&1; sleep 0.3
if grep -q 'already served' "$TMP/reuse.out"; then exit 1; fi
[[ "$(socat_lines)" == 5 && ! -f "$PID_FILE" ]]

# The launcher heals on the port the container was started with.
MOCK_RELAY_PORT=$RELAY_PORT2 launch >/dev/null
wait_for '[[ "$(socat_lines)" == 6 ]]'
grep -Fxq "$(relay_line "$RELAY_PORT2" "$AGENT_SOCK")" "$SOCAT_LOG"
wait_for '[[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null'
relay_pid=$(cat "$PID_FILE")

# stop_ssh_relay stops the recorded relay only.
HOME="$relay_home" bash -c 'source "$1/bin/lib/ssh-relay.sh"; stop_ssh_relay' sh "$ROOT"
wait_for '! kill -0 "$relay_pid" 2>/dev/null'
[[ ! -f "$PID_FILE" ]]
unset SOCAT_LOG SOCAT_LOCK_DIR MOCK_RELAY_PORT

MOUNT="$TMP/elsewhere"
if (cd "$TMP/work/project"; "$ROOT/bin/codex-docker" --version > "$TMP/reject.out" 2>&1); then exit 1; fi
grep -Fq 'is not mounted' "$TMP/reject.out"
MOUNT="$TMP/work"

: > "$LOG"
(cd "$TMP/work/project"; python3 "$TEST_CODE_ROOT/test/pty-run.py" "$ROOT/bin/codex-docker" --version >/dev/null)
grep -q 'exec -i -t ' "$LOG"
grep -q 'cid-pinned codex-session' "$LOG"
echo 'shared launchers: ok'
