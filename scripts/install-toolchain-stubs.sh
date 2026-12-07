#!/bin/bash
set -euo pipefail

# Install stub commands for a language toolchain that is off.
# Usage: install-toolchain-stubs.sh <out-root> <command>...
# Writes <out-root>/usr/local/lib/harness-docker/toolchain-stub and symlinks each
# command to it in <out-root>/usr/local/bin, except a command that is already on
# PATH. A toolchain that came from EXTRA_PACKAGES (an Alpine cargo, say) is left
# alone: the stub in /usr/local/bin would otherwise hide it.

OUT="${1:?Usage: install-toolchain-stubs.sh <out-root> <command>...}"
shift
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

mkdir -p "$OUT/usr/local/bin" "$OUT/usr/local/lib/harness-docker"
install -m 0755 "$HERE/toolchain-stub.sh" "$OUT/usr/local/lib/harness-docker/toolchain-stub"
for cmd in "$@"; do
  if command -v "$cmd" >/dev/null 2>&1; then
    echo "Keeping existing $(command -v "$cmd"); no stub for $cmd"
  else
    ln -sf ../lib/harness-docker/toolchain-stub "$OUT/usr/local/bin/$cmd"
  fi
done
