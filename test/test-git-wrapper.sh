#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/git" <<'EOF'
#!/bin/bash
case "$1 $2" in
  'symbolic-ref HEAD') echo "${STUB_HEAD_REF:-refs/heads/feature}" ;;
  'remote get-url') [[ "${STUB_REMOTE_MISSING:-0}" != 1 ]] && printf '%s\n' "${STUB_REMOTE_URL:-git@github.com:acme/example.git}" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TMP/git"; export GIT_REAL_OVERRIDE="$TMP/git"
# shellcheck disable=SC1091
source "$ROOT/scripts/git-wrapper.sh"
block() { should_block_push "$@" || { echo "should block: $*" >&2; exit 1; }; }
allow() { ! should_block_push "$@" || { echo "should allow: $*" >&2; exit 1; }; }
tag_block() { should_block_tag_push "$@" || { echo "should block tag: $*" >&2; exit 1; }; }
tag_allow() { ! should_block_tag_push "$@" || { echo "should allow tag: $*" >&2; exit 1; }; }
block origin HEAD:refs/heads/main; block origin +HEAD:refs/heads/master; block origin main; block origin :main
block -o value origin main; block --push-option value origin main; block --receive-pack value origin main
block --repo value origin main; block --exec /bin/x origin main
block --push-option=value origin main; block --repo=value origin main
block --force-with-lease=feature origin main; block --signed=true origin main
block -- origin main; allow origin feature; allow origin main:feature; allow origin +feature
STUB_HEAD_REF=refs/heads/main block origin; STUB_HEAD_REF=refs/heads/feature allow origin
block origin feature HEAD:main; allow origin feature bug
GIT_PROTECTED_BRANCHES='develop release' block origin develop
GIT_PROTECTED_BRANCHES='develop release' allow origin main
GIT_PROTECTED_BRANCHES=refs/heads/develop block origin develop
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_URL=git@github.com:acme/widgets.git allow origin main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_URL=https://GITHUB.COM/acme/widgets.git allow upstream main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets allow https://github.com/acme/widgets.git main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_URL=git@github.com:acme/widgets2.git block origin main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_URL=git@evil.com:acme/widgets.git block origin main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_MISSING=1 block origin main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_URL=$'git@github.com:acme/other.git\nhttps://github.com/acme/widgets.git' block dual main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_URL=$'https://github.com/acme/widgets.git\ngit@github.com:acme/other.git' block dual main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_URL=$'git@github.com:acme/widgets.git\nhttps://GITHUB.COM/acme/widgets.git' allow dual main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets block $'https://github.com/acme/widgets.git\nhttps://github.com/acme/widgets.git' main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS='' block origin main
for args in 'origin --tags' '--follow-tags origin' '--mirror origin' 'origin refs/tags/v1.0' 'origin +refs/tags/v1.0' 'origin HEAD:refs/tags/v1.0' 'origin :refs/tags/v1.0' 'origin tag v1.0'; do read -r -a a <<< "$args"; tag_block "${a[@]}"; done
tag_block origin feature refs/tags/v1.0
GIT_PROTECTED_BRANCH_EXEMPT_REPOS=github.com/acme/widgets STUB_REMOTE_URL=git@github.com:acme/widgets.git tag_block origin refs/tags/v2.0
tag_allow origin feature; tag_allow origin HEAD:refs/heads/feature; tag_allow

# End-to-end wrapper invocations against a stub that understands the global
# options it needs to resolve config, aliases and remotes per -C directory.
cat > "$TMP/git-e2e" <<'STUB'
#!/bin/bash
set -euo pipefail
LOG="${STUB_LOG:-/dev/null}"
{
  printf 'CALL:'
  for a in "$@"; do printf ' %s' "$a"; done
  printf '\n'
} >> "$LOG"

