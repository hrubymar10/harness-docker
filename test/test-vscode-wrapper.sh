#!/bin/bash
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d); source "$ROOT/test/fixture-root.sh"; make_fixture_root
POINTER="$ROOT/config/.current-generation"
restore() {
  local i
  # Kill repeatedly: a detached process can fork just as the previous scan
  # ran. The launcher's detached watchdog and retired reaper carry the temp
  # tree in their command line; wait until no matching process is left.
  for ((i = 0; i < 100; i++)); do
    pkill -KILL -f "$TMP/" 2>/dev/null || true
    pgrep -f "$TMP/" >/dev/null 2>&1 || break
    sleep 0.05
  done
  # A writer racing a scan can recreate an entry while the tree is removed;
  # retry until it stays gone instead of failing on "Directory not empty".
  for ((i = 0; i < 40; i++)); do
    pkill -KILL -f "$TMP/" 2>/dev/null || true
    rm -rf "$TMP" 2>/dev/null || true
    [[ ! -e "$TMP" ]] && break
    sleep 0.05
  done
}
trap restore EXIT
mkdir -p "$TMP/bin"
for harness in codex pi vibe opencode agy; do
  cp "$ROOT/bin/$harness-docker-vscode-wrapper" "$TMP/bin/"
  cat > "$TMP/bin/$harness-docker" <<'EOF'
#!/bin/bash
printf '%s:' "$(basename "$0")" >> "$LOG"; printf '%s|' "$@" >> "$LOG"; printf '\n' >> "$LOG"
EOF
  chmod +x "$TMP/bin/$harness-docker" "$TMP/bin/$harness-docker-vscode-wrapper"
  LOG="$TMP/log" "$TMP/bin/$harness-docker-vscode-wrapper" --one 'two words'
  grep -Fq "$harness-docker:--one|two words|" "$TMP/log"
done

mkdir -p "$TMP/work"; cat > "$TMP/bin/docker" <<'EOF'
#!/bin/bash
printf '%q ' "$@" >> "$LOG"; printf '\n' >> "$LOG"
case "$1" in
  info) ;;
  ps) echo cid ;;
  inspect)
    if [[ "$*" == *State.Status* ]]; then echo running
    elif [[ "$*" == *com.docker.compose.oneoff* ]]; then echo False
    elif [[ "$*" == *com.docker.compose.project* ]]; then echo harness-docker-gmanual
    else echo "$MOUNT"
    fi
    ;;
  exec) [[ "$*" == *'echo "$#"'* ]] && echo 0 || echo stream ;;
esac
EOF
chmod +x "$TMP/bin/docker"
printf 'manual\n' > "$POINTER"
(cd "$TMP/work"; PATH="$TMP/bin:$PATH" LOG="$TMP/log2" MOUNT="$TMP" HARNESS_DOCKER_SKIP_UPDATE_CHECK=1 "$ROOT/bin/claude-docker-vscode-wrapper" /host/claude --output-format stream-json > "$TMP/out")
grep -Eq 'exec -i .*CLAUDE_SESSION_ID=.* claude-session --output-format stream-json' "$TMP/log2"
if grep -q 'exec -it' "$TMP/log2"; then exit 1; fi
if grep -q '/host/claude' "$TMP/log2"; then exit 1; fi
grep -q stream "$TMP/out"
echo 'vscode wrappers: ok'
