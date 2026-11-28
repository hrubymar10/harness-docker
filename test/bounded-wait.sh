#!/bin/bash
# Wait only for a child created by this test. A stuck child is killed so the
# standalone test exits rather than leaving an unbounded shell wait.
wait_bounded() {
  local seconds="$1" child="$2" watchdog status
  (sleep "$seconds"; if kill -0 "$child" 2>/dev/null; then
    echo "timed out waiting for child $child" >&2
    kill -KILL "$child" 2>/dev/null || true
  fi) 4>&- 6>&- &
  watchdog=$!
  if wait "$child"; then status=0; else status=$?; fi
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  return "$status"
}
