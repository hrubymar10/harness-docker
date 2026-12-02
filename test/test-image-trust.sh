#!/bin/bash
# Image trust-store freshness: package upgrades re-run on every refresh and
# Vibe uses the OS store instead of its own certifi bundle.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dockerfile="$ROOT/Dockerfile"

refresh_line=$(grep -n '^ARG HARNESS_REFRESH=' "$dockerfile" | cut -d: -f1 || true)
upgrade_line=$(grep -n '^RUN apk upgrade --no-cache$' "$dockerfile" | cut -d: -f1 || true)
last_cli_line=$(grep -n 'claude.ai/install.sh' "$dockerfile" | head -n 1 | cut -d: -f1 || true)
[[ $(grep -c '^ARG HARNESS_REFRESH=' "$dockerfile") == 1 ]] || {
  echo 'HARNESS_REFRESH must be declared exactly once' >&2; exit 1; }
[[ -n "$refresh_line" && -n "$upgrade_line" && -n "$last_cli_line" ]] || {
  echo 'missing HARNESS_REFRESH, apk upgrade, or the last CLI install' >&2; exit 1; }
((last_cli_line < refresh_line && refresh_line < upgrade_line)) || {
  echo 'apk upgrade must follow the CLI installs so it never invalidates them' >&2; exit 1; }
grep -q '^ENV VIBE_ENABLE_SYSTEM_TRUST_STORE=true$' "$dockerfile" || {
  echo 'Vibe must use the OS trust store' >&2; exit 1; }
echo 'image trust store: ok'
