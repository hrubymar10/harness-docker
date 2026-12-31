#!/bin/bash
# Regression tests for the entrypoint's Go build cache hook
# (scripts/go-cache-entrypoint.sh): a plain `docker run` without GOCACHE must
# still start, a set-but-invalid GO_CACHE_CAP_GB must still fail the start, and
# an unset or empty cap defaults to 40.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"

PASS=0
FAIL=0
ok()   { echo "  PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
HELPER="$ROOT/scripts/go-cache-entrypoint.sh"

FAKE_BIN="$TMP_ROOT/bin"
GOSU_LOG="$TMP_ROOT/gosu.log"
mkdir -p "$FAKE_BIN"

# A fake gosu records each go-cache-trim invocation with the cap its child
# environment carries. The foreground `--check` call runs the real
# scripts/go-cache-trim.sh so its validation semantics stay part of the test;
# the background loop call is recorded and dropped (the loop itself is covered
# by test-go-cache-trim.sh).
cat > "$FAKE_BIN/gosu" <<GOSU
#!/bin/bash
set -euo pipefail
shift # drop the user
if [[ "\${1:-}" != "/usr/local/bin/go-cache-trim" ]]; then
  echo "unexpected gosu invocation: \$*" >&2
  exit 99
fi
shift # drop the binary
mode="\${1:-}"
printf '%s\t%s\n' "\${mode:-loop}" "\${GO_CACHE_CAP_GB-<unset>}" >> "$GOSU_LOG"
if [[ -n "\$mode" ]]; then
  exec "$ROOT/scripts/go-cache-trim.sh" "\$mode"
fi
GOSU
chmod +x "$FAKE_BIN/gosu"

# Each hook run gets its own bash with errexit on, from a clean environment: the
# compose setup exports GOCACHE and GO_CACHE_CAP_GB=40 into this test's own
# environment, and a child inheriting that 40 would mask a helper that fails to
# set its default. Per-case variables are passed as env assignments after the
# unset. The errexit is explicit because a subshell of this test would ignore it
# inside an if condition, silently continuing past a failed start.
run_hook() { # [VAR=value ...]
  env -u GOCACHE -u GO_CACHE_CAP_GB PATH="$FAKE_BIN:$PATH" HOST_USER=tester "$@" \
    bash -euo pipefail -c '. "$1"; wait' _ "$HELPER"
}

# The truly-unset case a plain `docker run` without -e produces.
run_hook_without_variables() {
  env -u GOCACHE -u GO_CACHE_CAP_GB PATH="$FAKE_BIN:$PATH" HOST_USER=tester \
    bash -euo pipefail -c '. "$1"; wait' _ "$HELPER"
}

expect_calls() { # label expected-lines...
  local label="$1"; shift
  printf '%s\n' "$@" > "$TMP_ROOT/expected-calls"
  if diff -u "$TMP_ROOT/expected-calls" "$GOSU_LOG" > "$TMP_ROOT/calls.diff"; then
    ok "$label"
  else
    fail "$label"
    cat "$TMP_ROOT/calls.diff" >&2
  fi
}

echo
echo "entrypoint Go build cache hook"

err="$TMP_ROOT/hook.err"

# Neither variable set: the hook is a silent no-op, so the entrypoint reaches
# its exec and the container starts without the trim.
: > "$GOSU_LOG"
if run_hook_without_variables 2> "$err" && [[ ! -s "$err" ]] && [[ ! -s "$GOSU_LOG" ]]; then
  ok "unset GOCACHE: silent no-op, no gosu call"
else
  fail "unset GOCACHE: silent no-op, no gosu call (stderr: $(cat "$err"))"
fi

# An empty GOCACHE counts as unset.
: > "$GOSU_LOG"
if run_hook GOCACHE= GO_CACHE_CAP_GB= 2> "$err" && [[ ! -s "$err" ]] && [[ ! -s "$GOSU_LOG" ]]; then
  ok "empty GOCACHE: silent no-op, no gosu call"
else
  fail "empty GOCACHE: silent no-op, no gosu call (stderr: $(cat "$err"))"
fi

# GOCACHE set without a cap: the check and the loop both see the default 40,
# exported by the helper, not inherited from this test's environment.
: > "$GOSU_LOG"
if run_hook GOCACHE="$TMP_ROOT/cache" 2> "$err"; then
  ok "unset cap: hook succeeds"
else
  fail "unset cap: hook succeeds (stderr: $(cat "$err"))"
fi
expect_calls "unset cap: check and loop see the default 40" \
  $'--check\t40' \
  $'loop\t40'

# An empty cap counts as unset.
: > "$GOSU_LOG"
if run_hook GOCACHE="$TMP_ROOT/cache" GO_CACHE_CAP_GB= 2> "$err"; then
  ok "empty cap: hook succeeds"
else
  fail "empty cap: hook succeeds (stderr: $(cat "$err"))"
fi
expect_calls "empty cap: check and loop see the default 40" \
  $'--check\t40' \
  $'loop\t40'

# An explicit cap is passed through untouched.
: > "$GOSU_LOG"
if run_hook GOCACHE="$TMP_ROOT/cache" GO_CACHE_CAP_GB=7 2> "$err"; then
  ok "explicit cap: hook succeeds"
else
  fail "explicit cap: hook succeeds (stderr: $(cat "$err"))"
fi
expect_calls "explicit cap: check and loop see 7" \
  $'--check\t7' \
  $'loop\t7'

# The gosu child must not see the container's own GO_CACHE_CAP_GB: a helper
# that skips the export and an inherited 40 would otherwise satisfy --check
# while a real plain run still fails. With the cap inherited as "bogus" and no
# GOCACHE, a correct helper is a no-op that starts nothing and leaves the
# variable untouched; a helper that rewrites the cap or starts the check or the
# loop would show up as log lines or a changed value.
run_hook_capped_no_gocache() {
  : > "$GOSU_LOG"
  env -u GOCACHE GO_CACHE_CAP_GB=bogus PATH="$FAKE_BIN:$PATH" HOST_USER=tester \
    bash -euo pipefail -c '. "$1"; wait; printf "%s" "${GO_CACHE_CAP_GB-unset}"' _ "$HELPER"
}
no_op_status=0
no_op_out="$(run_hook_capped_no_gocache 2> "$err")" || no_op_status=$?
if [[ $no_op_status -eq 0 && ! -s "$GOSU_LOG" && "$no_op_out" == bogus ]]; then
  ok "no GOCACHE: no loop started, the inherited cap is left untouched"
else
  fail "no GOCACHE: no loop started, the inherited cap is left untouched" \
       "(stderr: $(cat "$err"), log lines: $(wc -l < "$GOSU_LOG"), cap after: ${no_op_out-<unset>})"
fi

# A set-but-invalid cap still fails the start (fail-closed), with only the
# foreground check attempted and no loop started.
: > "$GOSU_LOG"
if run_hook GOCACHE="$TMP_ROOT/cache" GO_CACHE_CAP_GB=abc 2> "$err"; then
  fail "invalid cap: hook fails"
elif grep -q '^go-cache-trim: GO_CACHE_CAP_GB is not a positive whole number: abc$' "$err" \
     && [[ "$(wc -l < "$GOSU_LOG")" -eq 1 ]] && grep -q $'^--check\t' "$GOSU_LOG"; then
  ok "invalid cap: hook fails on the check, no loop started"
else
  fail "invalid cap: hook fails on the check, no loop started (stderr: $(cat "$err"))"
fi

# A cap of zero is invalid too.
: > "$GOSU_LOG"
if run_hook GOCACHE="$TMP_ROOT/cache" GO_CACHE_CAP_GB=0 2> "$err"; then
  fail "zero cap: hook fails"
elif grep -q '^go-cache-trim: GO_CACHE_CAP_GB is not a positive whole number: 0$' "$err"; then
  ok "zero cap: hook fails on the check"
else
  fail "zero cap: hook fails on the check (stderr: $(cat "$err"))"
fi

# The entrypoint wires the helper in ahead of its final exec, and no longer
# runs go-cache-trim inline.
source_no="$(grep -Fn '. /usr/local/lib/harness-docker/go-cache-entrypoint.sh' "$ROOT/scripts/entrypoint.sh" | head -n 1 | cut -d: -f1 || true)"
exec_no="$(grep -n '^exec gosu' "$ROOT/scripts/entrypoint.sh" | head -n 1 | cut -d: -f1 || true)"
if [[ -n "$source_no" && -n "$exec_no" ]] && (( source_no < exec_no )); then
  ok "entrypoint sources the helper before the exec"
else
  fail "entrypoint sources the helper before the exec"
fi
if ! grep -q 'go-cache-trim' "$ROOT/scripts/entrypoint.sh"; then
  ok "entrypoint no longer calls go-cache-trim inline"
else
  fail "entrypoint no longer calls go-cache-trim inline"
fi

# The image carries the helper beside the other entrypoint helpers.
if grep -Fq 'COPY scripts/go-cache-entrypoint.sh /usr/local/lib/harness-docker/go-cache-entrypoint.sh' "$ROOT/Dockerfile"; then
  ok "Dockerfile installs the helper"
else
  fail "Dockerfile installs the helper"
fi

echo
echo "passed: $PASS failed: $FAIL"
((FAIL == 0))