cfg_keys=()
cfg_vals=()
cfg_set() {
  cfg_keys+=("$1")
  cfg_vals+=("$2")
}
cfg_get() {
  local want="$1" i=${#cfg_keys[@]}
  while [ "$i" -gt 0 ]; do
    i=$((i - 1))
    if [ "${cfg_keys[$i]}" = "$want" ]; then
      printf '%s' "${cfg_vals[$i]}"
      return 0
    fi
  done
  return 1
}

repo="."
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
    -C)
      repo="${args[$((i + 1))]}"
      i=$((i + 2))
      ;;
    -c)
      kv="${args[$((i + 1))]}"
      cfg_set "${kv%%=*}" "${kv#*=}"
      i=$((i + 2))
      ;;
    --git-dir|--work-tree|--namespace|--config-env|--exec-path|--super-prefix|--list-cmds|--attr-source|--shallow-file)
      if [ "$a" = "--exec-path" ] && [ $((i + 1)) -ge "${#args[@]}" ]; then
        printf '%s\n' "${STUB_EXEC_PATH:-/nonexistent}"
        exit 0
      fi
      i=$((i + 2))
      ;;
    --git-dir=*|--work-tree=*|--namespace=*|--config-env=*|--exec-path=*|--super-prefix=*|--list-cmds=*|--attr-source=*)
      if [ "$a" = "--list-cmds=builtins" ] && [ $((i + 1)) -ge "${#args[@]}" ]; then
        printf '%s\n' add branch checkout clone commit config diff fetch log merge pull push rebase remote stash status tag whatchanged pack-redundant
        exit 0
      fi
      if [ "$a" = "--list-cmds=deprecated" ] && [ $((i + 1)) -ge "${#args[@]}" ]; then
        [ "${STUB_NO_DEPRECATED:-0}" = 1 ] && exit 129
        printf '%s\n' pack-redundant whatchanged
        exit 0
      fi
      i=$((i + 1))
      ;;
    -p|-P|--paginate|--no-pager|--bare|--no-replace-objects|--literal-pathspecs|--glob-pathspecs|--noglob-pathspecs|--icase-pathspecs|--no-optional-locks|--no-advice|--no-lazy-fetch|-v|--version|-h|--help|--html-path|--man-path|--info-path)
      i=$((i + 1))
      ;;
    -*)
      exit 129
      ;;
    *)
      break
      ;;
  esac
done
rest=("${args[@]:i}")
cmd="${rest[0]:-}"
case "$cmd" in
  config)
    if [ "${rest[1]:-}" = "--get" ]; then
      key="${rest[2]:-}"
      if val=$(cfg_get "$key"); then
        printf '%s\n' "$val"
        exit 0
      fi
      if [ -f "$repo/config-aliases" ]; then
        while IFS= read -r line; do
          if [ "${line%%=*}" = "$key" ]; then
            printf '%s\n' "${line#*=}"
            exit 0
          fi
        done < "$repo/config-aliases"
      fi
    fi
    exit 1
    ;;
  remote)
    if [ "${rest[1]:-}" = "get-url" ]; then
      dest="${rest[${#rest[@]} - 1]}"
      if val=$(cfg_get "remote.$dest.pushurl"); then
        printf '%s\n' "$val"
        exit 0
      fi
      if [ -f "$repo/remote-url" ]; then
        cat "$repo/remote-url"
        exit 0
      fi
      if [ -n "${STUB_REMOTE_URL:-}" ]; then
        printf '%s\n' "$STUB_REMOTE_URL"
        exit 0
      fi
    fi
    exit 2
    ;;
  symbolic-ref)
    if [ -f "$repo/head-ref" ]; then
      cat "$repo/head-ref"
    else
      printf '%s\n' "${STUB_HEAD_REF:-refs/heads/feature}"
    fi
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
STUB
chmod +x "$TMP/git-e2e"
export STUB_LOG="$TMP/calls.log"
export STUB_REMOTE_URL='git@github.com:acme/example.git'
mkdir -p "$TMP/repo-example" "$TMP/repo-widgets" "$TMP/repo-alias"
printf '%s\n' 'git@github.com:acme/example.git' > "$TMP/repo-example/remote-url"
printf '%s\n' 'git@github.com:acme/widgets.git' > "$TMP/repo-widgets/remote-url"
printf '%s\n' 'alias.p=push' > "$TMP/repo-alias/config-aliases"

