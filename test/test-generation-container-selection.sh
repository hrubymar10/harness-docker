#!/bin/bash
# Container selection must pick only real Compose service containers. Compose
# labels the images it builds with the project and service labels, so a stray
# container started by hand from a harness image inherits them; the container
# only labels (com.docker.compose.oneoff=False) are what separate the two.
# These tests run against a mock docker and never touch the live pointer.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/launcher-env.sh
source "$ROOT/test/launcher-env.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/harness-container-selection.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/config" "$TEST_ROOT/mock-bin"

# Container records: id|project|service|oneoff|status. An empty oneoff field
# models a label the container does not have (a hand-started stray inherits the
# project/service labels from the image but not the container-only labels).
cat > "$TEST_ROOT/containers" <<'EOF'
EOF
touch "$TEST_ROOT/down-calls"

cat > "$TEST_ROOT/mock-bin/docker" <<'MOCK'
#!/bin/bash
set -u
cmd="${1:-}"
shift || true
case "$cmd" in
  ps)
    all=false
    filters=()
    fmt='{{.ID}}'
    while (($#)); do
      case "$1" in
        -a) all=true ;;
        --filter) filters+=("$2") ;;
        --format) fmt="$2" ;;
      esac
      shift
    done
    while IFS='|' read -r id project service oneoff status; do
      [[ -n "${id:-}" ]] || continue
      [[ "$all" == true || "$status" == running ]] || continue
      ok=true
      for f in ${filters[@]+"${filters[@]}"}; do
        case "$f" in
          label=com.docker.compose.project=*) [[ "$project" == "${f#label=com.docker.compose.project=}" ]] || ok=false ;;
          label=com.docker.compose.project) [[ -n "$project" ]] || ok=false ;;
          label=com.docker.compose.service=*) [[ "$service" == "${f#label=com.docker.compose.service=}" ]] || ok=false ;;
          label=com.docker.compose.oneoff=*) [[ "$oneoff" == "${f#label=com.docker.compose.oneoff=}" ]] || ok=false ;;
          status=running) [[ "$status" == running ]] || ok=false ;;
          *) ok=false ;;
        esac
      done
      [[ "$ok" == true ]] || continue
      case "$fmt" in
        '{{.ID}}') printf '%s\n' "$id" ;;
        '{{.Label "com.docker.compose.project"}}') printf '%s\n' "$project" ;;
      esac
    done < "$MOCK_CONTAINERS"
    ;;
  inspect)
    fmt=''
    container=''
    while (($#)); do
      case "$1" in
        --format) fmt="$2"; shift 2 ;;
        *) container="$1"; shift ;;
      esac
    done
    id='' project='' service='' oneoff='' status=''
    while IFS='|' read -r rid rproject rservice roneoff rstatus; do
      [[ -n "${rid:-}" ]] || continue
      if [[ "$rid" == "$container" ]]; then
        id="$rid" project="$rproject" service="$rservice" oneoff="$roneoff" status="$rstatus"
      fi
    done < "$MOCK_CONTAINERS"
    [[ -n "$id" ]] || { echo "Error: No such object: $container" >&2; exit 1; }
    case "$fmt" in
      *com.docker.compose.oneoff*) printf '%s\n' "$oneoff" ;;
      *com.docker.compose.project*) printf '%s\n' "$project" ;;
      *) exit 2 ;;
    esac
    ;;
  compose)
    project=''
    down=false
    while (($#)); do
      case "$1" in
        -p) project="$2"; shift 2 ;;
        down) down=true; shift ;;
        *) shift ;;
      esac
    done
    if [[ "$down" == true ]]; then
      printf '%s\n' "$project" >> "$MOCK_DOWN_CALLS"
      awk -F'|' -v project="$project" '$2 != project' "$MOCK_CONTAINERS" > "$MOCK_CONTAINERS.new"
      mv "$MOCK_CONTAINERS.new" "$MOCK_CONTAINERS"
    fi
    ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$TEST_ROOT/mock-bin/docker"

export PATH="$TEST_ROOT/mock-bin:$PATH"
export MOCK_CONTAINERS="$TEST_ROOT/containers"
export MOCK_DOWN_CALLS="$TEST_ROOT/down-calls"
export HARNESS_DOCKER_ROOT="$TEST_ROOT"
export HARNESS_COMPOSE_PROJECT_NAME=harness-docker

