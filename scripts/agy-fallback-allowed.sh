#!/bin/sh
# Whether the Antigravity CLI install may fall back to its pinned release when
# the release manifest cannot be fetched or parsed. A build keyed on a newer
# upstream version (AGY_REFRESH) must not succeed with the older pin, because
# Docker would cache that layer under the new key and keep the stale CLI.
# Usage: agy-fallback-allowed.sh <agy-refresh> <pin-version>
set -eu
refresh=${1:-}
pin=${2:-}
case "$refresh" in
  ''|unresolved-*|"$pin") exit 0 ;;
  *) exit 1 ;;
esac