expect_block() {
  local desc="$1"; shift
  local out rc=0
  out=$(GIT_REAL_OVERRIDE="$TMP/git-e2e" "$ROOT/scripts/git-wrapper.sh" "$@" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || { echo "should block: $desc ($*)" >&2; exit 1; }
  case "$out" in
    *"blocked inside this container"*) ;;
    *) echo "blocked without guard message: $desc ($*): $out" >&2; exit 1 ;;
  esac
}
expect_allow() {
  local desc="$1"; shift
  local out rc=0
  out=$(GIT_REAL_OVERRIDE="$TMP/git-e2e" "$ROOT/scripts/git-wrapper.sh" "$@" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || { echo "should allow: $desc ($*): rc=$rc $out" >&2; exit 1; }
}
expect_refuse() {
  local desc="$1"; shift
  local out rc=0
  out=$(GIT_REAL_OVERRIDE="$TMP/git-e2e" "$ROOT/scripts/git-wrapper.sh" "$@" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || { echo "should refuse: $desc ($*)" >&2; exit 1; }
  case "$out" in
    *"refusing quoted alias"*) ;;
    *) echo "refused without quoted-alias message: $desc ($*): $out" >&2; exit 1 ;;
  esac
}
expect_error() {
  local desc="$1" expected="$2"; shift 2
  local out rc=0
  out=$(GIT_REAL_OVERRIDE="$TMP/git-e2e" "$ROOT/scripts/git-wrapper.sh" "$@" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || { echo "should fail: $desc ($*)" >&2; exit 1; }
  case "$out" in
    *"$expected"*) ;;
    *) echo "failed without expected message '$expected': $desc ($*): $out" >&2; exit 1 ;;
  esac
}

# Leading global options before push must not bypass the guard.
expect_block 'global -C' -C . push origin main
expect_block 'global -c' -c x=y push origin main
expect_block 'global --no-pager' --no-pager push origin main
expect_block 'global -p' -p push origin main
expect_block 'global -P' -P push origin main
expect_block 'global --paginate' --paginate push origin main
expect_block 'global --bare' --bare push origin main
expect_block 'global --no-replace-objects' --no-replace-objects push origin main
expect_block 'global --literal-pathspecs' --literal-pathspecs push origin main
expect_block 'global --glob-pathspecs' --glob-pathspecs push origin main
expect_block 'global --noglob-pathspecs' --noglob-pathspecs push origin main
expect_block 'global --icase-pathspecs' --icase-pathspecs push origin main
expect_block 'global --no-optional-locks' --no-optional-locks push origin main
expect_block 'global --no-advice' --no-advice push origin main
expect_block 'global --no-lazy-fetch' --no-lazy-fetch push origin main
expect_block 'global --git-dir=' --git-dir=.git push origin main
expect_block 'global --git-dir' --git-dir .git push origin main
expect_block 'global --work-tree=' --work-tree=. push origin main
expect_block 'global --work-tree' --work-tree . push origin main
expect_block 'global --namespace=' --namespace=ns push origin main
expect_block 'global --namespace' --namespace ns push origin main
expect_block 'global --config-env=' --config-env=x=y push origin main
expect_block 'global --config-env' --config-env x=y push origin main
expect_block 'global --exec-path=' --exec-path=/tmp push origin main
expect_block 'global --exec-path' --exec-path /tmp push origin main
expect_block 'global --super-prefix=' --super-prefix=/tmp push origin main
expect_block 'global --list-cmds=' --list-cmds=main push origin main
expect_block 'global --attr-source=' --attr-source=HEAD push origin main
expect_block 'chained globals' -C . -c x=y --no-pager push origin main

# Allowed feature-branch pushes through global options.
expect_allow 'global -C feature' -C . push origin feature
expect_allow 'global -c feature' -c x=y push origin feature
expect_allow 'global --no-pager feature' --no-pager push origin feature
expect_allow 'chained globals feature' -C . -c x=y --no-pager push origin feature

