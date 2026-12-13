# shellcheck shell=bash

if [[ -z "${HARNESS_DOCKER_ROOT:-}" ]]; then
  HARNESS_DOCKER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fi

_GENERATION_POINTER="$HARNESS_DOCKER_ROOT/config/.current-generation"
_GENERATIONS_DIR="$HARNESS_DOCKER_ROOT/config/.generations"
_SESSION_HEARTBEAT_INTERVAL_SECONDS=15
_SESSION_HEARTBEAT_STALE_AFTER_SECONDS=60
_BUILDER_HEARTBEAT_INTERVAL_SECONDS=15
_BUILDER_HEARTBEAT_FILE=builder-start.hb

_valid_generation() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

generation_project_name() {
  local generation="$1"
  _valid_generation "$generation" || return 1
  printf '%s-g%s' "${HARNESS_COMPOSE_PROJECT_NAME:-harness-docker}" "$generation"
}

read_current_generation() {
  local generation
  [[ -f "$_GENERATION_POINTER" ]] || return 1
  IFS= read -r generation < "$_GENERATION_POINTER"
  _valid_generation "$generation" || return 1
  printf '%s' "$generation"
}

write_current_generation() {
  local generation="$1" tmp
  _valid_generation "$generation" || return 1
  mkdir -p "$(dirname "$_GENERATION_POINTER")"
  tmp=$(mktemp "${_GENERATION_POINTER}.tmp.XXXXXX")
  if ! printf '%s\n' "$generation" > "$tmp" || ! mv -f "$tmp" "$_GENERATION_POINTER"; then
    rm -f "$tmp"
    return 1
  fi
}

clear_current_generation() {
  rm -f "$_GENERATION_POINTER"
}

builder_heartbeat_file() {
  local generation="$1"
  _valid_generation "$generation" || return 1
  printf '%s/%s/%s' "$_GENERATIONS_DIR" "$generation" "$_BUILDER_HEARTBEAT_FILE"
}

# A generation being built and started matches every reaper condition until the
# pointer switches: it is not current yet and it has no session heartbeats, so
# a concurrent cleanup could compose it down mid-start. The builder heartbeat
# is a marker the reaper counts as a live session. It is written before the
# generation's Compose project can first exist and kept fresh by a background
# refresher while the start runs; the caller removes it right after the pointer
# switch, and if the controller dies the refresher dies with it, so the marker
# goes stale and a crashed start is still collected by the reaper.
# shellcheck disable=SC2016
_builder_heartbeat_script='
parent_pid="$1"
parent_start="$2"
file="$3"
interval="$4"
alive() {
  if [ -n "$parent_start" ]; then
    [ "$(ps -o lstart= -p "$parent_pid" 2>/dev/null)" = "$parent_start" ]
  else
    kill -0 "$parent_pid" 2>/dev/null
  fi
}
while alive; do
  sleep "$interval"
  alive || break
  # A removed marker means the caller switched the pointer or cleaned up; a
  # refresh must never recreate it.
  [ -f "$file" ] || exit 0
  touch "$file" 2>/dev/null || true
done
'

start_builder_heartbeat() {
  local generation="$1" file parent_start
  file=$(builder_heartbeat_file "$generation") || return 1
  # The same mkdir+touch pair races another process pruning the empty
  # per-generation directory (session-cleanup.sh does that for its own
  # heartbeats); recreate and retry a few times before giving up.
  local attempts=5
  while ((attempts--)); do
    mkdir -p "$_GENERATIONS_DIR/$generation" && touch "$file" && break
  done
  [[ -f "$file" ]] || return 1
  # A plain background child (not detached) keeps its pid in $! for the
  # caller; stdio onto /dev/null closes the inherited fds. Its lifetime is
  # governed by the parent-identity watch inside the script, so it also ends
  # when the controller is killed, and no shell exits behind it.
  BUILDER_HEARTBEAT_PID=""
  parent_start=$(ps -o lstart= -p "$$" 2>/dev/null) || true
  bash -c "$_builder_heartbeat_script" sh "$$" "$parent_start" "$file" \
    "$_BUILDER_HEARTBEAT_INTERVAL_SECONDS" >/dev/null 2>&1 </dev/null &
  BUILDER_HEARTBEAT_PID=$!
  return 0
}

