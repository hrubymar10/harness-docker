#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/harness-versions.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/manifests"

cat > "$TEST_ROOT/bin/docker" <<'MOCK'
#!/bin/bash
set -euo pipefail
if [[ "$1" == run && "$2" == --rm && "$3" == --entrypoint && "$4" == cat \
  && "$6" == /opt/harness-docker/harness-versions ]]; then
  image=${5#harness-docker:}
  cat "$MOCK_MANIFESTS/$image"
elif [[ "$1" == inspect && "$2" == --format ]]; then
  printf '%s\n' "$MOCK_IMAGE_VERSION"
else
  exit 2
fi
MOCK
chmod +x "$TEST_ROOT/bin/docker"

cat > "$TEST_ROOT/bin/curl" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$MOCK_CURL_LOG"
[[ ! -e "$MOCK_CURL_FAIL" ]] || exit 22
case "$*" in
  *antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/*.json)
    printf '%s\n' '{"version":"1.6.4"}' ;;
  *claude-code-releases/latest*) echo 4.5.6 ;;
  *pypi.org/pypi/mistral-vibe/json*) echo '{"info":{"version":"0.7.8"}}' ;;
  *registry.npmjs.org/@openai%2fcodex/latest*) echo '{"version":"1.2.3"}' ;;
  *registry.npmjs.org/@earendil-works%2fpi-coding-agent/latest*) echo '{"version":"2.0.0"}' ;;
  *registry.npmjs.org/opencode-ai/latest*) echo '{"version":"3.1.0"}' ;;
  *) exit 22 ;;
esac
MOCK
chmod +x "$TEST_ROOT/bin/curl"

export PATH="$TEST_ROOT/bin:$PATH"
export MOCK_MANIFESTS="$TEST_ROOT/manifests"
export MOCK_CURL_LOG="$TEST_ROOT/curl.log"
export MOCK_CURL_FAIL="$TEST_ROOT/curl.fail"

generation_agent_container_id() { printf 'container-old'; }
# shellcheck disable=SC1091
source "$ROOT/bin/lib/harness-versions.sh"

assert_eq() {
  [[ "$1" == "$2" ]] || { printf "assertion failed:\n--- got ---\n%s\n--- want ---\n%s\n" "$1" "$2" >&2; exit 1; }
}

old_manifest=$'claude=2.1.0\ncodex=1.2.3\npi=0.8.0\nvibe=unknown\nopencode=1.0.0\nagy=1.6.3'
new_manifest=$'claude=2.1.0\ncodex=2.3.4\npi=0.9.0\nvibe=1.2.0\nopencode=1.0.0\nagy=1.6.3'
printf '%s\n' "$old_manifest" > "$MOCK_MANIFESTS/old"
printf '%s\n' "$new_manifest" > "$MOCK_MANIFESTS/new"

assert_eq "$(resolve_latest_harness_version agy)" '1.6.4'
case "$(uname -m)" in
  x86_64) agy_expected_arch=linux_amd64 ;;
  arm64|aarch64) agy_expected_arch=linux_arm64 ;;
  *) agy_expected_arch='' ;;
esac
if [[ -n "$agy_expected_arch" ]]; then
  grep -Fq "/manifests/${agy_expected_arch}.json" "$MOCK_CURL_LOG"
fi
assert_eq "$(harness_refresh_build_args testbuild | grep '^AGY_REFRESH=')" 'AGY_REFRESH=1.6.4'
: > "$MOCK_CURL_FAIL"
assert_eq "$(resolve_latest_harness_version agy || true)" ''
rm -f "$MOCK_CURL_FAIL"

assert_eq "$(harness_image_tag '/bad version')" 'v-bad-version'
export MOCK_IMAGE_VERSION='/bad version'
assert_eq "$(generation_harness_image old-generation)" 'harness-docker:v-bad-version'
assert_eq "$(read_harness_version_manifest harness-docker:new)" "$new_manifest"
if read_harness_version_manifest harness-docker:missing >/dev/null; then
  echo 'missing manifest unexpectedly succeeded' >&2
  exit 1
fi

expected_plain=$'* claude v2.1.0\n* codex v2.3.4\n* pi v0.9.0\n* vibe v1.2.0\n* opencode v1.0.0\n* agy v1.6.3'
assert_eq "$(print_harness_version_summary "$new_manifest")" "$expected_plain"

expected_diff=$'* claude v2.1.0 (Already up-to-date)\n* codex v1.2.3 -> v2.3.4\n* pi v0.8.0 -> v0.9.0\n* vibe (version unavailable)\n* opencode v1.0.0 (Already up-to-date)\n* agy v1.6.3 (Already up-to-date)'
assert_eq "$(print_harness_version_summary "$new_manifest" "$old_manifest")" "$expected_diff"

incompatible_new=$'claude=2.1.0\ncodex=2.3.4\npi=0.9.0\nvibe=1.2.0\nvibe.latest=1.3.0\nopencode=1.0.0\nagy=1.6.3\nagy.latest=1.7.0'
assert_eq "$(print_harness_version_summary "$incompatible_new" | grep vibe)" '* vibe v1.2.0 (latest v1.3.0 is not compatible)'
same_old=$'claude=2.1.0\ncodex=2.3.4\npi=0.9.0\nvibe=1.2.0\nopencode=1.0.0\nagy=1.6.3'
assert_eq "$(print_harness_version_summary "$incompatible_new" "$same_old" | grep vibe)" '* vibe v1.2.0 (latest v1.3.0 is not compatible)'
older_old=$'claude=2.1.0\ncodex=2.3.4\npi=0.9.0\nvibe=1.1.0\nopencode=1.0.0\nagy=1.6.3'
assert_eq "$(print_harness_version_summary "$incompatible_new" "$older_old" | grep vibe)" '* vibe v1.1.0 -> v1.2.0 (latest v1.3.0 is not compatible)'
assert_eq "$(print_harness_version_summary "$incompatible_new" "$older_old" | grep agy)" '* agy v1.6.3 (fallback pin; latest v1.7.0 available)'

empty_new=''
expected_unavailable=$'* claude (version unavailable)\n* codex (version unavailable)\n* pi (version unavailable)\n* vibe (version unavailable)\n* opencode (version unavailable)\n* agy (version unavailable)'
assert_eq "$(print_harness_version_summary "$empty_new")" "$expected_unavailable"

# A build keyed on a newer upstream release must never succeed with the old
# pin; only an unkeyed, unresolved, or equal-pin build may fall back.
for allowed in '' 'unresolved-1700000000.123' '1.6.3'; do
  "$ROOT/scripts/agy-fallback-allowed.sh" "$allowed" 1.6.3
done
for refused in '1.6.4' '1.7.0' 'unresolved'; do
  if "$ROOT/scripts/agy-fallback-allowed.sh" "$refused" 1.6.3; then
    echo "fallback unexpectedly allowed for AGY_REFRESH=$refused" >&2
    exit 1
  fi
done
grep -Fq 'COPY scripts/agy-fallback-allowed.sh /tmp/' "$ROOT/Dockerfile"
grep -Fq 'sh /tmp/agy-fallback-allowed.sh "$AGY_REFRESH" "$pin_version"' "$ROOT/Dockerfile"

echo 'harness version summary: ok'
