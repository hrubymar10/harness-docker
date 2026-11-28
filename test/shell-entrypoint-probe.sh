#!/bin/bash
# Run the fixture checks through the caller named in argv.
set -euo pipefail
exec </dev/null
ROOT=${HARNESS_DOCKER_ROOT:?}
MOUNT=${MOUNT:?}
shell_cmd=("$@")
"${shell_cmd[@]}" -c '/bin/bash -n "$HARNESS_DOCKER_ROOT"/bin/lib/*.sh'
if command -v zsh >/dev/null 2>&1; then
  "${shell_cmd[@]}" -c 'zsh -n "$HARNESS_DOCKER_ROOT"/bin/lib/*.sh'
fi
for lib in "$ROOT"/bin/lib/*.sh; do
  # launch.sh is sourced by bash launchers; the other libraries also serve zsh.
  if [[ "$lib" == */launch.sh ]]; then
    HARNESS_DOCKER_SOURCE_LIB="$lib" "${shell_cmd[@]}" -c 'bash -e -c '\''source "$HARNESS_DOCKER_SOURCE_LIB"'\'''
  elif command -v zsh >/dev/null 2>&1; then
    HARNESS_DOCKER_SOURCE_LIB="$lib" "${shell_cmd[@]}" -c 'zsh -e -c '\''source "$HARNESS_DOCKER_SOURCE_LIB"'\'''
  fi
done
for script in "$ROOT"/scripts/*.sh "$ROOT"/test/*.sh; do
  [[ "$(head -n 1 "$script")" == '#!/bin/sh' ]] || continue
  HARNESS_DOCKER_SOURCE_LIB="$script" "${shell_cmd[@]}" -c 'sh -n "$HARNESS_DOCKER_SOURCE_LIB"'
  if command -v busybox >/dev/null 2>&1; then
    HARNESS_DOCKER_SOURCE_LIB="$script" "${shell_cmd[@]}" -c 'busybox ash -n "$HARNESS_DOCKER_SOURCE_LIB"'
  fi
done
output=$(cd "$MOUNT/project"; "${shell_cmd[@]}" -c '"$HARNESS_DOCKER_ROOT/bin/pi-docker" --version' 2>&1) || { printf '%s\n' "$output" >&2; exit 1; }
[[ "$output" == harness-mock ]] || { echo "launcher: $output" >&2; exit 1; }
output=$("${shell_cmd[@]}" -c '"$HARNESS_DOCKER_ROOT/bin/harness-docker-ctrl" status' 2>&1) || { printf '%s\n' "$output" >&2; exit 1; }
[[ "$output" == *PROJECT* && "$output" == *harness-docker-gmanual* ]] || { echo "status: $output" >&2; exit 1; }
if [[ "${shell_cmd[0]}" == /bin/bash ]]; then
  /bin/bash -n "$ROOT"/bin/lib/*.sh "$ROOT"/bin/*-docker "$ROOT"/bin/harness-docker-ctrl
fi