# Guard checks use the same global options as the real push.
: > "$STUB_LOG"
expect_block 'global -C check uses -C' -C "$TMP/repo-example" push origin main
grep -Fq "CALL: -C $TMP/repo-example remote get-url --push --all origin" "$STUB_LOG" || {
  echo "guard remote lookup did not receive -C: $(tr '\n' ';' < "$STUB_LOG")" >&2; exit 1;
}
: > "$STUB_LOG"
expect_block 'global -c pushurl check' -c remote.origin.pushurl=git@github.com:acme/other.git push origin main
grep -Fq "CALL: -c remote.origin.pushurl=git@github.com:acme/other.git remote get-url --push --all origin" "$STUB_LOG" || {
  echo "guard remote lookup did not receive -c: $(tr '\n' ';' < "$STUB_LOG")" >&2; exit 1;
}

# -C selects a different repository for alias and remote resolution.
GIT_PROTECTED_BRANCH_EXEMPT_REPOS='github.com/acme/widgets' \
  expect_allow '-C exempt repo' -C "$TMP/repo-widgets" push origin main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS='github.com/acme/widgets' \
  expect_block '-C non-exempt repo' -C "$TMP/repo-example" push origin main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS='github.com/acme/widgets' \
  expect_allow 'pushurl override exempt' -c remote.origin.pushurl=git@github.com:acme/widgets.git push origin main
GIT_PROTECTED_BRANCH_EXEMPT_REPOS='github.com/acme/widgets' \
  expect_block 'pushurl override non-exempt' -c remote.origin.pushurl=git@github.com:acme/other.git push origin main

# Plain aliases targeting push are expanded and guarded.
expect_block 'alias from -c' -c alias.p=push p origin main
expect_allow 'alias feature from -c' -c alias.p=push p origin feature
expect_block 'alias with global option' -c alias.p='--no-pager push' p origin main
expect_block 'alias chain' -c alias.p=push -c alias.q=p q origin main
expect_allow 'alias chain feature' -c alias.p=push -c alias.q=p q origin feature
expect_block 'alias from repo config' -C "$TMP/repo-alias" p origin main
expect_allow 'alias from repo config feature' -C "$TMP/repo-alias" p origin feature
: > "$STUB_LOG"
expect_block 'repo config alias lookup uses -C' -C "$TMP/repo-alias" p origin main
grep -Fq "CALL: -C $TMP/repo-alias config --get alias.p" "$STUB_LOG" || {
  echo "guard alias lookup did not receive -C: $(tr '\n' ';' < "$STUB_LOG")" >&2; exit 1;
}
# Shell aliases stay with git/the wrapper.
expect_allow 'shell alias left alone' -c alias.s='!git push' s origin main
# An alias that shadows a builtin or external git-<cmd> is ignored by Git.
expect_allow 'builtin alias shadow status' -c alias.status='status -sb' status
expect_allow 'builtin alias shadow log' -c alias.log='log --oneline' log
expect_allow 'builtin alias shadow pull' -c alias.pull='pull --rebase' pull
expect_allow 'builtin alias shadow chain' -c alias.st=status -c alias.status='status -sb' st
# Cycles that never reach push pass through for Git to report the loop.
expect_allow 'self alias cycle passes through' -c alias.p=p p origin main
expect_allow 'mutual alias cycle passes through' -c alias.p=q -c alias.q=p q origin main
# Alias subsection form alias.<name>.command.
expect_block 'alias subsection command' -c alias.p.command='push origin main' p
expect_allow 'alias subsection feature' -c alias.p.command=push p origin feature
# Both alias spellings are checked when set together.
expect_block 'alias exact and subsection set' -c alias.p=status -c alias.p.command='push origin main' p
expect_block 'alias subsection and exact set' -c alias.p.command='push origin main' -c alias.p=status p
expect_allow 'alias exact and subsection feature' -c alias.p=status -c alias.p.command='push origin feature' p
# An acyclic chain longer than the depth cap fails closed.
expect_error 'acyclic chain past depth cap' 'alias expansion is too deep or ambiguous' \
  -c alias.a1=a2 -c alias.a2=a3 -c alias.a3=a4 -c alias.a4=a5 -c alias.a5=a6 \
  -c alias.a6=a7 -c alias.a7=a8 -c alias.a8=a9 -c alias.a9=push a1 origin main
