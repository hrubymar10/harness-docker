#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

PASS=0
FAIL=0
ok()   { echo "  PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
FAKE_DOCKER="$TMP_ROOT/docker-real"
WRAPPER="$TMP_ROOT/docker"
LOG="$TMP_ROOT/docker.log"

cat > "$FAKE_DOCKER" <<'EOF'
#!/bin/bash
set -euo pipefail
printf 'DOCKER_BUILDKIT=%s|' "${DOCKER_BUILDKIT:-unset}" >> "${FAKE_DOCKER_LOG:?}"
printf '%q ' "$@" >> "$FAKE_DOCKER_LOG"
printf '\n' >> "$FAKE_DOCKER_LOG"
EOF
chmod +x "$FAKE_DOCKER"
sed "s|/usr/libexec/docker-real/docker|$FAKE_DOCKER|g" \
  "$ROOT/scripts/docker-wrapper.sh" > "$WRAPPER"
chmod +x "$WRAPPER"
export FAKE_DOCKER_LOG="$LOG"

echo
echo "═══ docker build wrapper ═══"

DOCKER_BUILDKIT=1 "$WRAPPER" build --tag project:test . 2> "$TMP_ROOT/build.err"
if grep -Fqx 'DOCKER_BUILDKIT=1|build --tag project:test . ' "$LOG" \
  && [[ ! -s "$TMP_ROOT/build.err" ]]; then
  ok "build is forwarded without changing BuildKit mode"
else
  fail "build was changed or unexpectedly warned"
fi

"$WRAPPER" buildx build --tag project:test . 2> "$TMP_ROOT/buildx.err"
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|buildx build --tag project:test . ' \
  && [[ ! -s "$TMP_ROOT/buildx.err" ]]; then
  ok "buildx is forwarded without warning for project images"
else
  fail "buildx was blocked or unexpectedly warned"
fi

warning_cases=(
  'build --tag claude-docker:test .'
  'build -t codex-docker:test .'
  'buildx build --tag=pi-docker:test .'
  'buildx build -tvibe-docker:test .'
  'build --tag opencode-docker:test .'
  'build --tag agy-docker:test .'
)
for command_line in "${warning_cases[@]}"; do
  read -r -a args <<< "$command_line"
  "$WRAPPER" "${args[@]}" 2> "$TMP_ROOT/warning.err"
  image_name=$(printf '%s\n' "$command_line" | grep -oE '(claude|codex|pi|vibe|opencode|agy)-docker')
  if grep -Fq "overwrites a sandbox's own image" "$TMP_ROOT/warning.err" \
    && grep -Fq "$image_name" "$TMP_ROOT/warning.err"; then
    ok "warns and proceeds for $image_name"
  else
    fail "missing sandbox-image warning for $command_line"
  fi
done

"$WRAPPER" build -t claude-docker-helper:test . 2> "$TMP_ROOT/lookalike.err"
"$WRAPPER" build -t localhost:5000/claude-docker:test . 2> "$TMP_ROOT/registry.err"
if [[ ! -s "$TMP_ROOT/lookalike.err" && ! -s "$TMP_ROOT/registry.err" ]]; then
  ok "lookalike and registry-qualified repositories do not warn"
else
  fail "warning matched a non-sandbox repository"
fi

"$WRAPPER" ps
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|ps '; then
  ok "existing allowlisted commands remain unchanged"
else
  fail "existing allowlisted command was not forwarded"
fi

"$WRAPPER" rmi project:old
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|rmi project:old '; then
  ok "rmi is forwarded"
else
  fail "rmi was not forwarded"
fi

"$WRAPPER" rm harness-session-1
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|rm harness-session-1 '; then
  ok "rm is forwarded"
else
  fail "rm was not forwarded"
fi

"$WRAPPER" update --cpus 8 harness-session-1
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|update --cpus 8 harness-session-1 '; then
  ok "update is forwarded"
else
  fail "update was not forwarded"
fi

echo
echo "═══ docker image subcommands ═══"

"$WRAPPER" image ls --filter dangling=true --all
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|image ls --filter dangling=true --all '; then
  ok "image ls is forwarded"
else
  fail "image ls was not forwarded"
fi

"$WRAPPER" image list
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|image list '; then
  ok "image list is forwarded"
else
  fail "image list was not forwarded"
fi

"$WRAPPER" image inspect project:test
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|image inspect project:test '; then
  ok "image inspect is forwarded"
else
  fail "image inspect was not forwarded"
fi

"$WRAPPER" image history project:test
if tail -n 1 "$LOG" | grep -Fqx 'DOCKER_BUILDKIT=unset|image history project:test '; then
  ok "image history is forwarded"
else
  fail "image history was not forwarded"
fi

blocked_image_cases=(
  'image rm project:test'
  'image prune -af'
  'image build -t project:test .'
  'image push project:test'
  'image tag project:test project:alias'
  'image save project:test -o /tmp/x.tar'
  'image load -i /tmp/x.tar'
  'image import /tmp/x.tar project:imported'
)
for command_line in "${blocked_image_cases[@]}"; do
  read -r -a args <<< "$command_line"
  if "$WRAPPER" "${args[@]}" 2> "$TMP_ROOT/image-blocked.err"; then
    fail "$command_line was forwarded"
  elif grep -Fq 'docker image is blocked' "$TMP_ROOT/image-blocked.err" \
    && grep -Fq "'docker image' only for: ls list inspect history" "$TMP_ROOT/image-blocked.err"; then
    ok "blocked image subcommand stays blocked: $command_line"
  else
    fail "blocked image subcommand printed no reason: $command_line"
  fi
done

# The bare group and an unknown subcommand stay blocked too.
if "$WRAPPER" image 2> "$TMP_ROOT/image-blocked.err"; then
  fail "bare docker image was forwarded"
elif grep -Fq 'docker image is blocked' "$TMP_ROOT/image-blocked.err"; then
  ok "bare image group stays blocked"
else
  fail "bare image group printed no reason"
fi

if "$WRAPPER" system prune -af 2> "$TMP_ROOT/blocked.err"; then
  fail "system prune was forwarded"
elif grep -Fq 'docker system is blocked' "$TMP_ROOT/blocked.err"; then
  ok "commands outside the allowlist stay blocked"
else
  fail "blocked command printed no reason"
fi

echo
echo "═══════════════════════════════"
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] && echo "ALL TESTS PASSED" || { echo "SOME TESTS FAILED"; exit 1; }
