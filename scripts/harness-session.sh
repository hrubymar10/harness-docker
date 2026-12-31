#!/bin/sh
# Wrapper that keeps a supervising shell alive around a coding-agent harness
# so host-side cleanup can always deliver SIGHUP to a process group owned
# inside the container, including non-TTY callers such as automation/IDE wrappers.

SESSION_COMMAND=$(basename "$0")
HARNESS=${SESSION_COMMAND%-session}

case "$HARNESS" in
    claude|codex|pi|vibe|opencode|agy) ;;
    *)
        echo "Unsupported session command: $SESSION_COMMAND" >&2
        exit 64
        ;;
esac

# The entrypoint's rustup seed-failure fallback (RUSTUP_HOME=/usr/local/rustup)
# reaches only the entrypoint process. Sessions start through docker exec with
# the container's configured environment, where the compose value still names
# the home the seed could not write, so cargo and rustc would fail. A failed
# seed leaves the fallback home named in the marker below, and every session
# re-applies it. HARNESS_DOCKER_RUSTUP_FALLBACK_FILE names the marker for
# tests; the image path is fixed otherwise.
_rustup_fallback=${HARNESS_DOCKER_RUSTUP_FALLBACK_FILE:-/run/harness-docker/rustup-fallback-home}
if [ -r "$_rustup_fallback" ]; then
    _rustup_fallback_home=$(cat "$_rustup_fallback" 2>/dev/null) || _rustup_fallback_home=""
    if [ -n "$_rustup_fallback_home" ]; then
        RUSTUP_HOME=$_rustup_fallback_home
        export RUSTUP_HOME
    fi
fi
unset _rustup_fallback _rustup_fallback_home

# The cleanup trap below signals this shell's whole process group. A TTY
# `docker exec` starts the wrapper as its own process-group leader, but on
# some engines a non-TTY exec leaves it in the caller's shared group, where
# `kill 0` would reach every non-TTY session at once. Re-exec through setsid
# then, so this wrapper leads its own group before anything else is set up.
# setsid does not fork when the caller leads no group, so the PID, the
# pidfile and the signals of a launcher that stops the session stay the
# same; a wrapper that already leads its group (the TTY layout, and engines
# that make non-TTY execs leaders) runs on unchanged. The marker guards
# against a second re-exec and is unset again, so no harness sees it.
REGROUPED=${HARNESS_SESSION_REGROUPED:-}
unset HARNESS_SESSION_REGROUPED
PGRP=""
if [ -r "/proc/$$/stat" ]; then
    # The command name can contain spaces and parentheses, so keep the
    # fields after its last ")" (state, ppid, pgrp, ...); they are numeric,
    # so the group is the third of them.
    STAT_LINE=$(cat "/proc/$$/stat" 2>/dev/null) || STAT_LINE=""
    STAT_REST=${STAT_LINE##*) }
    STAT_REST=${STAT_REST#* }
    STAT_REST=${STAT_REST#* }
    PGRP=${STAT_REST%% *}
fi
case "$PGRP" in
    ''|*[!0-9]*)
        # No /proc (a test on a macOS host): ask ps. The image always has
        # /proc, so its busybox ps is never asked for the column.
        PGRP=$(ps -o pgid= -p $$ 2>/dev/null | tr -d '[:space:]')
        ;;
esac
case "$PGRP" in
    ''|*[!0-9]*)
        echo "harness-session: cannot determine the process group of $$" >&2
        exit 70
        ;;
    "$$") ;;
    *)
        if [ -n "$REGROUPED" ]; then
            echo "harness-session: still not a process-group leader after setsid" >&2
            exit 70
        fi
        if command -v setsid >/dev/null 2>&1; then
            export HARNESS_SESSION_REGROUPED=1
            exec setsid "$0" "$@"
        elif command -v python3 >/dev/null 2>&1; then
            # macOS ships no setsid(1); os.setsid() cannot fail here, because
            # a wrapper that led a group took the "$$" branch above.
            export HARNESS_SESSION_REGROUPED=1
            exec python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$0" "$@"
        fi
        # Without either, run on in the caller's group: one session still
        # ends as before, but a stop may reach the other non-TTY sessions.
        echo "harness-session: no setsid; sharing the caller's process group" >&2
        ;;
esac

# `docker exec` starts processes with umask 000, unlike the container's own
# init (022), so without this every file a session writes into the mounted
# host directories is group- and world-writable, and tools that check
# permissions refuse it.
umask 022

SESSION_VAR=$(printf '%s_SESSION_ID' "$HARNESS" | tr '[:lower:]' '[:upper:]')
eval "SESSION_ID=\${$SESSION_VAR:-}"