# shellcheck disable=SC1091
source "$ROOT/bin/lib/generations.sh"

assert_eq() {
  [[ "$1" == "$2" ]] || { printf "assertion failed:\n--- got ---\n%s\n--- want ---\n%s\n" "$1" "$2" >&2; exit 1; }
}

assert_fails() {
  if "$@" >/dev/null 2>&1; then
    echo "expected failure: $*" >&2
    exit 1
  fi
}

down_count() {
  wc -l < "$MOCK_DOWN_CALLS" | tr -d ' '
}

set_containers() {
  printf '%s\n' "$@" > "$MOCK_CONTAINERS"
}

# The normal case: exactly one real running harness service container is found.
set_containers 'c-real|harness-docker-ggold|harness|False|running'
assert_eq "$(generation_agent_container_id gold)" c-real

# A stray hand-started container inherits the project and service labels from
# the image but not the container-only oneoff label; it is ignored.
set_containers \
  'c-stray|harness-docker-ggold|harness||running' \
  'c-real|harness-docker-ggold|harness|False|running'
assert_eq "$(generation_agent_container_id gold)" c-real

# A stopped compose container is not selected either (status=running filter),
# and neither is a stray that also carries a wrong oneoff value.
set_containers \
  'c-stray|harness-docker-ggold|harness||running' \
  'c-stopped|harness-docker-ggold|harness|False|exited' \
  'c-real|harness-docker-ggold|harness|False|running'
assert_eq "$(generation_agent_container_id gold)" c-real

# No match at all fails instead of returning empty.
set_containers 'c-stray|harness-docker-ggold|harness||running'
assert_fails generation_agent_container_id gold

# Two real running matches are ambiguous: a clear error listing both IDs, no pick.
set_containers \
  'c-one|harness-docker-ggold|harness|False|running' \
  'c-two|harness-docker-ggold|harness|False|running'
if generation_agent_container_id gold >"$TEST_ROOT/out" 2>"$TEST_ROOT/err"; then
  echo 'ambiguous selection unexpectedly succeeded' >&2
  exit 1
fi
[[ ! -s "$TEST_ROOT/out" ]]
grep -Fq 'c-one' "$TEST_ROOT/err"
grep -Fq 'c-two' "$TEST_ROOT/err"
grep -Fqi 'stray' "$TEST_ROOT/err"

# current_agent_container_id resolves the pointer through the same filter.
set_containers \
  'c-stray|harness-docker-ggold|harness||running' \
  'c-real|harness-docker-ggold|harness|False|running'
write_current_generation gold
assert_eq "$(current_agent_container_id)" c-real

# Generation discovery ignores strays: a hand-started container's project must
# never be listed, so gc and the reaper cannot compose it down.
set_containers \
  'c-stray|harness-docker-gstray|harness||running' \
  'c-live|harness-docker-ggold|harness|False|running' \
  'c-dead|harness-docker-gdead|harness|False|exited' \
  'c-other|some-other-project|harness|False|running'
write_current_generation current
assert_eq "$(list_generations | tr '\n' ' ')" 'current dead gold '

# A project that only exists as a stray image-labelled container is not a
# generation, so the reaper never calls compose down on it.
set_containers 'c-stray|harness-docker-gstray|harness||running'
write_current_generation current
assert_eq "$(list_generations | tr '\n' ' ')" 'current '
reap_retired_generations
assert_eq "$(down_count)" 0

# container_generation accepts a real compose container and rejects a stray.
set_containers \
  'c-stray|harness-docker-ggold|harness||running' \
  'c-real|harness-docker-ggold|harness|False|running' \
  'c-other|some-other-project|harness|False|running'
assert_eq "$(container_generation c-real)" gold
assert_fails container_generation c-stray
assert_fails container_generation c-other

# A stray alongside the current generation does not disturb the reaper: the
# retired generation is composed down, the stray's project is never touched.
set_containers \
  'c-stray|harness-docker-gstray|harness||running' \
  'c-gold|harness-docker-ggold|harness|False|running'
write_current_generation current
reap_retired_generations
assert_eq "$(down_count)" 1
assert_eq "$(tail -n 1 "$MOCK_DOWN_CALLS")" harness-docker-ggold
# The stray container is still there and still not listed as a generation.
grep -Fq 'c-stray' "$MOCK_CONTAINERS"
assert_eq "$(list_generations | tr '\n' ' ')" 'current '

echo 'generation container selection: ok'
