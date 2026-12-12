#!/bin/bash
# The config/.env loaders (launch.sh and harness-docker-ctrl) read upper-case
# keys and the proxy keys only. They must classify letters without ranges,
# which match the wrong case under some locale collations (macOS bash 3.2).
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/launcher-env.sh
source "$ROOT/test/launcher-env.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/root/config"
cat > "$TMP/root/config/.env" <<'ENV'
EXTRA_PACKAGES=curl
AWS_AI_PROXY_URL=http://aws.invalid
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=a/b
http_proxy=http://proxy.invalid
lower_key=nope
Mixed_Key=nope
ENV

# A locale that is not installed falls back to the C locale, which still checks
# the plain case; the collating locales below exercise the ranges where present.
for locale_name in C en_US.UTF-8 en_US.ISO8859-1 cs_CZ.UTF-8; do
  for loader in launch ctrl; do
    out=$(
      export LC_ALL="$locale_name"
      unset EXTRA_PACKAGES AWS_AI_PROXY_URL GIT_PROTECTED_BRANCH_EXEMPT_REPOS http_proxy lower_key Mixed_Key
      if [[ "$loader" == launch ]]; then
        # shellcheck source=bin/lib/launch.sh
        source "$ROOT/bin/lib/launch.sh"
        HARNESS_DOCKER_ROOT="$TMP/root"
        _load_harness_env
      else
        CONFIG_DIR="$TMP/root/config"
        die() { echo "$*" >&2; exit 1; }
        eval "$(sed -n '/^normalize_env_key() {/,/^}/p;/^_hd_fwd_names=/,/^load_env_file() {/p' "$ROOT/bin/harness-docker-ctrl" | sed '$d')"
        eval "$(sed -n '/^load_env_file() {/,/^}/p' "$ROOT/bin/harness-docker-ctrl")"
        load_env_file
      fi
      printf '%s|%s|%s|%s|%s|%s\n' "${EXTRA_PACKAGES-unset}" "${AWS_AI_PROXY_URL-unset}" "${GIT_PROTECTED_BRANCH_EXEMPT_REPOS-unset}" \
        "${http_proxy-unset}" "${lower_key-unset}" "${Mixed_Key-unset}"
    ) 2>"$TMP/err"
    [[ "$out" == 'curl|http://aws.invalid|a/b|http://proxy.invalid|unset|unset' ]] || { echo "$loader loader under $locale_name: $out" >&2; exit 1; }
    [[ ! -s "$TMP/err" ]] || { echo "$loader loader under $locale_name wrote: $(cat "$TMP/err")" >&2; exit 1; }
  done
done
echo "env loaders: ok"
