#!/bin/bash
# The Alpine probe of test-shell-entrypoints.sh: a docker run that times out is
# reported as not present, and a genuine failure still fails. Mock docker only.
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/entrypoints-alpine.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

write_mock() { # <run behaviour: hang|fail>
  cat > "$TMP/docker" <<MOCK
#!/bin/bash
case "\$1" in
  info|pull) exit 0 ;;
  run) $([[ "$1" == hang ]] && echo 'exec sleep 60' || echo 'echo boom >&2; exit 1') ;;
  *) exit 2 ;;
esac
MOCK
  chmod +x "$TMP/docker"
}

run_probe() {
  rc=0
  HARNESS_TEST_REAL_DOCKER="$TMP/docker" HARNESS_TEST_ALPINE_PROBE_TIMEOUT=1 \
    bash "$ROOT/test/test-shell-entrypoints.sh" > "$TMP/out" 2>&1 || rc=$?
}

write_mock hang
run_probe
grep -Fq '* alpine ash - NOT PRESENT (docker run timed out)' "$TMP/out" || { cat "$TMP/out" >&2; exit 1; }
if grep -Fq '* alpine ash - FAILED' "$TMP/out"; then echo 'a timed-out probe was reported as FAILED' >&2; exit 1; fi
[[ "$rc" == 0 ]] || { cat "$TMP/out" >&2; echo "timeout case exited $rc" >&2; exit 1; }

write_mock fail
run_probe
grep -Fq '* alpine ash - FAILED' "$TMP/out" || { cat "$TMP/out" >&2; exit 1; }
[[ "$rc" != 0 ]] || { echo 'a failing probe exited 0' >&2; exit 1; }
echo 'shell entrypoints alpine probe: ok'
