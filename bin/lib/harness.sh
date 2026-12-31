# shellcheck shell=bash
# Table fields are consumed by the shared launcher after this file is sourced.
# shellcheck disable=SC2034

harness_version() {
  local root="${HARNESS_DOCKER_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
  git -C "$root" describe --tags --always --dirty
}

harness_from_launcher() {
  local launcher
  launcher=$(basename "$1")
  launcher=${launcher%-vscode-wrapper}
  launcher=${launcher%-docker}
  case "$launcher" in
    claude|codex|pi|vibe|opencode|agy) printf '%s' "$launcher" ;;
    *) return 1 ;;
  esac
}

# The state-directory variables of the harnesses that promise a shared home,
# one per line: those whose HARNESS_EXTRA_FEATURES hold a *_home_shared
# feature. The container runs them against the directory the launcher mounts,
# so a forwarded value would point the harness elsewhere. Runs in a subshell so
# the caller's harness table is left alone.
harness_shared_home_env_names() {
  (
    local harness feature
    for harness in claude codex pi vibe opencode agy; do
      load_harness_spec "$harness"
      for feature in ${HARNESS_EXTRA_FEATURES[@]+"${HARNESS_EXTRA_FEATURES[@]}"}; do
        [[ "$feature" == *_home_shared ]] || continue
        printf '%s\n' "${HARNESS_STATE_DIR_ENVS[@]}"
        break
      done
    done
  ) | sort -u
}

load_harness_spec() {
  HARNESS="${1:-}"
  # Features only this harness's launcher has, printed after the common ones by the feature probe.
  HARNESS_EXTRA_FEATURES=()
  case "$HARNESS" in
    claude)
      HARNESS_BINARY=claude
      HARNESS_SESSION_ENV=CLAUDE_SESSION_ID
      HARNESS_SESSION_WRAPPER=claude-session
      HARNESS_LAUNCH_FLAGS=(--dangerously-skip-permissions)
      HARNESS_NOTIFIER=claude-notifier
      HARNESS_STATE_DIR_ENVS=(CLAUDE_CONFIG_DIR)
      HARNESS_STATE_DIR_SUFFIXES=('')
      # The container mounts the host's Claude configuration directory at the same path and runs with CLAUDE_CONFIG_DIR set to it, so
      # a session made here is in the host's projects directory and one made there can be continued here.
      HARNESS_EXTRA_FEATURES=(claude_home_shared)
      ;;
    codex)
      HARNESS_BINARY=codex
      # The npm entry is a script whose shebang resolves its interpreter
      # through PATH. With the mise shims on PATH, a trusted project that pins
      # that interpreter would run the harness on the project's interpreter,
      # so the session starts the entry through the image's own one. The
      # interpreter is unset for a command run, which keeps the session PATH.
      HARNESS_INTERPRETER=/usr/bin/node
      HARNESS_SESSION_ENV=CODEX_SESSION_ID
      HARNESS_SESSION_WRAPPER=codex-session
      # The shared CODEX_HOME holds the host's app-server daemon binary and
      # socket, neither of which works from the container.
      HARNESS_LAUNCH_FLAGS=(--dangerously-bypass-approvals-and-sandbox --no-daemon)
      HARNESS_NOTIFIER=codex-notifier
      HARNESS_STATE_DIR_ENVS=(CODEX_HOME)
      HARNESS_STATE_DIR_SUFFIXES=('')
      # CODEX_HOME is mounted at the same path on the host and in the container.
      # A warm app-server may trust the host auth.json stamp only with this feature.
      HARNESS_EXTRA_FEATURES=(codex_home_shared)
      ;;
    pi)
      HARNESS_BINARY=pi
      # Like codex, the npm entry resolves its interpreter through the shebang;
      # see the codex entry above.
      HARNESS_INTERPRETER=/usr/bin/node
      HARNESS_SESSION_ENV=PI_SESSION_ID
      HARNESS_SESSION_WRAPPER=pi-session
      HARNESS_LAUNCH_FLAGS=()
      HARNESS_NOTIFIER=pi-notifier
      HARNESS_STATE_DIR_ENVS=(PI_CODING_AGENT_DIR)
      HARNESS_STATE_DIR_SUFFIXES=('')
      ;;
    vibe)
      HARNESS_BINARY=vibe
      HARNESS_SESSION_ENV=VIBE_SESSION_ID
      HARNESS_SESSION_WRAPPER=vibe-session
      HARNESS_LAUNCH_FLAGS=(--yolo)
      HARNESS_NOTIFIER=vibe-notifier
      HARNESS_STATE_DIR_ENVS=(VIBE_HOME)
      HARNESS_STATE_DIR_SUFFIXES=('')
      ;;
    opencode)
      HARNESS_BINARY=opencode
      HARNESS_SESSION_ENV=OPENCODE_SESSION_ID
      HARNESS_SESSION_WRAPPER=opencode-session
      HARNESS_LAUNCH_FLAGS=(--auto)
      HARNESS_NOTIFIER=opencode-notifier
      HARNESS_STATE_DIR_ENVS=(OPENCODE_CONFIG_DIR XDG_DATA_HOME)
      HARNESS_STATE_DIR_SUFFIXES=('' opencode)
      ;;
    agy)
      # The Antigravity CLI is installed root-owned at a fixed image path and
      # is not user-updatable: the session runs it by absolute path so a
      # user-writable PATH directory (which precedes /usr/local/bin) cannot
      # shadow it with an update.
      HARNESS_BINARY=/usr/local/bin/agy
      HARNESS_SESSION_ENV=AGY_SESSION_ID
      HARNESS_SESSION_WRAPPER=agy-session
      HARNESS_LAUNCH_FLAGS=(--dangerously-skip-permissions)
      HARNESS_NOTIFIER=agy-notifier
      # The Antigravity CLI keeps its state in ~/.gemini and reads no
      # environment variable to move it, so the controller mounts that host
      # directory directly and there is no state-directory variable here.
      HARNESS_STATE_DIR_ENVS=()
      HARNESS_STATE_DIR_SUFFIXES=()
      ;;
    *)
      echo "Error: unsupported harness '$HARNESS'." >&2
      return 1
      ;;
  esac
}