stop_builder_heartbeat() {
  local generation="$1" file
  file=$(builder_heartbeat_file "$generation") || return 1
  if [[ -n "${BUILDER_HEARTBEAT_PID:-}" ]]; then
    kill "$BUILDER_HEARTBEAT_PID" 2>/dev/null || true
    wait "$BUILDER_HEARTBEAT_PID" 2>/dev/null || true
  fi
  rm -f "$file"
  rmdir "$_GENERATIONS_DIR/$generation" 2>/dev/null || true
  BUILDER_HEARTBEAT_PID=""
  return 0
}

generation_session_count() {
  local generation="$1" heartbeat count=0 now mtime age
  _valid_generation "$generation" || return 1
  now=$(date +%s)
  for heartbeat in "$_GENERATIONS_DIR/$generation"/*.hb; do
    [[ -f "$heartbeat" ]] || continue
    mtime=$(_heartbeat_mtime "$heartbeat") || continue
    age=$((now - mtime))
    ((age < _SESSION_HEARTBEAT_STALE_AFTER_SECONDS)) && ((count++)) || true
  done
  printf '%s' "$count"
}

generation_last_heartbeat_age() {
  local generation="$1" heartbeat now mtime newest="" age
  _valid_generation "$generation" || return 1
  now=$(date +%s)
  for heartbeat in "$_GENERATIONS_DIR/$generation"/*.hb; do
    [[ -f "$heartbeat" ]] || continue
    mtime=$(_heartbeat_mtime "$heartbeat") || continue
    [[ -n "$newest" && "$mtime" -le "$newest" ]] || newest="$mtime"
  done
  [[ -n "$newest" ]] || return 1
  age=$((now - newest))
  ((age >= 0)) || age=0
  printf '%s' "$age"
}

_heartbeat_mtime() {
  local heartbeat="$1" mtime
  mtime=$(stat -f '%m' "$heartbeat" 2>/dev/null) || true
  if [[ ! "$mtime" =~ ^[0-9]+$ ]]; then
    mtime=$(stat -c '%Y' "$heartbeat" 2>/dev/null) || return 1
  fi
  [[ "$mtime" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$mtime"
}

# Compose labels the images it builds with the project and service labels, so a
# container started by hand from a harness image with plain `docker run`
# inherits them. Only real Compose service containers additionally carry
# com.docker.compose.oneoff=False, so every container lookup filters on it: a
# stray image-labelled container can then never win the selection again.
compose_service_containers() {
  local project="$1" service="$2"
  docker ps \
    --filter "label=com.docker.compose.project=$project" \
    --filter "label=com.docker.compose.service=$service" \
    --filter 'label=com.docker.compose.oneoff=False' \
    --filter status=running \
    --format '{{.ID}}'
}

# Selects the generation's harness service container. More than one running
# match is ambiguous and fails loudly instead of guessing: the first hit used to
# be the stray image-labelled container, which broke every launch.
generation_agent_container_id() {
  local generation="$1" project ids id
  project=$(generation_project_name "$generation") || return 1
  ids=$(compose_service_containers "$project" harness)
  [[ -n "$ids" ]] || return 1
  id=$(printf '%s\n' "$ids" | head -n 1)
  if [[ "$ids" != "$id" ]]; then
    printf 'Error: multiple running harness containers for Compose project %s:\n%s\nStop the stray container(s) so exactly one remains.\n' \
      "$project" "$ids" >&2
    return 1
  fi
  printf '%s' "$id"
}

# Like compose_service_containers but includes stopped containers: a retired
# generation's service container can already be stopped when the reap runs, and
# its image is only readable while the container still exists.
compose_service_containers_all() {
  local project="$1" service="$2"
  docker ps -a \
    --filter "label=com.docker.compose.project=$project" \
    --filter "label=com.docker.compose.service=$service" \
    --filter 'label=com.docker.compose.oneoff=False' \
    --format '{{.ID}}'
}

# The generation's harness service container, stopped or running. Used by the
# reap so it can identify the image of a generation whose container has already
# stopped; launchers keep using the running-only lookup above.
generation_harness_container_id() {
  local generation="$1" project ids id
  project=$(generation_project_name "$generation") || return 1
  ids=$(compose_service_containers_all "$project" harness)
  [[ -n "$ids" ]] || return 1
  id=$(printf '%s\n' "$ids" | head -n 1)
  if [[ "$ids" != "$id" ]]; then
    printf 'Error: multiple harness containers for Compose project %s:\n%s\nStop the stray container(s) so exactly one remains.\n' \
      "$project" "$ids" >&2
    return 1
  fi
  printf '%s' "$id"
}

current_agent_container_id() {
  local generation container_id
  if [[ -n "${HARNESS_DOCKER_CONTAINER:-}" ]]; then
    docker inspect --format '{{.Id}}' "$HARNESS_DOCKER_CONTAINER"
    return
  fi
  generation=$(read_current_generation) || return 1
  container_id=$(generation_agent_container_id "$generation") || return 1
  [[ -n "$container_id" ]] || return 1
  printf '%s' "$container_id"
}

container_generation() {
  local container="$1" project prefix generation oneoff
  # Only a real Compose service container counts as a generation member: the
  # oneoff label is set on containers but not on the images they came from.
  oneoff=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.oneoff"}}' "$container" 2>/dev/null) || return 1
  [[ "$oneoff" == False ]] || return 1
  project=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$container" 2>/dev/null) || return 1
  prefix="${HARNESS_COMPOSE_PROJECT_NAME:-harness-docker}-g"
  [[ "$project" == "$prefix"* ]] || return 1
  generation="${project#"$prefix"}"
  _valid_generation "$generation" || return 1
  printf '%s' "$generation"
}

list_generations() {
  local current project prefix
  prefix="${HARNESS_COMPOSE_PROJECT_NAME:-harness-docker}-g"
  {
    current=$(read_current_generation 2>/dev/null) && printf '%s\n' "$current"
    # -a lists stopped containers too, so the reaper can collect a half-down
    # generation; the oneoff filter keeps hand-started strays out of it, which
    # also means a stray can never make gc compose down a generation.
    docker ps -a \
      --filter 'label=com.docker.compose.oneoff=False' \
      --filter 'label=com.docker.compose.project' \
      --format '{{.Label "com.docker.compose.project"}}' 2>/dev/null | while IFS= read -r project; do
        [[ "$project" == "$prefix"* ]] && printf '%s\n' "${project#"$prefix"}"
      done
  } | awk 'NF' | sort -u
}

# HARNESS_DOCKER_KEEP_IMAGES mirrors the SCCACHE switch: an explicit yes keeps
# the retired images, the default no removes them, and any other value warns
# once and behaves as no.
_keep_retired_generation_images() {
  case "${HARNESS_DOCKER_KEEP_IMAGES:-no}" in
    yes) return 0 ;;
    no) return 1 ;;
    *)
      echo "Warning: HARNESS_DOCKER_KEEP_IMAGES must be yes or no (got '${HARNESS_DOCKER_KEEP_IMAGES}'); treating it as no." >&2
      return 1 ;;
  esac
}

# Image ID for a tag, empty when the tag does not exist so a missing image
# never fails the reap.
_image_id() {
  docker image inspect --format '{{.Id}}' "$1" 2>/dev/null || true
}

# Image ID a container runs.
_container_image_id() {
  docker inspect --format '{{.Image}}' "$1" 2>/dev/null || true
}

# The retired image is removed unless the current generation or :latest still
# runs it. Comparing IDs, not tags, is what makes a same-version rebuild work:
# the rebuilt tag has moved to the new image while the old one is untagged.
_retired_image_is_removable() {
  local image_id="$1" current_image_id="$2" latest_image_id="$3"
  [[ -n "$image_id" ]] || return 1
  [[ -z "$current_image_id" || "$image_id" != "$current_image_id" ]] || return 1
  [[ -z "$latest_image_id" || "$image_id" != "$latest_image_id" ]] || return 1
}

# Remove a retired image by ID. The version tag is preferred while it still
# resolves to the same image; after a same-version rebuild it points at the new
# image, so the old, now untagged image is removed by its ID instead. A newer
# Compose may already have removed the image during `down --rmi local`, in
# which case there is nothing to do and no warning to print. An image that
# still carries any tag, including a user's, is left alone: removing it by ID
# would delete that last tag too. Never forced: an in-use refusal leaves the
# image and only warns.
_remove_retired_harness_image() {
  local image_id="$1" image_tag="$2" target tag_count
  [[ -n "$image_id" ]] || return 0
  [[ -n "$(_image_id "$image_id")" ]] || return 0
  if [[ -n "$image_tag" && "$(_image_id "$image_tag")" == "$image_id" ]]; then
    target="$image_tag"
  else
    tag_count=$(docker image inspect --format '{{len .RepoTags}}' "$image_id" 2>/dev/null) || tag_count=""
    [[ "$tag_count" == 0 ]] || return 0
    target="$image_id"
  fi
  docker rmi "$target" >/dev/null 2>&1 \
    || echo "Warning: could not remove retired harness image $target; leaving it in place." >&2
}

reap_retired_generations() {
  local current generation project session_count rc=0
  local container image_id image_tag current_container current_image_id=""
  local latest_image_id="" ids_loaded=false
  local remove_images=false
  local -a down_args
  down_args=(down)
  current=$(read_current_generation 2>/dev/null) || current=""
  if _keep_retired_generation_images; then
    :
  else
    remove_images=true
    # `--rmi local` removes the Compose-built filter-proxy image and may also
    # remove the harness image, because newer Compose selects images by the
    # project label they inherit; the ID-aware removal below covers whatever is
    # left.
    down_args=(down --rmi local)
  fi
  while IFS= read -r generation; do
    [[ -n "$generation" ]] || continue
    [[ "$generation" == "$current" ]] && continue
    session_count=$(generation_session_count "$generation")
    [[ "$session_count" =~ ^[0-9]+$ ]] || session_count=0
    ((session_count == 0)) || continue
    project=$(generation_project_name "$generation") || continue
    image_id=""
    image_tag=""
    if [[ "$remove_images" == true ]]; then
      container=$(generation_harness_container_id "$generation" 2>/dev/null) || container=""
      if [[ -n "$container" ]]; then
        image_id=$(_container_image_id "$container")
        image_tag=$(container_harness_image_tag "$container") || image_tag=""
      fi
      # Resolve the current and latest image IDs only once a retired image is
      # actually being considered, so a reap with nothing to collect makes no
      # extra container or image lookups.
      if [[ -n "$image_id" && "$ids_loaded" != true ]]; then
        ids_loaded=true
        if [[ -n "$current" ]]; then
          current_container=$(generation_harness_container_id "$current" 2>/dev/null) || current_container=""
          [[ -z "$current_container" ]] || current_image_id=$(_container_image_id "$current_container")
        fi
        latest_image_id=$(_image_id harness-docker:latest)
      fi
    fi
    if docker compose -p "$project" -f "$HARNESS_DOCKER_ROOT/docker-compose.yml" "${down_args[@]}"; then
      if _retired_image_is_removable "$image_id" "$current_image_id" "$latest_image_id"; then
        _remove_retired_harness_image "$image_id" "$image_tag"
      fi
      rm -f "$_GENERATIONS_DIR/$generation"/*.hb
      rmdir "$_GENERATIONS_DIR/$generation" 2>/dev/null || true
    else
      rc=1
    fi
  done < <(list_generations)
  return "$rc"
}

# generation_harness_image lives in harness-versions.sh. A detached reap sources
# only this file, so load it here; the guard stops this file from sourcing it
# again, and the controller's own unconditional second source is harmless when
# it follows. BASH_SOURCE is empty when zsh sources this library for a syntax
# check, so fall back to the checkout root it exports.
if ! command -v generation_harness_image >/dev/null 2>&1; then
  # shellcheck source=bin/lib/harness-versions.sh
  if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/harness-versions.sh"
  elif [[ -n "${HARNESS_DOCKER_ROOT:-}" ]]; then
    source "$HARNESS_DOCKER_ROOT/bin/lib/harness-versions.sh"
  fi
fi