# Deprecated builtins can be aliased by Git and must still be guarded.
expect_block 'deprecated builtin alias' -c alias.whatchanged='push origin main' whatchanged
STUB_NO_DEPRECATED=1 expect_block 'deprecated fallback without list support' -c alias.whatchanged='push origin main' whatchanged
# Quoted alias values containing push fail closed.
expect_refuse 'alias double-quoted refspec' -c 'alias.p=push origin "main"' p
expect_refuse 'alias single-quoted refspec' -c "alias.p=push origin 'HEAD:main'" p
expect_refuse 'alias backslash' -c 'alias.p=push origin \main' p
expect_refuse 'alias quoted push word' -c 'alias.p="push"' p origin main
expect_refuse 'alias quoted global option' -c 'alias.p=-c "x.y=a b" push' p origin main
# Harmless quoting after a plain builtin first word is allowed.
expect_allow 'quoted stash push message' -c 'alias.sv=stash push -m "wip"' sv
expect_allow 'quoted log format push text' -c 'alias.lp=log -1 --format="%h push"' lp
# Quoting that hides the first word itself fails closed.
expect_refuse 'alias obfuscated push double quote' -c 'alias.p=pu"sh"' p origin main
expect_refuse 'alias obfuscated push backslash' -c 'alias.p=p\ush' p origin main
expect_refuse 'alias chain quoted arguments' -c alias.p=push -c 'alias.q=p "origin"' q
# Quoted chains that resolve to a non-push command pass through.
expect_allow 'quoted alias chain to log format' -c alias.l='log --oneline' -c "alias.lf=l --format='%h %s'" lf
expect_allow 'quoted alias chain to log author' -c alias.l='log --oneline' -c 'alias.lf=l --author="a"' lf
expect_allow 'quoted alias chain to shell alias' -c 'alias.hi=!echo hi' -c "alias.h2=hi 'x y'" h2
# Builtin list is computed once for a chain.
: > "$STUB_LOG"
expect_block 'alias chain builtin list once' -c alias.p=push -c alias.q=p q origin main
[ "$(grep -Fc -- '--list-cmds=builtins' "$STUB_LOG" || true)" -eq 1 ] || {
  echo "builtin list was not computed exactly once: $(tr '\n' ';' < "$STUB_LOG")" >&2; exit 1;
}

# Unknown leading options fail closed when push appears later.
expect_block 'unknown option before push' --future-option push origin main
expect_block 'unknown option with value before push' --future-option value push origin main
expect_block 'unknown option after global -C' -C "$TMP/repo-example" --future-option push origin main
expect_block 'unknown option reveals alias push' --future-option -c alias.p=push p origin main
expect_block 'unknown option value then alias push' --future-option value -c alias.p=push p origin main
expect_block 'shallow-file option before push' --shallow-file /tmp/not-a-shallow-file push origin main
expect_block 'shallow-file empty then alias push' --shallow-file '' -c alias.p=push p origin main

# Startup guards: the wrapper must refuse a GIT_REAL that resolves back to
# the wrapper itself (copy, symlink, or an in-container wrapper path) and a
# nesting depth past the cap, before any git call can re-enter the wrapper.
expect_guard_refuse() {
  local desc="$1" expected="$2"; shift 2
  local out rc=0
  out=$(python3 "$ROOT/test/run-with-timeout.py" 10 "$ROOT/scripts/git-wrapper.sh" "$@" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || { echo "should refuse: $desc ($*)" >&2; exit 1; }
  case "$out" in
    *"$expected"*) ;;
    *) echo "refused without expected message '$expected': $desc: $out" >&2; exit 1 ;;
  esac
}
cp "$ROOT/scripts/git-wrapper.sh" "$TMP/wrapper-copy"
ln -sf "$ROOT/scripts/git-wrapper.sh" "$TMP/wrapper-link"
GIT_REAL_OVERRIDE="$TMP/wrapper-copy" \
  expect_guard_refuse 'GIT_REAL is a copy of the wrapper' 'resolves to the wrapper itself' status
GIT_REAL_OVERRIDE="$TMP/wrapper-link" \
  expect_guard_refuse 'GIT_REAL is a symlink to the wrapper' 'resolves to the wrapper itself' status
GIT_REAL_OVERRIDE=/usr/bin/git \
  expect_guard_refuse 'GIT_REAL is the wrapper path' 'resolves to the wrapper itself' status
