#!/bin/bash
# Wait only for a child created by this test. A stuck child is killed so the
# standalone test exits rather than leaving an unbounded shell wait.
wait_bounded() {
  local seconds="$1" child="$2" watchdog status
  # The watchdog must never be killed: every child shell of this one carries
  # the caller's EXIT trap, and a killed watchdog runs it — a suite's
  # `rm -rf "$TEST_ROOT"` EXIT trap would then fire mid-run and delete the
  # fixture under the running assertions. The watchdog therefore polls the
  # child and exits on its own within a tenth of a second of the child's
  # exit, so the caller only waits for it. A stuck child gets SIGKILL, which
  # runs no traps anywhere.
  bash -c '
    seconds="$1" child="$2"
    trap "" EXIT
    ticks=$((seconds * 10))
    while ((ticks--)); do
      kill -0 "$child" 2>/dev/null || exit 0
      sleep 0.1
    done
    echo "timed out waiting for child $child" >&2
    kill -KILL "$child" 2>/dev/null || true
  ' _ "$seconds" "$child" 4>&- 6>&- &
  watchdog=$!
  if wait "$child"; then status=0; else status=$?; fi
  wait "$watchdog"
  return "$status"
}
