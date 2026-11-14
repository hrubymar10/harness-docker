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
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ "$value" == '"'*'"' ]]; then value="${value#\"}"; value="${value%\"}"
    elif [[ "$value" == "'"*"'" ]]; then value="${value#\'}"; value="${value%\'}"; fi
    [[ -n "${!key:-}" ]] || export "$key=$value"
  done < "$env_file"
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
HARNESS_DOCKER_FEATURES=(forward_env stop_on_signal)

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
      "$HARNESS_SESSION_ENV"|HARNESS_DOCKER_*|DOCKER_*|SSH_*|LD_*|DYLD_*|PATH|HOME|USER|LOGNAME|SHELL|IFS|ENV|BASH_ENV|TERM|TERM_PROGRAM|TERM_PROGRAM_VERSION|LC_TERMINAL|LC_TERMINAL_VERSION)
        _die "HARNESS_DOCKER_FORWARD_ENV: '$name' cannot be forwarded."
        return 1
        ;;
    esac
    for state_name in "${state_names[@]}"; do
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

# Trap handler for TERM, INT and HUP. It runs inside harness_main and uses its
# variables. Before `docker exec` starts, and after its session has ended by
# itself, it only records the signal.
_launcher_signalled() {
  [[ -z "$received_signal" ]] || return 0
  received_signal="$1"
  [[ -z "$exec_pid" ]] || _end_signalled_session
}

# Ends the session of a signalled launcher, cleans up, and exits with 128 plus
# the signal number. Like the handler, it uses harness_main's variables.
# shellcheck disable=SC2031
_end_signalled_session() {
  # Only a failed `docker exec` is retried; a session that has not started yet
  # is cancelled by the first attempt.
  for _ in 1 2 3; do
    stop_session_now "$container_id" "$session_id" "$docker_user" 5 && break
    sleep 0.25
  done
  # The client exits once its session is gone. Give it a second to do so, so that
  # an interactive one restores the terminal, before it is stopped.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$exec_pid" 2>/dev/null || break
    sleep 0.1
  done
  kill "$exec_pid" 2>/dev/null
  wait "$exec_pid" 2>/dev/null
  run_session_cleanup "$container_id" "$session_id" "$generation" "$docker_user"
  trap - TERM INT HUP
  exit $((128 + $(kill -l "$received_signal")))
}

harness_main() {
  local script_path derived_harness container_id generation status workdir mounts mounted source_path
  local docker_user session_id exit_code launch_flags_variable launch_flags_was_set
  local launch_flags_host_value relay_port exec_pid received_signal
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
  launch_flags_variable="$(printf '%s' "$HARNESS" | tr '[:lower:]' '[:upper:]')_LAUNCH_FLAGS"
  launch_flags_was_set="${!launch_flags_variable+x}"
  launch_flags_host_value="${!launch_flags_variable-}"
  _load_harness_env
  if [[ -n "$launch_flags_was_set" ]]; then
    export "$launch_flags_variable=$launch_flags_host_value"
  fi
  _apply_launch_flags_override
  _forwarded_env_flags || return 1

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

  docker_user="${HARNESS_DOCKER_USER:-${HOST_USER:-$(whoami)}}"
  # shellcheck source=bin/lib/session-cleanup.sh
  source "$_LAUNCH_LIB_DIR/session-cleanup.sh"
  reap_stale_sessions "$container_id" "$docker_user"

  session_id="$$-$RANDOM-$(date +%s)"
  generation=$(container_generation "$container_id") || {
    _die "Harness container is not part of a managed generation."
    return 1
  }
  start_session_watchdog "$container_id" "$session_id" "$$" "$generation" "$docker_user"

  docker_flags=(-i)
  launch_flags=(${HARNESS_LAUNCH_FLAGS[@]+"${HARNESS_LAUNCH_FLAGS[@]}"})
  if [[ "$HARNESS" == claude && "${HARNESS_LAUNCH_MODE:-}" == claude-vscode ]]; then
    (($# > 0)) && shift
    launch_flags=()
  elif [[ -t 0 ]]; then
    docker_flags+=(-t)
  fi

  # docker exec starts from the container's environment, so the terminal's identity never
  # arrives on its own and the harness falls back to plain text for links and the clipboard.
  terminal_env=()
  for name in TERM_PROGRAM TERM_PROGRAM_VERSION LC_TERMINAL LC_TERMINAL_VERSION; do
    if [[ -n "${!name:-}" ]]; then terminal_env+=(-e "$name=${!name}"); fi
  done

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
  set +e
  docker exec "${docker_flags[@]}" \
    ${terminal_env[@]+"${terminal_env[@]}"} \
    ${forward_env_flags[@]+"${forward_env_flags[@]}"} \
    -e "$HARNESS_SESSION_ENV=$session_id" \
    -e "HARNESS_DOCKER_SESSION_PID_DIR=${HARNESS_DOCKER_SESSION_PID_DIR:-/tmp}" \
    -u "$docker_user" -w "$workdir" "$container_id" \
    "$HARNESS_SESSION_WRAPPER" ${launch_flags[@]+"${launch_flags[@]}"} "$@" <&0 &
  exec_pid=$!
  # From here on a signal ends the session from the trap; one that came earlier is handled now.
  [[ -z "$received_signal" ]] || _end_signalled_session
  wait "$exec_pid"
  exit_code=$?
  # The session ended by itself: a signal during the cleanup below is only recorded.
  exec_pid=
  set -e

  run_session_cleanup "$container_id" "$session_id" "$generation" "$docker_user"
  trap - TERM INT HUP
  return "$exit_code"
}
