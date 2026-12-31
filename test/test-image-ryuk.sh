#!/bin/bash
# Testcontainers' Ryuk cleanup container needs the Docker socket bind-mounted,
# which the filter proxy strips from container creates by design, so Ryuk
# would start without its socket and fail. The image disables it and
# docs/security.md documents the leftover-container cleanup.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dockerfile="$ROOT/Dockerfile"

grep -Fxq 'ENV TESTCONTAINERS_RYUK_DISABLED=true' "$dockerfile" || {
  echo 'missing ENV TESTCONTAINERS_RYUK_DISABLED=true' >&2; exit 1; }
if grep -Fq 'TESTCONTAINERS_RYUK_DISABLED' "$ROOT/docker-compose.yml"; then
  echo 'Ryuk must be disabled by the image, not only in compose' >&2; exit 1
fi
grep -Fq 'org.testcontainers=true' "$ROOT/docs/security.md" || {
  echo 'security.md must document the leftover-container cleanup' >&2; exit 1; }
echo 'image ryuk: ok'