GIT_REAL_OVERRIDE=/usr/libexec/git-core/git \
  expect_guard_refuse 'GIT_REAL is the git-core wrapper symlink' 'resolves to the wrapper itself' status
GW_DEPTH=17 GIT_REAL_OVERRIDE="$TMP/git-e2e" \
  expect_guard_refuse 'GW_DEPTH past the cap' 'nested git wrapper depth exceeded' status
GW_DEPTH=nope GIT_REAL_OVERRIDE="$TMP/git-e2e" \
  expect_guard_refuse 'GW_DEPTH not a number' 'GW_DEPTH is not a number of at most three digits' status
GW_DEPTH=020 GIT_REAL_OVERRIDE="$TMP/git-e2e" \
  expect_guard_refuse 'GW_DEPTH octal-looking past the cap' 'nested git wrapper depth exceeded' status
GW_DEPTH=017 GIT_REAL_OVERRIDE="$TMP/git-e2e" \
  expect_guard_refuse 'GW_DEPTH leading zero past the cap' 'nested git wrapper depth exceeded' status
GW_DEPTH=000000000000000000000000009 GIT_REAL_OVERRIDE="$TMP/git-e2e" \
  expect_guard_refuse 'GW_DEPTH overlong value' 'GW_DEPTH is not a number of at most three digits' status
GW_DEPTH=15 GIT_REAL_OVERRIDE="$TMP/git-e2e" expect_allow 'GW_DEPTH under the cap passes through' status
# Sourced mode must hit the same guard before its early return: a symlink
# whose readlink -f equals the wrapper's own realpath is refused.
rc=0
out=$(GIT_REAL_OVERRIDE="$TMP/wrapper-link" python3 "$ROOT/test/run-with-timeout.py" 10 bash -c '. "$1"' _ "$ROOT/scripts/git-wrapper.sh" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || { echo 'should refuse: sourced mode with symlink GIT_REAL' >&2; exit 1; }
case "$out" in
  *"resolves to the wrapper itself"*) ;;
  *) echo "refused without recursion message in sourced mode: $out" >&2; exit 1 ;;
esac

# Fan-out regression: a GIT_REAL_OVERRIDE shim that execs the wrapper again
# evades the realpath check, so every internal lookup would re-enter the
# wrapper. With the GW_INTERNAL marker each re-entered wrapper exits 86 and
# the first lookup aborts the whole command, so the shim must be entered only
# a handful of times, not once per lookup per level. The shim lives in the
# test's own mktemp dir and the whole probe runs under the repo timeout
# runner, which kills the process group; it must never be run ad hoc.
shim_dir=$(mktemp -d)
cat > "$shim_dir/shim-git" <<SHIM
#!/bin/bash
printf 'x' >> "$shim_dir/shim-count"
exec bash "$ROOT/scripts/git-wrapper.sh" "\$@"
SHIM
chmod +x "$shim_dir/shim-git"
rc=0
out=$(GW_DEPTH=0 GIT_REAL_OVERRIDE="$shim_dir/shim-git" \
  python3 "$ROOT/test/run-with-timeout.py" 20 "$ROOT/scripts/git-wrapper.sh" -c x=y status 2>&1) || rc=$?
[ "$rc" -ne 0 ] || { echo 'should refuse: fan-out shim' >&2; exit 1; }
case "$out" in
  *"refusing to run"*) ;;
  *) echo "fan-out shim refused without guard message: $out" >&2; exit 1 ;;
esac
shim_entries=$(wc -c < "$shim_dir/shim-count" 2>/dev/null || echo 0)
[ "$shim_entries" -lt 10 ] || {
  echo "fan-out shim entered $shim_entries times before the guard bit" >&2; exit 1;
}
rm -rf "$shim_dir"

# Non-push commands still pass through byte-for-byte.
: > "$STUB_LOG"
expect_allow 'plain non-push passthrough' --no-pager status -s
last_call=$(tail -n 1 "$STUB_LOG")
[ "$last_call" = 'CALL: --no-pager status -s' ] || {
  echo "non-push passthrough changed argv: $last_call" >&2; exit 1;
}
printf '%s\n' 'git wrapper: ok'