PID_FILE=""
if [ -n "$SESSION_ID" ]; then
    SESSION_PID_DIR=${HARNESS_DOCKER_SESSION_PID_DIR:-/tmp}
    case "$SESSION_PID_DIR" in /*) ;; *) echo "HARNESS_DOCKER_SESSION_PID_DIR must be absolute" >&2; exit 64 ;; esac
    mkdir -p "$SESSION_PID_DIR"
    PID_FILE="$SESSION_PID_DIR/$HARNESS-session-${SESSION_ID}.pid"
    echo $$ > "$PID_FILE"
    # A launcher that was stopped before this session started leaves this
    # marker. It writes the marker before it looks for the pidfile written above,
    # so either it finds that pidfile or this check finds its marker.
    CANCEL_FILE="$SESSION_PID_DIR/$HARNESS-session-${SESSION_ID}.cancelled"
    if [ -e "$CANCEL_FILE" ]; then
        # busybox rm -f exits 1 if the launcher removed these first; the
        # cancellation is still complete.
        rm -f "$PID_FILE" "$CANCEL_FILE" 2>/dev/null || :
        exit 143
    fi
fi

HARNESS_PID=""

# True while a process other than this shell is left in its process group,
# which `docker exec` made its own. A zombie no longer runs anything. Called
# from cleanup only. The container has /proc; a host without it (a test on a
# macOS host) falls back to ps, and to the harness process alone when even
# ps cannot report process groups.
# shellcheck disable=SC2329
session_running() {
    if [ -d /proc/self ]; then
        # One awk process per tick: the shell read builtin it replaced spins
        # in busybox 1.38 ash after a caught signal (Wolfi), which stalled
        # cleanup. LC_ALL=C matches bytes, so a command name that is not
        # valid UTF-8 cannot break the ")" regex below. getline in BEGIN keeps
        # a /proc entry that exits during the scan from aborting busybox awk,
        # and close() keeps the descriptor count bounded. The command name can
        # contain spaces and parentheses, so keep the fields after its last ")".
        LC_ALL=C awk -v shell="$$" '
            BEGIN {
                if ((getline self_stat < "/proc/self/stat") > 0) {
                    split(self_stat, self_fields, " ")
                    self_pid = self_fields[1] + 0
                    close("/proc/self/stat")
                }
                found = 0
                for (i = 1; i < ARGC; i++) {
                    file = ARGV[i]
                    line = ""
                    if ((getline line < file) <= 0) {
                        close(file)
                        continue
                    }
                    close(file)
                    split(line, head, " ")
                    pid = head[1] + 0
                    if (pid == shell || pid == self_pid) continue
                    rest = line
                    sub(/^.*\) /, "", rest)
                    split(rest, fields, " ")
                    if (fields[1] != "Z" && fields[3] + 0 == shell) {
                        found = 1
                        break
                    }
                }
                exit(found ? 0 : 1)
            }
        ' /proc/[0-9]*/stat
        return $?
    fi
    # No /proc: list every process with its group and state, and wait for the
    # lister to exit before the list is judged. busybox ps (the container
    # image) is not asked for these columns because it may lack them; it
    # always has /proc, so it never reaches this branch. The lister runs as a
    # child of this shell, inside this process group: one still running would
    # report itself as a live member and make every wait here run the full
    # 2 s, so it must be gone first. If ps cannot list, only the harness is
    # checked.
    if [ -z "$PS_LIST_FILE" ]; then
        [ -n "$HARNESS_PID" ] && kill -0 "$HARNESS_PID" 2>/dev/null
        return
    fi
    ps -A -o pid=,pgid=,stat= > "$PS_LIST_FILE" 2>/dev/null &
    ps_pid=$!
    wait "$ps_pid" || {
        [ -n "$HARNESS_PID" ] && kill -0 "$HARNESS_PID" 2>/dev/null
        return
    }
    # The lister records itself; it is skipped together with this shell.
    while IFS=' ' read -r pid pgid state; do
        [ "$pid" = "$$" ] && continue
        [ "$pid" = "$ps_pid" ] && continue
        [ "$pgid" = "$$" ] || continue
        case "$state" in Z*) continue ;; esac
        return 0
    done < "$PS_LIST_FILE"
    return 1
}

# Invoked indirectly by the traps below. The session's processes get up to 2
# seconds to exit on TERM; a stopping launcher waits for this shell, so it
# should not wait longer than they need.
# shellcheck disable=SC2329
cleanup() {
    trap '' HUP TERM INT EXIT
    # The stop exec may remove the pidfile at the same time.
    [ -n "$PID_FILE" ] && rm -f "$PID_FILE" 2>/dev/null || :
    kill -TERM 0 2>/dev/null
    # File for the ps fallback of session_running, which is the only caller.
    # Without it the lister would have to run in a subshell, and a subshell
    # lives in this process group.
    PS_LIST_FILE=$(mktemp "${TMPDIR:-/tmp}/harness-session-ps.XXXXXX") 2>/dev/null || PS_LIST_FILE=""
    ticks=20
    while [ "$ticks" -gt 0 ] && session_running; do
        sleep 0.1
        ticks=$((ticks - 1))
    done
    [ -n "$PS_LIST_FILE" ] && rm -f "$PS_LIST_FILE"
    kill -KILL 0 2>/dev/null
}

