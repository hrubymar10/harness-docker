#!/bin/bash
# The session wrapper leads its own process group before it starts anything,
# so the TERM and the KILL of a stop reach only that session's processes. A
# non-TTY `docker exec` starts the wrapper inside the caller's shared group
# on some engines, where those group-wide signals used to reach every
# non-TTY session at once. Both layouts are exercised here with the real
# wrapper, without Docker.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/test/bounded-wait.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/harness-groups.XXXXXX")
cleanup_pids=()
restore() {
  local f pid
  for f in "$TMP"/pids/*/*-session-*.pid "$TMP"/*/harness-*.pid "$TMP"/*/tool-*.pid; do
    [[ -f "$f" ]] || continue
    pid=$(cat "$f" 2>/dev/null) || true
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    kill -KILL "$pid" 2>/dev/null || true
  done
  for pid in "${cleanup_pids[@]+"${cleanup_pids[@]}"}"; do
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap restore EXIT

# The harness echoes nothing back; it records its PID, starts a long-lived
# child on "tool" and exits on "end".
mkdir -p "$TMP/bin"
printf '#!/bin/bash\necho $$ > "$HARNESS_PID_FILE"\nwhile IFS= read -r line; do\n  case "$line" in\n    tool) sleep 3000000 & echo $! > "$TOOL_PID_FILE" ;;\n    end) exit 0 ;;\n  esac\ndone\n' > "$TMP/bin/claude"
chmod +x "$TMP/bin/claude"
# The mock harness must shadow any real one on the machine's PATH.
export PATH="$TMP/bin:$PATH"

# macOS ships no setsid(1); python3 re-creates what setsid does, the way the
# other session suites lead their fixtures.
if command -v setsid >/dev/null 2>&1; then lead=(setsid)
else lead=(python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])'); fi

# A zombie counts as gone: it runs nothing and only waits for its parent.
running() { local state; state=$(ps -o stat= -p "$1" 2>/dev/null) || return 1; [[ -n "$state" && "$state" != Z* ]]; }
wait_for() { local i; for ((i = 0; i < 100; i++)); do eval "$1" && return 0; sleep 0.1; done; echo "timed out waiting for: $1" >&2; return 1; }

# Two sessions of one wrapper, driven over fifos. mode=shared starts both in
# one process group that neither leads (the non-TTY layout on the engines
# concerned); mode=tty starts each as its own group leader (the TTY layout).
# expect_isolation=yes asserts that a plain HUP to the first wrapper ends
# only the first session; no asserts that the second session and the shared
# group's leader die with it (the layout the fix does away with).
scenario() {
  local name=$1 wrapper=$2 dir=$3 mode=$4 expect_isolation=$5
  local id_a="a-$$-$RANDOM" id_b="b-$$-$RANDOM"
  mkdir -p "$dir/pids" "$dir/session-bin"
  ln -s "$wrapper" "$dir/session-bin/claude-session"
  cat > "$dir/run-a" <<EOF
#!/bin/bash
exec env CLAUDE_SESSION_ID="$id_a" HARNESS_DOCKER_SESSION_PID_DIR="$dir/pids" \
  HARNESS_PID_FILE="$dir/harness-a.pid" TOOL_PID_FILE="$dir/tool-a.pid" \
  "$dir/session-bin/claude-session" < "$dir/in-a" > "$dir/out-a" 2>&1
EOF
  cat > "$dir/run-b" <<EOF
#!/bin/bash
exec env CLAUDE_SESSION_ID="$id_b" HARNESS_DOCKER_SESSION_PID_DIR="$dir/pids" \
  HARNESS_PID_FILE="$dir/harness-b.pid" TOOL_PID_FILE="$dir/tool-b.pid" \
  "$dir/session-bin/claude-session" < "$dir/in-b" > "$dir/out-b" 2>&1
EOF
  chmod +x "$dir/run-a" "$dir/run-b"
  rm -f "$dir/in-a" "$dir/in-b"; mkfifo "$dir/in-a" "$dir/in-b"
  # Open both fifos read-write before anything starts: the open cannot block
  # on a partner, the sessions' read opens succeed at once, and the write
  # side stays with this shell until it closes the fds, so a session's
  # harness cannot see a spurious EOF while it starts.
  exec 6<>"$dir/in-a" 7<>"$dir/in-b"
  local leaders=()
  if [[ "$mode" == shared ]]; then
    RUN_A="$dir/run-a" RUN_B="$dir/run-b" "${lead[@]}" bash -c '"$RUN_A" & "$RUN_B" & wait' 2>/dev/null &
    leaders+=($!)
  else
    "${lead[@]}" bash "$dir/run-a" 2>/dev/null &
    leaders+=($!)
    "${lead[@]}" bash "$dir/run-b" 2>/dev/null &
    leaders+=($!)
  fi
  cleanup_pids+=("${leaders[@]}")
  wait_for "[[ -s '$dir/pids/claude-session-$id_a.pid' && -s '$dir/pids/claude-session-$id_b.pid' && -s '$dir/harness-a.pid' && -s '$dir/harness-b.pid' ]]" \
    || { echo "$name: the sessions did not start" >&2; exit 1; }
  local wrapper_a wrapper_b harness_a harness_b tool_a tool_b
  wrapper_a=$(cat "$dir/pids/claude-session-$id_a.pid")
  wrapper_b=$(cat "$dir/pids/claude-session-$id_b.pid")
  harness_a=$(cat "$dir/harness-a.pid")
  harness_b=$(cat "$dir/harness-b.pid")
  running "$wrapper_a" && running "$wrapper_b" && running "$harness_a" && running "$harness_b" \
    || { echo "$name: a session process is not running" >&2; exit 1; }
  printf 'tool\n' >&6
  wait_for "[[ -s '$dir/tool-a.pid' ]]" || { echo "$name: the first session started no child" >&2; exit 1; }
  printf 'tool\n' >&7
  wait_for "[[ -s '$dir/tool-b.pid' ]]" || { echo "$name: the second session started no child" >&2; exit 1; }
  tool_a=$(cat "$dir/tool-a.pid")
  tool_b=$(cat "$dir/tool-b.pid")
  running "$tool_a" && running "$tool_b" || { echo "$name: a session child is not running" >&2; exit 1; }
  kill -HUP "$wrapper_a"
  wait_for "[[ ! -e '$dir/pids/claude-session-$id_a.pid' ]]" \
    || { echo "$name: the HUP'd wrapper left its pidfile" >&2; exit 1; }
  wait_for '! running "$wrapper_a"' || { echo "$name: the HUP'd wrapper stayed alive" >&2; exit 1; }
  wait_for '! running "$harness_a"' || { echo "$name: the HUP'd session's harness stayed alive" >&2; exit 1; }
  wait_for '! running "$tool_a"' || { echo "$name: the HUP'd session's child stayed alive" >&2; exit 1; }
  if [[ "$expect_isolation" == yes ]]; then
    running "$wrapper_b" || { echo "$name: the other wrapper died with the stopped session" >&2; exit 1; }
    running "$harness_b" || { echo "$name: the other harness died with the stopped session" >&2; exit 1; }
    running "$tool_b" || { echo "$name: the other session's child died with the stopped session" >&2; exit 1; }
    if [[ "$mode" == shared ]]; then
      running "${leaders[0]}" || { echo "$name: the shared group's leader died with the stopped session" >&2; exit 1; }
    fi
  else
    wait_for '! running "$wrapper_b"' || { echo "$name: the old wrapper left the other session alive" >&2; exit 1; }
    wait_for '! running "$harness_b"' || { echo "$name: the old wrapper left the other harness alive" >&2; exit 1; }
    wait_for '! running "${leaders[0]}"' || { echo "$name: the old wrapper left the shared group's leader alive" >&2; exit 1; }
  fi
  if [[ "$expect_isolation" == yes ]]; then
    # The surviving session still ends cleanly on its own.
    printf 'end\n' >&7
    wait_for "[[ ! -e '$dir/pids/claude-session-$id_b.pid' ]]" \
      || { echo "$name: the other wrapper left its pidfile" >&2; exit 1; }
    wait_for '! running "$wrapper_b"' || { echo "$name: the other wrapper stayed alive" >&2; exit 1; }
    wait_for '! running "$harness_b"' || { echo "$name: the other harness stayed alive" >&2; exit 1; }
  fi
  exec 6>&- 7>&-
  # Reap the leaders within bounds; a stopped wrapper exits with the harness
  # status or 137 (its own group KILL), so only the reaping matters here.
  local l
  for l in "${leaders[@]}"; do
    wait_bounded 15 "$l" 2>/dev/null || true
  done
}

printf '[%3ss] Each wrapper leads its own group when started inside a shared one\n' "$SECONDS"
# A wrapper stopped by its own group KILL makes bash report the job as Killed
# on this suite's stderr; drop that notice, keep every real message.
scenario "shared group" "$ROOT/scripts/harness-session.sh" "$TMP/shared" shared yes 2> >(grep -v 'Killed' >&2)

printf '[%3ss] A wrapper that already leads its group runs on unchanged\n' "$SECONDS"
scenario "own groups" "$ROOT/scripts/harness-session.sh" "$TMP/tty" tty yes 2> >(grep -v 'Killed' >&2)

echo "session process groups: ok"
