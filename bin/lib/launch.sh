# shellcheck shell=bash

_LAUNCH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DOCKER_ROOT="$(cd "$_LAUNCH_LIB_DIR/../.." && pwd)"

# shellcheck source=bin/lib/harness.sh
source "$_LAUNCH_LIB_DIR/harness.sh"
# shellcheck source=bin/lib/generations.sh
source "$_LAUNCH_LIB_DIR/generations.sh"
# shellcheck source=bin/lib/ssh-relay.sh
source "$_LAUNCH_LIB_DIR/ssh-relay.sh"

_load_harness_env() {
  local env_file="$HARNESS_DOCKER_ROOT/config/.env" line key value
  [[ -f "$env_file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue
    key="${line%%=*}"
    value="${line#*=}"
    # Upper-case names and the usual lower-case proxy names only: the
    # launcher's own shell variables are lower case, and exporting one of those
    # would let this file reach them.
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    case "$key" in
      http_proxy|https_proxy|no_proxy|all_proxy|ftp_proxy) ;;
      # Only the launcher's caller may shadow commands for a session.
      HARNESS_DOCKER_PATH_PREPEND) continue ;;
      *[abcdefghijklmnopqrstuvwxyz]*)
        continue
        ;;
    esac
    if [[ "$value" == '"'*'"' ]]; then value="${value#\"}"; value="${value%\"}"
    elif [[ "$value" == "'"*"'" ]]; then value="${value#\'}"; value="${value%\'}"; fi
    [[ -n "${!key:-}" ]] || export "$key=$value"
  done < "$env_file"
}

# Claude Code inlines every <config dir>/session-env/<session id>/*.sh file into
# each shell call, and a SessionStart hook that appends to one on every start
# grows it until a call's environment passes the kernel's per-string limit
# (128 KB on Linux) and every shell call fails with E2BIG. Warn about a file
# over a threshold, from one `find` that does not read any file. It only
# warns: it never writes, renames or deletes, and it never fails the launch.
_warn_oversized_session_env() {
  local threshold="${HARNESS_DOCKER_SESSION_ENV_WARN_BYTES:-}" dir file size
  [[ "$HARNESS" == claude ]] || return 0
  [[ "$threshold" =~ ^[1-9][0-9]{0,14}$ ]] || threshold=65536
  dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/session-env"
  [[ -d "$dir" ]] || return 0
  find "$dir" -mindepth 2 -maxdepth 2 -type f -name '*.sh' -size +"${threshold}c" 2>/dev/null | while IFS= read -r file; do
    size=$(wc -c < "$file" 2>/dev/null) || continue
    printf 'Warning: %s is %s bytes (over %s): a SessionStart hook probably appends its lines on every start; clean the file or fix the hook.\n' \
      "$file" "${size//[[:space:]]/}" "$threshold" >&2
  done || true
  return 0
}

# <HARNESS>_LAUNCH_FLAGS replaces the launcher's built-in flags; an empty
# value clears them.
_apply_launch_flags_override() {
  local variable
  variable="$(printf '%s' "$HARNESS" | tr '[:lower:]' '[:upper:]')_LAUNCH_FLAGS"
  [[ -n "${!variable+x}" ]] || return 0
  read -ra HARNESS_LAUNCH_FLAGS <<< "${!variable}"
}