trap cleanup HUP TERM INT EXIT

# Duplicate stdin before backgrounding so non-interactive callers keep a live
# input stream while this shell remains resident for signal handling.
exec 3<&0
# A caller's per-session directory (HARNESS_DOCKER_PATH_PREPEND, already
# checked by the launcher) goes first on PATH for the harness or command, which
# starts below with the prefixed PATH in its own environment only. This shell's
# PATH stays as it is, so the helpers of the cleanup trap (sleep, mktemp, ps)
# never resolve through the caller's directory, and the programs started below
# are resolved to absolute paths before the prefix applies, so a file of the
# same name in that directory cannot replace them. The variable stays
# exported: login shells that the harness starts reset PATH, and
# scripts/profile-path.sh puts the directory back.
CHILD_PATH=$PATH
if [ -n "${HARNESS_DOCKER_PATH_PREPEND:-}" ]; then
    CHILD_PATH="$HARNESS_DOCKER_PATH_PREPEND:$PATH"
fi
HARNESS_BIN=$(command -v "$HARNESS" 2>/dev/null) || HARNESS_BIN=$HARNESS
# A harness installed at a fixed absolute image path (the Antigravity CLI) is
# named by absolute path in HARNESS_BINARY so a user-writable PATH directory
# cannot shadow it with a self-installed update. A wrapper on an image from
# before this never sees the variable, so no version negotiation is needed.
# The variable is unset after it is read, so a command run started instead of
# the harness does not see it (docs/security.md).
case "${HARNESS_BINARY:-}" in
    /*) if [ -x "$HARNESS_BINARY" ]; then HARNESS_BIN=$HARNESS_BINARY; fi ;;
esac
unset HARNESS_BINARY
# A harness whose entry is a script for a fixed interpreter (the npm-installed
# codex and pi entries run under node) is started through the interpreter named
# here, so the image's interpreter runs it and not the one the shebang's `env`
# resolves first on the session PATH: with the mise shims on PATH, a trusted
# project that pins the interpreter through mise would otherwise run the
# harness on the project's interpreter. The session PATH itself is unchanged,
# so the harness's own commands still see the project's tools, and a command
# run started instead of the harness never sees the variable. A wrapper on an
# image from before this never sees it; a named interpreter that is missing or
# not executable starts the harness as before. The interpreter also applies
# only when the resolved entry is a node script (its shebang names node): a
# shell wrapper, an ELF binary or a mise shim there must run directly, since
# node would refuse it with a SyntaxError.
HARNESS_INTERPRETER_BIN=""
case "${HARNESS_INTERPRETER:-}" in
    /*) if [ -x "$HARNESS_INTERPRETER" ]; then HARNESS_INTERPRETER_BIN=$HARNESS_INTERPRETER; fi ;;
esac
unset HARNESS_INTERPRETER
# The interpreter applies only to a node script: a shell wrapper, an ELF
# binary or a mise shim that a project or the host put where the harness name
# resolves must run directly, and node would refuse them with a SyntaxError.
# The shebang decides; a file without one (a binary) runs directly too.
if [ -n "$HARNESS_INTERPRETER_BIN" ]; then
    if head -c 2 "$HARNESS_BIN" 2>/dev/null | grep -q '#!'; then
        case "$(head -n 1 "$HARNESS_BIN" 2>/dev/null)" in
            *node*) ;;
            *) HARNESS_INTERPRETER_BIN="" ;;
        esac
    else
        HARNESS_INTERPRETER_BIN=""
    fi
fi
SH_BIN=$(command -v sh 2>/dev/null) || SH_BIN="sh"
# A command run replaces the harness: the launcher names the command in
# HARNESS_DOCKER_RUN_COMMAND and nothing else starts. It is taken out of the
# environment so that the command does not inherit its own text. The wait below
# reports its status, or 128 plus the number of the signal that killed it.
if [ "${HARNESS_DOCKER_RUN_COMMAND+x}" = x ]; then
    RUN_COMMAND=$HARNESS_DOCKER_RUN_COMMAND
    unset HARNESS_DOCKER_RUN_COMMAND
    PATH=$CHILD_PATH "$SH_BIN" -c "$RUN_COMMAND" <&3 &
elif [ -n "$HARNESS_INTERPRETER_BIN" ]; then
    PATH=$CHILD_PATH "$HARNESS_INTERPRETER_BIN" "$HARNESS_BIN" "$@" <&3 &
else
    PATH=$CHILD_PATH "$HARNESS_BIN" "$@" <&3 &
fi
HARNESS_PID=$!
wait "$HARNESS_PID" 2>/dev/null
EXIT_CODE=$?

trap - HUP TERM INT EXIT
exec 3<&-
[ -n "$PID_FILE" ] && rm -f "$PID_FILE" 2>/dev/null || :
exit "$EXIT_CODE"
