# shellcheck shell=bash

_HARNESS_VERSION_NAMES=(claude codex pi vibe opencode agy)
_HARNESS_VERSION_MANIFEST=/opt/harness-docker/harness-versions

# Latest upstream release of one harness, printed on stdout; empty when it
# cannot be resolved (offline, registry error, missing tool). Used only as a
# build cache key. Needs only curl on the host (npm is not used): the npm
# registry, PyPI, the Claude Code release feed and the Antigravity CLI release
# manifest answer over HTTP, and the JSON is read with jq or, when that is
# missing, python3. Every lookup is bounded to ten seconds so an offline or
# captive-portal host falls back quickly. The Claude key is the `latest`
# release because install.sh with no argument installs that release. Package
# names must match the ones the Dockerfile installs.
_harness_json_field() {
  local field="$1"
  if command -v jq >/dev/null 2>&1; then jq -r ".$field // empty" 2>/dev/null
  else python3 -c 'import json, sys
d = json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d = d[k]
print(d)' "$field" 2>/dev/null; fi
}

resolve_latest_harness_version() {
  local name="$1" out="" registry=https://registry.npmjs.org manifest_arch=""
  case "$name" in
    claude) out=$(curl -fsS --max-time 10 https://downloads.claude.ai/claude-code-releases/latest 2>/dev/null) ;;
    codex) out=$(curl -fsS --max-time 10 "$registry/@openai%2fcodex/latest" 2>/dev/null | _harness_json_field version) ;;
    pi) out=$(curl -fsS --max-time 10 "$registry/@earendil-works%2fpi-coding-agent/latest" 2>/dev/null | _harness_json_field version) ;;
    opencode) out=$(curl -fsS --max-time 10 "$registry/opencode-ai/latest" 2>/dev/null | _harness_json_field version) ;;
    vibe) out=$(curl -fsS --max-time 10 https://pypi.org/pypi/mistral-vibe/json 2>/dev/null | _harness_json_field info.version) ;;
    agy)
      case "$(uname -m)" in
        x86_64) manifest_arch=linux_amd64 ;;
        arm64|aarch64) manifest_arch=linux_arm64 ;;
      esac
      if [[ -n "$manifest_arch" ]]; then
        out=$(curl -fsS --max-time 10 "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/${manifest_arch}.json" 2>/dev/null | _harness_json_field version)
      fi ;;
  esac
  out=$(printf '%s' "$out" | head -n 1)
  [[ "$out" =~ ^[0-9A-Za-z][0-9A-Za-z._+-]*$ ]] || out=""
  printf '%s' "$out"
}

# Print one NAME=VALUE per line that keys each harness install: its resolved
# latest version, or, when that cannot be resolved, a value unique to this
# build so the harness reinstalls as it did before keys existed. A notice for
# each fallback goes to stderr.
harness_refresh_build_args() {
  local build_id="${1:-}" name arg latest
  for name in claude:CC codex:CODEX pi:PI vibe:VIBE opencode:OPENCODE agy:AGY; do
    arg="${name#*:}_REFRESH"
    latest=$(resolve_latest_harness_version "${name%%:*}")
    if [[ -z "$latest" ]]; then
      echo "Could not resolve the latest ${name%%:*} version; reinstalling it for this build." >&2
      latest="unresolved-$build_id"
    fi
    printf '%s=%s\n' "$arg" "$latest"
  done
}

harness_image_tag() {
  printf '%s' "$1" | sed 's/[^A-Za-z0-9_.-]/-/g; s/^[.-]/v&/'
}

# The harness image a container runs, taken from its version label.
container_harness_image_tag() {
  local container="$1" version tag
  [[ -n "$container" ]] || return 1
  version=$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$container" 2>/dev/null) || return 1
  [[ -n "$version" ]] || return 1
  tag=$(harness_image_tag "$version")
  printf 'harness-docker:%s' "$tag"
}

generation_harness_image() {
  local generation="$1" container
  container=$(generation_agent_container_id "$generation") || return 1
  container_harness_image_tag "$container"
}

_manifest_version() {
  local manifest="$1" name="$2"
  awk -F= -v name="$name" '$1 == name { print substr($0, length(name) + 2); exit }' <<< "$manifest"
}

read_harness_version_manifest() {
  local image="$1" manifest name version
  manifest=$(docker run --rm --entrypoint cat "$image" "$_HARNESS_VERSION_MANIFEST" 2>/dev/null) || return 1
  for name in "${_HARNESS_VERSION_NAMES[@]}"; do
    version=$(_manifest_version "$manifest" "$name")
    [[ -n "$version" ]] || return 1
  done
  printf '%s\n' "$manifest"
}

# A "<name>.latest" manifest entry records a newer upstream release that the
# image could not install, such as one without a wheel for its platform.
print_harness_version_summary() {
  local new_manifest="$1" old_manifest="${2:-}" name new_version old_version latest note
  # A `.latest` entry means the build wanted a newer release and could not
  # install it (Vibe), or the Antigravity CLI install fell back to its pinned
  # release while upstream has a newer one; the wording tells the two apart.
  for name in "${_HARNESS_VERSION_NAMES[@]}"; do
    new_version=$(_manifest_version "$new_manifest" "$name")
    old_version=$(_manifest_version "$old_manifest" "$name")
    latest=$(_manifest_version "$new_manifest" "$name.latest")
    note=""
    if [[ -n "$latest" ]]; then
      if [[ "$name" == agy ]]; then note=" (fallback pin; latest v$latest available)"
      else note=" (latest v$latest is not compatible)"; fi
    fi
    if [[ -z "$new_version" || "$new_version" == unknown ]] \
      || [[ -n "$old_manifest" && "$old_version" == unknown ]]; then
      printf '* %s (version unavailable)%s\n' "$name" "$note"
    elif [[ -z "$old_manifest" ]]; then
      printf '* %s v%s%s\n' "$name" "$new_version" "$note"
    elif [[ "$old_version" == "$new_version" ]]; then
      printf '* %s v%s%s\n' "$name" "$new_version" "${note:- (Already up-to-date)}"
    else
      printf '* %s v%s -> v%s%s\n' "$name" "$old_version" "$new_version" "$note"
    fi
  done
}