_launcher_script_path() {
  local path="$1" link_dir
  while [[ -L "$path" ]]; do
    link_dir="$(cd "$(dirname "$path")" && pwd)"
    path="$(readlink "$path")"
    [[ "$path" == /* ]] || path="$link_dir/$path"
  done
  printf '%s' "$path"
}

_die() {
  echo "Error: $1" >&2
  return 1
}

# The features of this launcher a supervising program can rely on. With
# HARNESS_DOCKER_PRINT_FEATURES=1 the launcher prints them, one per line, and
# exits before it starts anything: a launcher without this probe would run the
# harness instead, and prints no feature. The codex probe also reads the running
# container's configuration (see _print_codex_home), read-only.
# Features of one harness's launcher only (HARNESS_EXTRA_FEATURES in harness.sh) follow them.
HARNESS_DOCKER_FEATURES=(forward_env stop_on_signal run_command run_command_forward_env turn_activity session_end_report path_prepend)

# HARNESS_DOCKER_FORWARD_ENV lists host variables, separated by whitespace or
# commas, to hand to the harness for this one session. Only the names reach
# `docker exec`: `-e NAME` takes the value from this process's environment, so a
# value never appears in an argument list (ps shows it to every local user).
# A listed variable that is unset is skipped, and so is an empty entry. The launcher's own variables,
# the session variable, and the ones that would change how the container starts
# or finds programs cannot be forwarded. Neither can the state-directory
# variable of a harness that promises a shared home
# (harness_shared_home_env_names in harness.sh): a forwarded value would point
# the harness at a directory other than the mounted one and break that promise.
_forwarded_env_flags() {
  local raw name count=0 state_name
  local -a names state_names=()
  forward_env_flags=()
  while IFS= read -r state_name; do state_names+=("$state_name"); done < <(harness_shared_home_env_names)
  raw="${HARNESS_DOCKER_FORWARD_ENV:-}"
  # read -a splits without pathname expansion, so a `*` in the list reaches the
  # name check below as a `*` instead of turning into file names.
  IFS=$' ,\t' read -r -a names <<< "${raw//$'\n'/ }" || true
  for name in ${names[@]+"${names[@]}"}; do
    [[ -n "$name" ]] || continue
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
      _die "HARNESS_DOCKER_FORWARD_ENV: '$name' is not a variable name."
      return 1
    }
    case "$name" in
      _hd_*)
        _die "HARNESS_DOCKER_FORWARD_ENV: '$name' cannot be forwarded: the launcher keeps its own state in _hd_ variables."
        return 1
        ;;
      "$HARNESS_SESSION_ENV"|HARNESS_DOCKER_*|DOCKER_*|SSH_*|LD_*|DYLD_*|PATH|HOME|USER|LOGNAME|SHELL|IFS|ENV|BASH_ENV|TERM|TERM_PROGRAM|TERM_PROGRAM_VERSION|LC_TERMINAL|LC_TERMINAL_VERSION)
        _die "HARNESS_DOCKER_FORWARD_ENV: '$name' cannot be forwarded."
        return 1
        ;;
    esac
    for state_name in ${state_names[@]+"${state_names[@]}"}; do
      [[ "$name" != "$state_name" ]] || {
        _die "HARNESS_DOCKER_FORWARD_ENV: '$name' cannot be forwarded: it selects a state directory the container mounts."
        return 1
      }
    done
    count=$((count + 1))
    if ((count > 64)); then
      _die "HARNESS_DOCKER_FORWARD_ENV: at most 64 variables can be forwarded."
      return 1
    fi
    [[ -n "${!name+x}" ]] || continue
    forward_env_flags+=(-e "$name")
  done
}

# The caller's forward list for a command run (see docs/lifecycle.md): the
# names and values of the listed variables that are set, read before any
# launcher variable or config/.env can change them. The values come from the
# exported environment (printenv), never from a shell variable lookup, which a
# launcher variable of the same name would shadow. An upper-case name that is
# set but not exported, such as UID, counts as set, as it does in a session.
# Only names shaped like variables are kept, at most 64; _forwarded_env_flags
# refuses the rest later. The launcher's state here lives in _hd_ prefixed
# variables, and _forwarded_env_flags refuses a forwarded name with that prefix.
_hd_names=(); _hd_values=()
_snapshot_forward_env() {
  local _hd_parsed _hd_count _hd_n _hd_v
  _hd_names=(); _hd_values=()
  [[ -n "${HARNESS_DOCKER_RUN_COMMAND+x}" ]] || return 0
  _hd_parsed=()
  IFS=$' ,\t' read -r -a _hd_parsed <<< "$(printf '%s' "${HARNESS_DOCKER_FORWARD_ENV-}" | tr '\n' ' ')" || true
  _hd_count=0
  for _hd_n in ${_hd_parsed[@]+"${_hd_parsed[@]}"}; do
    [[ "$_hd_n" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_][ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0-9_]*$ ]] || continue
    _hd_count=$((_hd_count + 1))
    ((_hd_count <= 64)) || break
    # printenv ends the value with a newline; the x keeps $( ) from eating more.
    if _hd_v=$(printenv "$_hd_n" && printf x); then
      _hd_v="${_hd_v%x}"; _hd_v="${_hd_v%$'\n'}"
    elif [[ "$_hd_n" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZ_][ABCDEFGHIJKLMNOPQRSTUVWXYZ0-9_]*$ && -n "${!_hd_n+x}" ]]; then
      _hd_v="${!_hd_n}"
    else
      continue
    fi
    _hd_names+=("$_hd_n"); _hd_values+=("$_hd_v")
  done
}

# The caller's per-session PATH prefix (see docs/lifecycle.md), read from the
# launcher's own host environment before config/.env is loaded, so a config
# file cannot shadow commands for a session. It is not a forwarded variable.
_hd_path_prepend=""
_snapshot_path_prepend() {
  _hd_path_prepend="${HARNESS_DOCKER_PATH_PREPEND-}"
}

# Checks HARNESS_DOCKER_PATH_PREPEND and sets path_prepend_flags for `docker
# exec`. Unset or empty adds nothing. A set value must be an absolute path to an
# existing directory that, with `..` and symlinks resolved, is the session's
# working directory or below it; anything else is refused and nothing starts.
# Usage: _validate_path_prepend <exec_dir>
_validate_path_prepend() {
  local dir="$_hd_path_prepend" base real
  path_prepend_flags=()
  [[ -n "$dir" ]] || return 0
  [[ "$dir" == /* ]] || {
    _die "HARNESS_DOCKER_PATH_PREPEND '$dir' must be an absolute path to a directory inside the working directory."
    return 1
  }
  [[ "$dir" != *:* ]] || {
    _die "HARNESS_DOCKER_PATH_PREPEND '$dir' may not contain ':', which PATH would split into separate entries."
    return 1
  }
  [[ -d "$dir" ]] || {
    _die "HARNESS_DOCKER_PATH_PREPEND '$dir' is not an existing directory; it must be one inside the working directory."
    return 1
  }
  real=$(cd -P -- "$dir" 2>/dev/null && pwd -P) || real=""
  base=$(cd -P -- "$1" 2>/dev/null && pwd -P) || base=""
  [[ -n "$real" && -n "$base" ]] || {
    _die "HARNESS_DOCKER_PATH_PREPEND '$dir' cannot be resolved; it must be a directory inside the working directory."
    return 1
  }
  if [[ "$real" != "$base" && "$real" != "${base%/}/"* ]]; then
    _die "HARNESS_DOCKER_PATH_PREPEND '$dir' resolves to '$real', outside the working directory '$base'; it must be inside it."
    return 1
  fi
  # Rebased onto the directory the session is given (-w), not the resolved one,
  # so the container, which mounts the former, sees it. The working directory
  # itself maps to exactly $1.
  real="${1%/}${real#"$base"}"
  # The rebased value is what PATH gets, so it may not hold a ':' either (a
  # symlink named a:b inside the directory).
  [[ "$real" != *:* ]] || {
    _die "HARNESS_DOCKER_PATH_PREPEND '$dir' resolves to '$real', which contains ':' that PATH would split into separate entries."
    return 1
  }
  path_prepend_flags=(-e "HARNESS_DOCKER_PATH_PREPEND=$real")
}

# Runs in the background job that becomes `docker exec`: it hands the snapshot
# to the docker client's environment, which `-e NAME` reads, whatever shell
# variable of the same name the launcher has. A readonly variable (UID) that
# already has the value is only marked for export.
_container_exec_forwarding() {
  local _hd_i=0 _hd_n
  for _hd_n in ${_hd_names[@]+"${_hd_names[@]}"}; do
    if [[ "${!_hd_n-}" != "${_hd_values[_hd_i]}" || -z "${!_hd_n+x}" ]]; then
      export "$_hd_n=${_hd_values[_hd_i]}"
    else
      # A bare export marks an unexported or readonly variable (UID) too.
      # shellcheck disable=SC2163  # exports the variable that _hd_n names
      export "$_hd_n"
    fi
    _hd_i=$((_hd_i + 1))
  done
  _container_exec_bg "$@"
}

# Prints codex_home=<path> for the running container's CODEX_HOME, so a caller
# can check auth.json where the container reads it. Read-only: it finds the
# container a session would use (a `docker ps`, or an inspect with
# HARNESS_DOCKER_CONTAINER) and inspects it twice; no exec and no relay heal. Prints nothing, and writes nothing to stderr, unless the container is
# running and the value is an absolute path.
_print_codex_home() {
  local container_id status value
  _load_harness_env
  { container_id=$(current_agent_container_id) && [[ -n "$container_id" ]]; } 2>/dev/null || return 0
  status=$(docker inspect --format '{{.State.Status}}' "$container_id" 2>/dev/null) || return 0
  [[ "$status" == running ]] || return 0
  value=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container_id" 2>/dev/null \
    | sed -n 's/^CODEX_HOME=//p' | tail -n 1) || return 0
  [[ "$value" == /* ]] || return 0
  printf 'codex_home=%s\n' "$value"
}

# Runs inside the container, read-only, for HARNESS_DOCKER_PROBE: prints `busy`
# when the harness of the session (the child of its wrapper, whose pid is in the
# session pidfile) has a live, non-zombie descendant that started at or after
# the given time minus two seconds, `idle` otherwise; exits 3 when the session is
# gone (3: no pidfile yet, 4: cancelled, 5: the wrapper is gone). Start times come from /proc/<pid>/stat and btime in /proc/stat.
# Usage: sh -c <snippet> sh <pidfile> <since>
# shellcheck disable=SC2016
_PROBE_SNIPPET='
pidfile="$1"; since="$2"
if [ ! -f "$pidfile" ]; then
  # No pidfile: not started yet (3), or cancelled before it started (4).
  [ -e "${pidfile%.pid}.cancelled" ] && exit 4
  exit 3
fi
wrapper=$(cat "$pidfile" 2>/dev/null)
case "$wrapper" in ""|*[!0-9]*) exit 5 ;; esac
[ -r "/proc/$wrapper/stat" ] || exit 5
btime=$(sed -n "s/^btime //p" /proc/stat)
hz=$(getconf CLK_TCK 2>/dev/null) || hz=100
case "$hz" in ""|*[!0-9]*|0) hz=100 ;; esac
table=""
for stat in /proc/[0-9]*/stat; do
  pid=${stat#/proc/}; pid=${pid%/stat}
  read -r line < "$stat" 2>/dev/null || continue
  # After the command name: state, parent, ..., start time (the 20th word).
  # shellcheck disable=SC2086
  set -- ${line##*) }
  table="$table$pid $2 $1 ${20} "
done
# Walks the table as groups of four words: pid, parent, state, start time.
# The children of the wrapper are the harness; count what runs below them.
set -f
set -- $table
frontier=" "
while [ "$#" -ge 4 ]; do
  [ "$2" = "$wrapper" ] && frontier="$frontier$1 "
  shift 4
done
descendants=" "
rounds=0
while [ "$frontier" != " " ] && [ "$rounds" -lt 64 ]; do
  rounds=$((rounds + 1)); next=" "
  set -- $table
  while [ "$#" -ge 4 ]; do
    case "$frontier" in
      *" $2 "*) case "$descendants" in *" $1 "*) ;; *) descendants="$descendants$1 "; next="$next$1 " ;; esac ;;
    esac
    shift 4
  done
  frontier=$next
done
busy=0
set -- $table
while [ "$#" -ge 4 ]; do
  case "$descendants" in
    *" $1 "*) [ "$3" = Z ] || { [ $((btime + $4 / hz)) -ge $((since - 2)) ] && busy=1; } ;;
  esac
  shift 4
done
if [ "$busy" = 1 ]; then echo busy; else echo idle; fi
'

# HARNESS_DOCKER_PROBE=<token> HARNESS_DOCKER_SINCE=<unix seconds>: tells a
# supervisor whether a tool is running under the harness of a session this
# launcher started (`turn_activity`). The token is the value of the
# HARNESS_DOCKER_EXEC_ID line a launch prints: <container id>:<session id>. It
# starts nothing and takes no lock: no relay heal, watchdog, heartbeat or
# `docker info`, only one read-only `docker exec` into that container, which is
# not necessarily the current generation's. A missing or non-numeric
# HARNESS_DOCKER_SINCE returns 2; a malformed token, a container that is not
# running, a failed `docker exec` and any answer other than the ones above
# print a message on stderr, nothing on stdout, and return 1. With
# session_end_report, a container that answers that the session has no pidfile
# (with or without a cancel marker) and is not being started by a local
# `docker exec` or kept by a fresh heartbeat prints `ended` and returns 0.
# shellcheck disable=SC2031
_probe_exec_session() {
  local token="$1" container_id session_id answer status=0
  if [[ ! "${HARNESS_DOCKER_SINCE:-}" =~ ^[0-9]{1,18}$ ]]; then
    echo "Error: HARNESS_DOCKER_SINCE must be a unix time in seconds." >&2
    return 2
  fi
  if [[ ! "$token" =~ ^([A-Za-z0-9][A-Za-z0-9_.-]*):([A-Za-z0-9_-]+)$ ]]; then
    echo "Error: HARNESS_DOCKER_PROBE: malformed token." >&2
    return 1
  fi
  container_id="${BASH_REMATCH[1]}"
  session_id="${BASH_REMATCH[2]}"
  # shellcheck source=bin/lib/session-cleanup.sh
  source "$_LAUNCH_LIB_DIR/session-cleanup.sh"
  # shellcheck source=bin/lib/generations.sh
  source "$_LAUNCH_LIB_DIR/generations.sh"
  _load_harness_env
  answer=$(docker exec "$container_id" sh -c "$_PROBE_SNIPPET" sh \
    "$(_session_pidfile "$session_id")" "$((10#$HARNESS_DOCKER_SINCE))" 2>/dev/null) || status=$?
  # The session is not there. A launcher whose `docker exec` is still starting
  # it is on this host (its command line carries the session variable), and a
  # launcher in another process namespace still has a fresh heartbeat: both
  # mean the session may come up, so the answer is `starting`. Otherwise the
  # session has ended without ever being busy or is cancelled before its start.
  if ((status == 3 || status == 4)); then
    if pgrep -f "$HARNESS_SESSION_ENV=$session_id" >/dev/null 2>&1; then
      echo starting
      return 0
    fi
    if _session_heartbeat_fresh "$session_id"; then
      echo starting
      return 0
    fi
    # Nothing on this host explains the missing pidfile, but a delayed wrapper
    # (its docker client exited early) could still start. Like the end
    # verification, write the cancel marker and look again: `ended` only if the
    # pidfile is still absent, so a late start cancels itself. A pidfile that
    # has appeared meanwhile is probed again below.
    if ((status == 3)); then
      local verified verify_status=0
      verified=$(docker exec -u "${HARNESS_DOCKER_USER:-${HOST_USER:-$(whoami)}}" "$container_id" sh -c "$_SESSION_END_VERIFY_SNIPPET" sh \
        "$(_session_pidfile "$session_id")" 2>/dev/null) || verify_status=$?
      if ((verify_status == 0)) && [[ "$verified" == gone ]]; then
        echo ended
        return 0
      fi
      if ((verify_status == 0)) && [[ "$verified" == present ]]; then
        status=0
        answer=$(docker exec "$container_id" sh -c "$_PROBE_SNIPPET" sh \
          "$(_session_pidfile "$session_id")" "$((10#$HARNESS_DOCKER_SINCE))" 2>/dev/null) || status=$?
      else
        status=1
      fi
    else
      echo ended
      return 0
    fi
  fi
  if ((status != 0)) || [[ "$answer" != busy && "$answer" != idle ]]; then
    echo "Error: HARNESS_DOCKER_PROBE: no running session for this token." >&2
    return 1
  fi
  printf '%s\n' "$answer"
}

# Whether fd $1 of this process was opened for writing. `: >&fd` and
# `[ -w /dev/fd/N ]` cannot tell: neither looks at the open mode, and a
# read-only fd passes both. The mode comes from /proc/self/fdinfo on Linux and
# from lsof on macOS; where neither exists the fd is accepted, and a write to a
# read-only fd later fails without effect (the report is best-effort).
_fd_writable() {
  local fd="$1" line flags="" access=""
  if [[ -r "/proc/self/fdinfo/$fd" ]]; then
    while IFS= read -r line; do
      case "$line" in flags:*) flags="${line#flags:}"; flags="${flags//[[:space:]]/}"; break ;; esac
    done < "/proc/self/fdinfo/$fd"
    [[ "$flags" =~ ^[0-7]+$ ]] || return 0
    (( ($((8#$flags)) & 3) != 0 ))
    return
  fi
  if command -v lsof >/dev/null 2>&1; then
    access=$(lsof -a -p "$$" -d "$fd" -Fa 2>/dev/null | sed -n 's/^a//p' | head -n 1)
    [[ "$access" != r ]]
    return
  fi
  return 0
}

# Whether fds $1 and $2 of this process are the same open file, terminal or
# pipe. `-ef` on /dev/fd compares device and inode, which also tells pipes apart
# on Linux. Where /proc does not exist (macOS), a pipe may not be comparable
# that way, so the identity columns lsof prints for both fds are compared too:
# a dup of an fd prints the same ones. Untested on macOS; it only ever refuses
# on a match.
_fd_same_file() {
  local one="$1" two="$2" a b
  [[ "/dev/fd/$one" -ef "/dev/fd/$two" ]] && return 0
  [[ -d /proc/self/fd ]] && return 1
  command -v lsof >/dev/null 2>&1 || return 1
  a=$(lsof -a -p "$$" -d "$one" -Fdin 2>/dev/null | grep -v '^[pf]') || return 1
  b=$(lsof -a -p "$$" -d "$two" -Fdin 2>/dev/null | grep -v '^[pf]') || return 1
  [[ -n "$a" && "$a" == "$b" ]]
}

# Validates HARNESS_DOCKER_SESSION_END_FD for session_end_report: an integer
# of 3 or more that is open for writing in this process. Anything else is
# refused before Docker is involved. Exports the value so the session cleanup
# helpers can close the fd in the children they start.
_validate_session_end_fd() {
  [[ -n "${HARNESS_DOCKER_SESSION_END_FD+x}" ]] || return 0
  if [[ ! "${HARNESS_DOCKER_SESSION_END_FD}" =~ ^[0-9]{1,3}$ ]] || ((10#$HARNESS_DOCKER_SESSION_END_FD < 3)); then
    _die "HARNESS_DOCKER_SESSION_END_FD must be an integer of 3 or more." || true
    return 2
  fi
  # /dev/fd/N exists only for an open fd. The redirection test below is not
  # enough on its own: bash 3.2 on macOS accepts a redirection to a closed fd,
  # and a report line would then land on whatever file takes that number.
  if [[ ! -e "/dev/fd/$((10#$HARNESS_DOCKER_SESSION_END_FD))" ]] \
    || ! { : >&"$HARNESS_DOCKER_SESSION_END_FD"; } 2>/dev/null || ! _fd_writable "$((10#$HARNESS_DOCKER_SESSION_END_FD))"; then
    _die "HARNESS_DOCKER_SESSION_END_FD=$HARNESS_DOCKER_SESSION_END_FD is not open for writing." || true
    return 2
  fi
  # The line must never reach stdout or stderr, which the harness shares: an fd
  # that is the same file, terminal or pipe as either is refused. Only a
  # positive match refuses; an fd that cannot be compared is accepted.
  local fd=$((10#$HARNESS_DOCKER_SESSION_END_FD)) other
  for other in 1 2; do
    if _fd_same_file "$fd" "$other"; then
      _die "HARNESS_DOCKER_SESSION_END_FD=$fd is the same file as standard output or error." || true
      return 2
    fi
  done
  export HARNESS_DOCKER_SESSION_END_FD
}

# Runs inside the container for session_end_report: prints `gone` when the
# session's pidfile is absent and `present` when it is still there. A launcher
# whose session ended by itself runs this once, before its cleanup, so a
# report of the end comes from the container and not from the exit code.
# The docker client can exit before the wrapper has written its pidfile (a lost
# connection), so the snippet first writes the session's cancel marker, as
# stop_session_now does, and only then looks for the pidfile: a wrapper that
# starts late finds the marker and exits 143 before it runs the harness. When
# the pidfile is there, the marker is removed again. For a session that never
# started, or already ended, the marker may remain; it is harmless.
# Usage: sh -c <snippet> sh <pidfile>
# shellcheck disable=SC2016
_SESSION_END_VERIFY_SNIPPET='
# session_end_verify: gone when the session pidfile is absent
f="$1"; cancel="${1%.pid}.cancelled"
mkdir -p "${1%/*}" && : > "$cancel" || exit 1
if [ -f "$f" ]; then rm -f "$cancel"; echo present; else echo gone; fi
'

# Prints the one session-end line for session_end_report, at most once per
# launch, with the same token the HARNESS_DOCKER_EXEC_ID line printed. It goes
# to the fd HARNESS_DOCKER_SESSION_END_FD names and never to stderr: the
# harness shares the launcher's stderr and knows its own token, so a line
# there could end a live session. Like _end_signalled_session it uses
# harness_main's variables.
# shellcheck disable=SC2031
_report_session_end() {
  [[ -z "$session_end_reported" ]] || return 0
  [[ -n "$report_fd" ]] || return 0
  session_end_reported=1
  # A consumer that closed its end must not hurt the launch. The write runs in
  # a subshell that ignores SIGPIPE and whose own stdout and stderr are the
  # report fd and /dev/null: with the usual `printf >&fd` the unwritten line can
  # stay in the stdio buffer after a failed write on macOS and be flushed later
  # to the real stdout, where the harness would see it.
  ( trap '' PIPE; exec 2>/dev/null; exec 1>&"$report_fd"; printf 'HARNESS_DOCKER_SESSION_END=%s:%s %s\n' "$container_id" "$session_id" "$1" ) || true
  return 0
}

# For session_end_report after a natural exit: one `docker exec` asks the
# container whether the session's pidfile is gone. Only a successful exec that
# answers `gone` reports the end as exited; a Docker error, an unexpected
# answer, or a pidfile that is still there reports nothing. Like
# _end_signalled_session it uses harness_main's variables.
# shellcheck disable=SC2031
_verify_natural_session_end() {
  local answer status=0
  # Without a report fd there is nothing to report, so nothing is verified.
  [[ -n "$report_fd" ]] || return 0
  answer=$(_container_exec exec -u "$docker_user" "$container_id" sh -c "$_SESSION_END_VERIFY_SNIPPET" sh \
    "$(_session_pidfile "$session_id")" 2>/dev/null) || status=$?
  if ((status == 0)) && [[ "$answer" == gone ]]; then
    _report_session_end exited
  fi
  return 0
}

# Whether a path has a `..` component.
_has_dotdot() {
  case "/$1/" in */../*) return 0 ;; *) return 1 ;; esac
}

# Checks a command run's working directory and exit marker before Docker is
# involved, and sets command_workdir to where the command starts. The directory
# is relative to the checkout (the current directory) and may not leave it, and
# must exist; the marker is an absolute path inside the checkout. The launcher
# never writes or removes the marker: the command does.
# Usage: _validate_run_command <cwd> <marker> <checkout>
_validate_run_command() {
  local cwd="$1" marker="$2" checkout="${3%/}"
  command_workdir="$checkout"
  if [[ -n "$cwd" ]]; then
    [[ "$cwd" != /* ]] || { _die "HARNESS_DOCKER_CWD must be relative to the current directory."; return 1; }
    ! _has_dotdot "$cwd" || { _die "HARNESS_DOCKER_CWD may not contain '..'."; return 1; }
    [[ -d "$checkout/$cwd" ]] || { _die "HARNESS_DOCKER_CWD '$cwd' is not a directory here."; return 1; }
    command_workdir="$checkout/${cwd%/}"
  fi
  if [[ -n "$marker" ]]; then
    [[ "$marker" == /* ]] || { _die "HARNESS_DOCKER_EXIT_MARKER must be an absolute path."; return 1; }
    ! _has_dotdot "$marker" || { _die "HARNESS_DOCKER_EXIT_MARKER may not contain '..'."; return 1; }
    [[ "$marker" == "$checkout/"?* ]] || { _die "HARNESS_DOCKER_EXIT_MARKER must be inside the current directory."; return 1; }
  fi
}

# Trap handler for TERM, INT and HUP. It runs inside harness_main and uses its
# variables. Before `docker exec` starts, and after its session has ended by
# itself, it only records the signal.
_launcher_signalled() {
  [[ -z "$received_signal" ]] || return 0
  received_signal="$1"
  [[ -z "$exec_pid" ]] || _end_signalled_session
}

# Ends the session of a signalled launcher and exits with 128 plus the signal
# number, but only when the stop is confirmed: stop_session_now reports that the
# session stopped, was killed and is gone, or was cancelled before it started.
# A confirmed stop reports session_end_report at once, before the launcher
# waits for its client and cleans up. The HUP grace it gives the session is
# HARNESS_DOCKER_STOP_GRACE seconds. When no attempt confirms it, the launcher
# exits 125 instead, so a supervisor
# knows the process may still run; the watchdog and the heartbeat are left in
# place then, because the watchdog is what ends it later. Like the handler, it
# uses harness_main's variables.
# shellcheck disable=SC2031
_end_signalled_session() {
  local confirmed=false
  # Only a failed `docker exec` is retried; a session that has not started yet
  # is cancelled by the first attempt.
  for _ in 1 2 3; do
    if stop_session_now "$container_id" "$session_id" "$docker_user" "$stop_grace"; then
      confirmed=true
      break
    fi
    sleep 0.25
  done
  if $confirmed; then
    case "$_stop_session_now_result" in
      cancelled_before_start) _report_session_end cancelled ;;
      stopped*) _report_session_end stopped ;;
      killed*) _report_session_end killed ;;
    esac
  fi
  # The client exits once its session is gone. Give it a second to do so, so that
  # an interactive one restores the terminal, before it is stopped.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$exec_pid" 2>/dev/null || break
    sleep 0.1
  done
  kill "$exec_pid" 2>/dev/null
  wait "$exec_pid" 2>/dev/null
  trap - TERM INT HUP
  if ! $confirmed; then
    _session_debug_log "stop_unconfirmed session_id=$session_id"
    echo "Error: could not confirm that the session in the container has ended." >&2
    exit 125
  fi
  run_session_cleanup "$container_id" "$session_id" "$generation" "$docker_user"
  exit $((128 + $(kill -l "$received_signal")))
}

_harness_main() {
  local script_path derived_harness container_id generation status workdir mounts mounted source_path
  local docker_user session_id exit_code launch_flags_variable launch_flags_was_set
  local launch_flags_host_value relay_port exec_pid received_signal
  local stop_grace session_end_reported report_fd
  local end_fd_was_set end_fd_value grace_was_set grace_value
  local path_prepend_dir path_prepend_flags session_cmd command_mode="" command_cwd command_marker command_workdir exec_dir
  local -a command_env terminal_env
  local -a docker_flags launch_flags forward_env_flags

  script_path=$(_launcher_script_path "$0")
  derived_harness=$(harness_from_launcher "$script_path") || {
    _die "cannot determine harness from '$0'."
    return 1
  }
  HARNESS="${HARNESS:-$derived_harness}"
  if [[ "$HARNESS" != "$derived_harness" ]]; then
    _die "launcher '$derived_harness' cannot run harness '$HARNESS'."
    return 1
  fi
  load_harness_spec "$HARNESS"
  if [[ "${HARNESS_DOCKER_PRINT_FEATURES:-}" == 1 ]]; then
    printf '%s\n' "${HARNESS_DOCKER_FEATURES[@]}" ${HARNESS_EXTRA_FEATURES[@]+"${HARNESS_EXTRA_FEATURES[@]}"}
    [[ "$HARNESS" != codex ]] || _print_codex_home
    return 0
  fi
  if [[ -n "${HARNESS_DOCKER_PROBE+x}" ]]; then
    _probe_exec_session "$HARNESS_DOCKER_PROBE"
    return
  fi
  # A command run (see docs/lifecycle.md) is decided from the caller's own
  # environment, before config/.env is read: nothing in that file can switch it
  # on, change what it runs, or where.
  if [[ -n "${HARNESS_DOCKER_RUN_COMMAND+x}" ]]; then
    command_mode=1
    if [[ -z "$HARNESS_DOCKER_RUN_COMMAND" ]]; then
      _die "HARNESS_DOCKER_RUN_COMMAND is empty."
      return 1
    fi
    command_cwd="${HARNESS_DOCKER_CWD:-}"
    command_marker="${HARNESS_DOCKER_EXIT_MARKER:-}"
    _validate_run_command "$command_cwd" "$command_marker" "$(pwd)" || return 1
  fi
  # A command's forward list and the values it names come from the caller
  # only, read by _snapshot_forward_env before any launcher variable existed
  # and before config/.env. The list is checked here, while it is still the
  # caller's; a name the caller left unset is not in the snapshot.
  if [[ -n "$command_mode" ]]; then
    _forwarded_env_flags || return 1
    forward_env_flags=()
    for name in ${_hd_names[@]+"${_hd_names[@]}"}; do forward_env_flags+=(-e "$name"); done
  fi
  launch_flags_variable="$(printf '%s' "$HARNESS" | tr '[:lower:]' '[:upper:]')_LAUNCH_FLAGS"
  launch_flags_was_set="${!launch_flags_variable+x}"
  launch_flags_host_value="${!launch_flags_variable-}"
  # These two come from the caller only: a config/.env line must not set the
  # report fd or the stop grace, so they are put back after the file is read.
  end_fd_was_set="${HARNESS_DOCKER_SESSION_END_FD+x}"; end_fd_value="${HARNESS_DOCKER_SESSION_END_FD-}"
  grace_was_set="${HARNESS_DOCKER_STOP_GRACE+x}"; grace_value="${HARNESS_DOCKER_STOP_GRACE-}"
  _load_harness_env
  if [[ -n "$launch_flags_was_set" ]]; then
    export "$launch_flags_variable=$launch_flags_host_value"
  fi
  if [[ -n "$end_fd_was_set" ]]; then export HARNESS_DOCKER_SESSION_END_FD="$end_fd_value"; else unset HARNESS_DOCKER_SESSION_END_FD; fi
  if [[ -n "$grace_was_set" ]]; then export HARNESS_DOCKER_STOP_GRACE="$grace_value"; else unset HARNESS_DOCKER_STOP_GRACE; fi
  if [[ -n "$command_mode" ]]; then
    # A command gets the session variables and the caller's own forward list
    # (see above); no launch flags.
    HARNESS_LAUNCH_FLAGS=()
  else
    _apply_launch_flags_override
    _forwarded_env_flags || return 1
    _warn_oversized_session_env || true
  fi
  # The signal path's HUP grace, in seconds. Unset means the default; any set
  # value that is not an integer from 1 to 60 is refused before anything starts.
  stop_grace="5"
  session_end_reported=
  if [[ -n "${HARNESS_DOCKER_STOP_GRACE+x}" ]]; then
    stop_grace="$HARNESS_DOCKER_STOP_GRACE"
  fi
  if [[ ! "$stop_grace" =~ ^[0-9]{1,2}$ ]] || ((10#$stop_grace < 1 || 10#$stop_grace > 60)); then
    _die "HARNESS_DOCKER_STOP_GRACE must be an integer from 1 to 60."
    return 1
  fi
  stop_grace=$((10#$stop_grace))
  # session_end_report writes to this fd, or not at all when it is unset. An
  # invalid or closed one is refused before anything starts.
  report_fd=
  _validate_session_end_fd || return $?
  report_fd="${HARNESS_DOCKER_SESSION_END_FD:-}"
  # The launcher keeps a copy of its input on fd 5, so a report fd of 5 moves to
  # a free single-digit one; any other number is used as given.
  if [[ -n "$report_fd" ]]; then
    report_fd=$((10#$report_fd))
    if ((report_fd == 5)); then
      local candidate moved=
      for candidate in 9 8 7 6; do
        if [[ ! -e "/dev/fd/$candidate" ]]; then
          eval "exec $candidate>&5"
          exec 5>&-
          report_fd=$candidate
          moved=1
          break
        fi
      done
      [[ -n "$moved" ]] || { _die "HARNESS_DOCKER_SESSION_END_FD=5: no free file descriptor to move it to."; return 2; }
    fi
    export HARNESS_DOCKER_SESSION_END_FD="$report_fd"
  fi

  docker info >/dev/null 2>&1 || {
    _die "Docker is not running."
    return 1
  }
  # HARNESS_DOCKER_CONTAINER overrides generation lookup; it is still resolved
  # once to an immutable ID. HARNESS_DOCKER_USER overrides the exec user only.
  container_id=$(current_agent_container_id) || {
    _die "Harness is not started. Run: bin/harness-docker-ctrl start"
    return 1
  }
  status=$(docker inspect --format '{{.State.Status}}' "$container_id" 2>/dev/null) \
    || {
      _die "Harness container does not exist. Run: bin/harness-docker-ctrl start"
      return 1
    }
  if [[ "$status" != running ]]; then
    _die "Harness container is $status. Run: bin/harness-docker-ctrl start"
    return 1
  fi
  # The container dials the port it was started with, so the heal uses that
  # one rather than the current config/.env value.
  if [[ -S "${SSH_AUTH_SOCK:-}" ]]; then
    relay_port=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container_id" | sed -n 's/^SSH_RELAY_PORT=//p')
    if [[ -n "$relay_port" ]]; then SSH_RELAY_PORT="$relay_port" start_ssh_relay --quiet; fi
  fi

  workdir=$(pwd)
  mounts=$(docker inspect --format '{{range .Mounts}}{{.Source}} {{end}}' "$container_id")
  mounted=false
  for source_path in $mounts; do
    if [[ "$workdir" == "$source_path" || "$workdir" == "$source_path/"* ]]; then
      mounted=true
      break
    fi
  done
  if ! $mounted; then
    _die "Directory '$workdir' is not mounted in the harness container. Add it to config/docker-compose.local.yml."
    return 1
  fi

  path_prepend_dir="$workdir"
  [[ -z "$command_mode" ]] || path_prepend_dir="$command_workdir"
  path_prepend_flags=()
  _validate_path_prepend "$path_prepend_dir" || return 1

  docker_user="${HARNESS_DOCKER_USER:-${HOST_USER:-$(whoami)}}"
  # shellcheck source=bin/lib/session-cleanup.sh
  source "$_LAUNCH_LIB_DIR/session-cleanup.sh"
  # A container still on an image from before command runs has a wrapper that
  # ignores the command and would start the harness instead, so a supervisor
  # would take a harness session for its command. Refuse, and start nothing.
  # shellcheck disable=SC2016
  if [[ -n "$command_mode" ]] && ! _container_exec exec "$container_id" sh -c \
    'grep -q HARNESS_DOCKER_RUN_COMMAND "$(command -v "$1")"' sh "$HARNESS_SESSION_WRAPPER" >/dev/null 2>&1; then
    _die "the harness container's session wrapper cannot run commands: rebuild it with bin/harness-docker-ctrl rebuild." || true
    return 126
  fi

  # A container still on an image from before HARNESS_DOCKER_PATH_PREPEND has a
  # wrapper that ignores it. The checkout updates before the image is rebuilt,
  # so that window always exists and a launch must not fail in it: the prefix
  # is applied by a small `sh -c` around the wrapper instead, and a warning
  # says that coverage is partial until the rebuild (the old image's login
  # shells do not put the prefix back).
  session_cmd=("$HARNESS_SESSION_WRAPPER")
  # shellcheck disable=SC2016
  if ((${#path_prepend_flags[@]} > 0)) && ! _container_exec exec "$container_id" sh -c \
    'grep -q HARNESS_DOCKER_PATH_PREPEND "$(command -v "$1")"' sh "$HARNESS_SESSION_WRAPPER" >/dev/null 2>&1; then
    echo "Warning: the harness container predates HARNESS_DOCKER_PATH_PREPEND; the directory is first on PATH for the session's own processes only, not for login shells. Rebuild with bin/harness-docker-ctrl rebuild for full coverage." >&2
    # shellcheck disable=SC2016
    session_cmd=(sh -c 'w=$(command -v "$2") || exit 127; PATH="$1:$PATH"; export PATH; shift 2; exec "$w" "$@"' sh "${path_prepend_flags[1]#HARNESS_DOCKER_PATH_PREPEND=}" "$HARNESS_SESSION_WRAPPER")
  fi

  reap_stale_sessions "$container_id" "$docker_user"

  session_id="$$-$RANDOM-$(date +%s)"
  generation=$(container_generation "$container_id") || {
    _die "Harness container is not part of a managed generation."
    return 1
  }
  start_session_watchdog "$container_id" "$session_id" "$$" "$generation" "$docker_user"

  docker_flags=(-i)
  launch_flags=(${HARNESS_LAUNCH_FLAGS[@]+"${HARNESS_LAUNCH_FLAGS[@]}"})
  terminal_env=()
  command_env=()
  binary_env=()
  # A harness installed at a fixed absolute image path (the Antigravity CLI)
  # passes its path so the session wrapper cannot resolve a user-writable PATH
  # directory ahead of it; a wrapper on an image from before this ignores the
  # variable and keeps resolving by name.
  if [[ "$HARNESS_BINARY" == /* ]]; then binary_env=(-e "HARNESS_BINARY=$HARNESS_BINARY"); fi
  # A harness whose entry runs under a fixed interpreter (the npm-installed
  # codex and pi) passes it so the session wrapper starts the entry through the
  # image's interpreter instead of the one the shebang's `env` finds first on
  # the session PATH, where a mise shim for a project-pinned interpreter would
  # win. A wrapper on an image from before this ignores the variable.
  if [[ "${HARNESS_INTERPRETER:-}" == /* ]]; then binary_env+=(-e "HARNESS_INTERPRETER=$HARNESS_INTERPRETER"); fi
  exec_dir="$workdir"
  if [[ -n "$command_mode" ]]; then
    # No terminal and no input: the command reads /dev/null. The wrapper takes
    # the command from the variable, by name only, never from an argument.
    docker_flags=()
    launch_flags=()
    binary_env=()
    set --
    command_env=(-e HARNESS_DOCKER_RUN_COMMAND)
    exec_dir="$command_workdir"
  elif [[ "$HARNESS" == claude && "${HARNESS_LAUNCH_MODE:-}" == claude-vscode ]]; then
    (($# > 0)) && shift
    launch_flags=()
  elif [[ -t 0 ]]; then
    docker_flags+=(-t)
  fi

  # docker exec starts from the container's environment, so the terminal's identity never
  # arrives on its own and the harness falls back to plain text for links and the clipboard.
  if [[ -z "$command_mode" ]]; then
    for name in TERM_PROGRAM TERM_PROGRAM_VERSION LC_TERMINAL LC_TERMINAL_VERSION; do
      if [[ -n "${!name:-}" ]]; then terminal_env+=(-e "$name=${!name}"); fi
    done
  fi

  # `docker exec` runs in the background so that a TERM, INT or HUP sent to this
  # launcher alone is handled at once instead of after `docker exec` returns.
  # It does not forward signals, so the launcher ends the session in the
  # container itself and exits only when the session is gone. The explicit stdin
  # redirection keeps the caller's input: a background job would get /dev/null.
  received_signal=
  exec_pid=
  trap '_launcher_signalled TERM' TERM
  trap '_launcher_signalled INT' INT
  trap '_launcher_signalled HUP' HUP
  # A supervisor that asked for it learns which session to probe (see
  # _probe_exec_session) before the session starts.
  if [[ "${HARNESS_DOCKER_REPORT_EXEC_ID:-}" == 1 ]]; then
    printf 'HARNESS_DOCKER_EXEC_ID=%s:%s\n' "$container_id" "$session_id" >&2
  fi
  set +e
  if [[ -n "$command_mode" ]]; then exec 5</dev/null; else exec 5<&0; fi
  _container_exec_forwarding exec ${docker_flags[@]+"${docker_flags[@]}"} \
    ${terminal_env[@]+"${terminal_env[@]}"} \
    ${forward_env_flags[@]+"${forward_env_flags[@]}"} \
    ${command_env[@]+"${command_env[@]}"} \
    ${binary_env[@]+"${binary_env[@]}"} \
    ${path_prepend_flags[@]+"${path_prepend_flags[@]}"} \
    -e "$HARNESS_SESSION_ENV=$session_id" \
    -e "HARNESS_DOCKER_SESSION_PID_DIR=${HARNESS_DOCKER_SESSION_PID_DIR:-/tmp}" \
    -u "$docker_user" -w "$exec_dir" "$container_id" \
    "${session_cmd[@]}" ${launch_flags[@]+"${launch_flags[@]}"} "$@" <&5 &
  exec_pid=$!
  exec 5<&-
  # From here on a signal ends the session from the trap; one that came earlier is handled now.
  [[ -z "$received_signal" ]] || _end_signalled_session
  wait "$exec_pid"
  exit_code=$?
  # The session ended by itself: a signal during the cleanup below is only recorded.
  exec_pid=
  set -e

  # session_end_report: one `docker exec` verifies in the container that the
  # session is gone, before the cleanup below runs.
  _verify_natural_session_end

  run_session_cleanup "$container_id" "$session_id" "$generation" "$docker_user"
  trap - TERM INT HUP
  return "$exit_code"
}

# The launchers call this. The forward list is read before _harness_main
# declares its variables.
harness_main() {
  _snapshot_forward_env
  _snapshot_path_prepend
  _harness_main "$@"
}
