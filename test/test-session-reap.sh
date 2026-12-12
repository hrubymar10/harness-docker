#!/bin/bash
# The stale-session sweep spares a session whose launcher it cannot see, as
# long as the session's heartbeat is live: a launcher inside the sandbox runs
# in another process namespace, so pgrep on the host never finds it.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/launcher-env.sh
source "$ROOT/test/launcher-env.sh"
source "$ROOT/test/bounded-wait.sh"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/harness-reap.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/config/.generations/gen-a" "$TEST_ROOT/config/.generations/gen-b"
export HARNESS_DOCKER_ROOT="$TEST_ROOT"
# shellcheck disable=SC1091
source "$ROOT/bin/lib/generations.sh"
# shellcheck disable=SC1091
source "$ROOT/bin/lib/session-cleanup.sh"

stale() { _session_is_stale pi "$1"; }

# No host process and no heartbeat: stale.
stale reap-none
# A live heartbeat in any generation keeps it, with no host process.
touch "$TEST_ROOT/config/.generations/gen-b/reap-fresh.hb"
if stale reap-fresh; then echo "a session with a live heartbeat was reaped" >&2; exit 1; fi
# So does a live heartbeat next to an expired one in another generation, also
# under pipefail.
touch -t 200001010000 "$TEST_ROOT/config/.generations/gen-a/reap-fresh.hb"
if (set -o pipefail; stale reap-fresh); then echo "an expired twin hid a live heartbeat" >&2; exit 1; fi
# An expired heartbeat does not.
touch -t 200001010000 "$TEST_ROOT/config/.generations/gen-a/reap-old.hb"
stale reap-old
# A session id is matched whole, not as a prefix.
touch "$TEST_ROOT/config/.generations/gen-a/reap-fresh-other.hb"
stale reap-fresh-o
# A host process carrying the session variable keeps it, without a heartbeat.
# (The variable is an argument, so it shows up on the command line the way
# `docker exec -e` puts it there; the trailing `true` keeps the shell from
# replacing itself with sleep.)
printf 'sleep 5\ntrue\n' > "$TEST_ROOT/holder.sh"
sh "$TEST_ROOT/holder.sh" "PI_SESSION_ID=reap-host" &
holder=$!
sleep 0.2
if stale reap-host; then echo "a session with a host process was reaped" >&2; exit 1; fi
kill "$holder"; wait_bounded 15 "$holder" 2>/dev/null || true
stale reap-host
# Without generations.sh loaded the check falls back to the process table only.
(unset _GENERATIONS_DIR; stale reap-fresh)

# The wait_bounded watchdog must never be killed, and must not run the
# caller's EXIT trap when it ends: any child shell carries the EXIT trap it
# inherited at fork, and a killed child runs it, so a suite's
# `rm -rf "$TEST_ROOT"` EXIT trap would fire mid-run and delete the fixture
# under it. The watchdog polls the child and exits on its own; assert here
# that the caller's trap stays unrun while it does.
touch "$TEST_ROOT/trap-marker"
wait_bounded 15 "$$"-nonexistent-child 2>/dev/null || true
sleep 0.2
[[ -f "$TEST_ROOT/trap-marker" ]] || { echo 'wait_bounded ran the caller EXIT trap from its watchdog' >&2; exit 1; }

echo "session reap: ok"
