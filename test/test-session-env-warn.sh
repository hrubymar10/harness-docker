#!/bin/bash
# The Claude launcher warns, and only warns, about an oversized session-env file.
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d); source "$ROOT/test/fixture-root.sh"; make_fixture_root
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/work/project"; printf 'manual\n' > "$ROOT/config/.current-generation"
cat > "$TMP/bin/docker" <<'EOD'
#!/bin/bash
printf '%q ' "$@" >> "$LOG"; printf '\n' >> "$LOG"
case "$1" in
  info) ;;
  ps) [[ "$*" == *'service=harness'* ]] && echo cid-pinned ;;
  inspect)
    case "$*" in
      *State.Status*) echo running ;;
      *Config.Env*) ;;
      *com.docker.compose.oneoff*) echo False ;;
      *com.docker.compose.project*) echo harness-docker-gmanual ;;
      *) echo "$MOUNT" ;;
    esac ;;
  exec)
    if [[ "$*" == *'echo "$#"'* ]]; then echo 0
    elif [[ "$*" == *HARNESS_DOCKER_RUN_COMMAND* ]]; then :
    elif [[ "$*" == *-session* && "$*" != *'sh -c'* ]]; then echo harness-mock
    fi ;;
  compose) ;;
  *) exit 2 ;;
esac
EOD
chmod +x "$TMP/bin/docker"
export PATH="$TMP/bin:$PATH" LOG="$TMP/log" MOUNT="$TMP/work" HARNESS_DOCKER_SKIP_UPDATE_CHECK=1 HARNESS_DOCKER_USER=tester
unset SSH_AUTH_SOCK HARNESS_DOCKER_SESSION_ENV_WARN_BYTES
CFG="$TMP/claude"; export CLAUDE_CONFIG_DIR="$CFG"
launch() { (cd "$TMP/work/project"; "$ROOT/bin/${launcher:-claude}-docker" --version 2>"$TMP/err" >/dev/null); }

# No session-env directory: silent.
launch; [[ ! -s "$TMP/err" ]]

mkdir -p "$CFG/session-env/abc" "$CFG/session-env/def"
head -c 70000 /dev/zero | tr '\0' 'x' > "$CFG/session-env/abc/big.sh"
printf 'export A=1\n' > "$CFG/session-env/def/small.sh"
head -c 70000 /dev/zero | tr '\0' 'x' > "$CFG/session-env/abc/big.txt"
before=$(cd "$CFG" && find . -type f -exec wc -c {} + | sort)

# A big file warns with its path and size; a small one and a non-.sh file do not.
launch
[[ $(wc -l < "$TMP/err") -eq 1 ]]
grep -Fq "$CFG/session-env/abc/big.sh is 70000 bytes" "$TMP/err"
grep -Fq 'a SessionStart hook probably appends its lines on every start; clean the file or fix the hook' "$TMP/err"
if grep -Fq 'small.sh' "$TMP/err" || grep -Fq 'big.txt' "$TMP/err"; then exit 1; fi
grep -q 'cid-pinned claude-session' "$LOG"
[[ "$(cd "$CFG" && find . -type f -exec wc -c {} + | sort)" == "$before" ]]

# The threshold is overridable; an invalid one falls back to the default.
HARNESS_DOCKER_SESSION_ENV_WARN_BYTES=80000 launch; [[ ! -s "$TMP/err" ]]
HARNESS_DOCKER_SESSION_ENV_WARN_BYTES=100 launch
if grep -Fq small.sh "$TMP/err"; then exit 1; fi
HARNESS_DOCKER_SESSION_ENV_WARN_BYTES=5 launch
grep -Fq "$CFG/session-env/def/small.sh is 11 bytes (over 5)" "$TMP/err"
for bad in 0 -5 abc 1.5 '' ' 10' 99999999999999999999; do
  HARNESS_DOCKER_SESSION_ENV_WARN_BYTES="$bad" launch
  grep -Fq 'big.sh is 70000 bytes (over 65536)' "$TMP/err"
  if grep -Fq 'small.sh' "$TMP/err"; then exit 1; fi
done

# Command mode and other harnesses stay silent, and the launch still succeeds.
(cd "$TMP/work/project"; HARNESS_DOCKER_RUN_COMMAND='true' HARNESS_DOCKER_CWD="$TMP/work/project" "$ROOT/bin/claude-docker" 2>"$TMP/err" >/dev/null) || true
if grep -Fq 'SessionStart' "$TMP/err"; then exit 1; fi
launcher=codex launch; [[ ! -s "$TMP/err" ]]
# An unreadable directory never fails the launch.
chmod 000 "$CFG/session-env"; launch || { chmod 755 "$CFG/session-env"; exit 1; }; chmod 755 "$CFG/session-env"

echo 'session-env warning: ok'
