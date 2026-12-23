#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export HARNESS_DOCKER_ROOT="$ROOT"
# shellcheck disable=SC1091
source "$ROOT/bin/lib/generations.sh"
# Only use discovery and file tests inside the live generation. Running a
# harness binary may create state even when asked for its version.
container=$(current_agent_container_id 2>/dev/null || true)
if [[ -z "$container" ]]; then echo 'SKIP: no current running generation; container smoke not run'; exit 0; fi
for harness in claude codex pi vibe opencode agy; do
  docker exec "$container" sh -c 'command -v "$1" >/dev/null' sh "$harness"
  docker exec "$container" test -e "/this-is-$harness-docker-env"
  docker exec "$container" test -L "/usr/local/bin/$harness-notifier"
done
docker exec "$container" sh -c 'vendored_rg=$(find /usr/local/lib/node_modules -path "*/codex-path/rg" -print -quit); test -n "$vendored_rg"; "$vendored_rg" --version >/dev/null'
echo 'running generation container smoke: ok'
