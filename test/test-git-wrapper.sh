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
# A value-taking option consumes the value that follows it, so an
# ordinary refspec after it is still checked.
allow -o ci.skip origin feature; allow --push-option=x origin feature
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
# Value-taking options consume the value that follows them.
tag_block -o x origin tag v1.0
tag_allow -o ci.skip origin feature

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
# Like git, the final key component is case-insensitive: a key written
# with a capital letter, url.….insteadOf, is matched and emitted in the
# lowercased form git would report.
cfg_set() {
  # Lowercasing via parameter expansion needs bash 4; macOS's /bin/bash
  # is 3.2, so the lowercasing goes through tr.
  local key="$1" last
  case "$key" in
    *.*) last=$(printf '%s' "${key##*.}" | tr '[:upper:]' '[:lower:]') ; key="${key%.*}.$last" ;;
    *)   key=$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]') ;;
  esac
  cfg_keys+=("$key")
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
gitdir_arg=""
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
      case "$a" in --git-dir=*) gitdir_arg="${a#--git-dir=}" ;; esac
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
    if [ "${rest[1]:-}" = "-z" ] && [ "${rest[2]:-}" = "--get-regexp" ]; then
      # The guard only ever asks for url.*.insteadOf / pushInsteadOf keys,
      # so printing every such key (from -c, global config and the repo
      # file) stands in for git's regex filtering, in git's -z record
      # format: key, a newline, the value, and a NUL. A
      # STUB_CONFIG_RC injection fails the lookup the way a broken git
      # would.
      if [ -n "${STUB_CONFIG_RC:-}" ]; then
        exit "$STUB_CONFIG_RC"
      fi
      ri=0
      while [ "$ri" -lt "${#cfg_keys[@]}" ]; do
        case "${cfg_keys[$ri]}" in
          url.*.insteadof|url.*.pushinsteadof)
            printf '%s\n%s\0' "${cfg_keys[$ri]}" "${cfg_vals[$ri]}"
            ;;
        esac
        ri=$((ri + 1))
      done
      if [ -n "${GIT_CONFIG_GLOBAL:-}" ] && [ -f "$GIT_CONFIG_GLOBAL" ]; then
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          case "${line%%=*}" in
            url.*.insteadof|url.*.pushinsteadof)
              printf '%s\n%s\0' "${line%%=*}" "${line#*=}"
              ;;
          esac
        done < "$GIT_CONFIG_GLOBAL"
      fi
      if [ -f "$repo/config-rewrites" ]; then
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          printf '%s\n%s\0' "${line%% *}" "${line#* }"
        done < "$repo/config-rewrites"
      fi
      exit 0
    fi
    if [ "${rest[1]:-}" = "--get-regexp" ]; then
      # The guard only ever asks for url.*.insteadOf / pushInsteadOf keys,
      # so printing every such key (from -c, global config and the repo
      # file) stands in for git's regex filtering.
      if [ -n "${STUB_CONFIG_RC:-}" ]; then
        exit "$STUB_CONFIG_RC"
      fi
      ri=0
      while [ "$ri" -lt "${#cfg_keys[@]}" ]; do
        case "${cfg_keys[$ri]}" in
          url.*.insteadof|url.*.pushinsteadof)
            printf '%s %s\n' "${cfg_keys[$ri]}" "${cfg_vals[$ri]}"
            ;;
        esac
        ri=$((ri + 1))
      done
      if [ -n "${GIT_CONFIG_GLOBAL:-}" ] && [ -f "$GIT_CONFIG_GLOBAL" ]; then
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          case "${line%%=*}" in
            url.*.insteadof|url.*.pushinsteadof) printf '%s\n' "$line" ;;
          esac
        done < "$GIT_CONFIG_GLOBAL"
      fi
      if [ -f "$repo/config-rewrites" ]; then
        cat "$repo/config-rewrites"
      fi
      exit 0
    fi
    if [ "${rest[1]:-}" = "-z" ] && [ "${rest[2]:-}" = "--get-all" ]; then
      # Every value of one key as a bare NUL-delimited value, exactly like
      # git's -z output (value\0, no key), in git's precedence order:
      # global config (GIT_CONFIG_GLOBAL, key=value lines), the repo's
      # config-remotes file (key value lines), then -c values. A
      # STUB_CONFIG_RC injection fails the lookup the way a broken git
      # would.
      key="${rest[3]:-}"
      if [ -n "${STUB_CONFIG_RC:-}" ]; then
        exit "$STUB_CONFIG_RC"
      fi
      found=0
      emit() {
        printf '%s\0' "$1"
        found=1
      }
      if [ -n "${GIT_CONFIG_GLOBAL:-}" ] && [ -f "$GIT_CONFIG_GLOBAL" ]; then
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          if [ "${line%%=*}" = "$key" ]; then
            emit "${line#*=}"
          fi
        done < "$GIT_CONFIG_GLOBAL"
      fi
      if [ -f "$repo/config-remotes" ]; then
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          if [ "${line%% *}" = "$key" ]; then
            emit "${line#* }"
          fi
        done < "$repo/config-remotes"
      fi
      ri=0
      while [ "$ri" -lt "${#cfg_keys[@]}" ]; do
        if [ "${cfg_keys[$ri]}" = "$key" ]; then
          emit "${cfg_vals[$ri]}"
        fi
        ri=$((ri + 1))
      done
      [ "$found" -eq 1 ] && exit 0
      exit 1
    fi
    if [ "${rest[1]:-}" = "--get-all" ]; then
      # Every value of one key, in git's precedence order: global config
      # (GIT_CONFIG_GLOBAL, key=value lines), the repo's config-remotes
      # file (key value lines), then -c values. A STUB_CONFIG_RC
      # injection fails the lookup the way a broken git would.
      if [ -n "${STUB_CONFIG_RC:-}" ]; then
        exit "$STUB_CONFIG_RC"
      fi
      key="${rest[2]:-}"
      # A lookup pointed at another repository with --git-dir reads that
      # repository's own config file: the guard asks it for core.bare of
      # the push destination, so answer from the file like git would.
      if [ -n "$gitdir_arg" ] && [ "$key" = core.bare ]; then
        if [ -f "$gitdir_arg/config" ]; then
          bare_val=$(sed -n 's/^[[:space:]]*bare[[:space:]]*=[[:space:]]*//p' "$gitdir_arg/config")
          if [ -n "$bare_val" ]; then
            printf '%s\n' "$bare_val"
            exit 0
          fi
        fi
        exit 1
      fi
      found=0
      if [ -n "${GIT_CONFIG_GLOBAL:-}" ] && [ -f "$GIT_CONFIG_GLOBAL" ]; then
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          if [ "${line%%=*}" = "$key" ]; then
            printf '%s\n' "${line#*=}"
            found=1
          fi
        done < "$GIT_CONFIG_GLOBAL"
      fi
      if [ -f "$repo/config-remotes" ]; then
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          if [ "${line%% *}" = "$key" ]; then
            printf '%s\n' "${line#* }"
            found=1
          fi
        done < "$repo/config-remotes"
      fi
      ri=0
      while [ "$ri" -lt "${#cfg_keys[@]}" ]; do
        if [ "${cfg_keys[$ri]}" = "$key" ]; then
          printf '%s\n' "${cfg_vals[$ri]}"
          found=1
        fi
        ri=$((ri + 1))
      done
      [ "$found" -eq 1 ] && exit 0
      exit 1
    fi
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
      # A URL or path can never be a remote name: the guard asks git for
      # remote names only (the host-controlled exemption), and git answers
      # "no such remote" for anything else.
      case "$dest" in
        /*|./*|../*|*://*|*@*:*) exit 2 ;;
      esac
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
grep -Fq "CALL: -C $TMP/repo-example config --get-all remote.origin.pushurl" "$STUB_LOG" || {
  echo "guard remote lookup did not receive -C: $(tr '\n' ';' < "$STUB_LOG")" >&2; exit 1;
}
: > "$STUB_LOG"
expect_block 'global -c pushurl check' -c remote.origin.pushurl=git@github.com:acme/other.git push origin main
grep -Fq "CALL: -c remote.origin.pushurl=git@github.com:acme/other.git config --get-all remote.origin.pushurl" "$STUB_LOG" || {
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

# Pushes whose single destination is an existing bare repository under
# /tmp or $TMPDIR skip the tag and protected-branch checks: what lives
# there is disposable test scaffolding. The exemption is strict and
# minimal: the only options allowed anywhere on the command line are the
# valueless ones on an explicit allowlist (short clusters of the letters
# f u q v n d, and the exact valueless long options), the destination is
# either a literal absolute path argument,
# or a remote name of plain characters whose pushurl and vcs keys are
# completely absent and whose url is exactly one newline-free absolute
# path, read NUL-delimited like git's own -z output; no file:// URL is
# exempt; no insteadOf or pushInsteadOf rule whose value is empty or
# starts with / (only such a value could prefix a local-path destination)
# may exist; the
# resolved path must be a bare repository (a gitfile, a checkout, a
# checkout's .git directory, a commondir file, or a ref-store path
# resolving outside the repository stays guarded) whose own config sets
# core.bare to true, and the path as typed may not have a .git suffix
# or suffix .git. Everything else fails closed and stays guarded.
mkdir -p "$TMP/remote.git" "$TMP/repo-local" "$TMP/repo-slash" "$TMP/repo-scp" "$TMP/repo-rel" "$TMP/repo-empty" "$TMP/repo-two" "$TMP/repo-pushurl" "$TMP/repo-outside-url" "$TMP/repo-loc-dash"
# git init --bare without the real git binary: build the skeleton by
# hand, with the config a real git init --bare writes.
mk_bare() {
  mkdir -p "$1/objects" "$1/refs"
  printf '%s\n' 'ref: refs/heads/main' > "$1/HEAD"
  printf '[core]\n\tbare = true\n' > "$1/config"
}
mk_bare "$TMP/remote.git"
printf '%s\n' "remote.origin.url $TMP/remote.git" > "$TMP/repo-local/config-remotes"
printf '%s\n%s\n' "remote.r.url $TMP/remote.git" \
  "remote.loc.url $TMP/remote.git" > "$TMP/repo-loc-dash/config-remotes"
printf '%s\n' 'remote.team/up.url ssh://example.invalid/team.git' > "$TMP/repo-slash/config-remotes"
printf '%s\n' 'remote.origin.url backup:repo.git' > "$TMP/repo-scp/config-remotes"
printf '%s\n' 'remote.origin.url ../remote.git' > "$TMP/repo-rel/config-remotes"
OUTSIDE_DIR=$(mktemp -d /var/tmp/hd-wrapper-test-outside.XXXXXX)
trap 'rm -rf "$TMP" "$OUTSIDE_DIR"' EXIT
# A real bare skeleton outside the scope, for the outside-scope cases.
mk_bare "$OUTSIDE_DIR/repo.git"
expect_allow 'remote name absolute url main' -C "$TMP/repo-local" push origin main
expect_allow 'remote name absolute url tag' -C "$TMP/repo-local" push origin refs/tags/v1.0
expect_allow 'direct absolute bare path' push "$TMP/remote.git" main
STUB_HEAD_REF=refs/heads/main expect_allow 'remote current branch main' -C "$TMP/repo-local" push origin
expect_allow 'local destination via alias' -c alias.p=push p "$TMP/remote.git" main
# A TMPDIR root must be absolute: a custom TMPDIR outside /tmp with a bare
# repository inside it is exempt; a relative TMPDIR resolves against the
# cwd and would exempt the cwd tree, so it is never a root.
mkdir -p "$OUTSIDE_DIR/custom-tmpdir"
mk_bare "$OUTSIDE_DIR/custom-tmpdir/remote.git"
TMPDIR="$OUTSIDE_DIR/custom-tmpdir" expect_allow 'custom non-/tmp TMPDIR destination' \
  push "$OUTSIDE_DIR/custom-tmpdir/remote.git" main
TMPDIR=. expect_block 'relative TMPDIR is not a root' push "$OUTSIDE_DIR/repo.git" main
expect_block 'network remote main stays blocked' -C "$TMP/repo-example" push origin main
# A destination that is not a plain remote name stays guarded, whatever it
# would resolve to.
expect_block 'file:// destination stays guarded' push "file://$TMP/remote.git" main
expect_block 'file:// remote url stays guarded' \
  -c "remote.origin.url=file://$TMP/remote.git" -C "$TMP/repo-local" push origin main
expect_block 'remote name with a slash stays guarded' -C "$TMP/repo-slash" push team/up main
expect_block 'scp-style url stays guarded' -C "$TMP/repo-scp" push origin main
expect_block 'relative destination stays guarded' push ./remote.git main
expect_block 'relative remote url stays guarded' -C "$TMP/repo-rel" push origin main
expect_block 'remote defined in -c config stays guarded' \
  -c remote.up.url=ssh://example.invalid/x.git push up main
printf '%s\n' 'remote.gremote.url=ssh://example.invalid/x.git' > "$TMP/global-config"
GIT_CONFIG_GLOBAL="$TMP/global-config" \
  expect_block 'remote defined in global config stays guarded' push gremote main
(
  cd "$TMP/repo-empty" || exit 1
  expect_block 'unknown name with a matching directory stays guarded' push team2/up main
)
# The remote's url may be exactly one newline-free absolute path.
printf '%s\n%s\n' "remote.origin.url $TMP/remote.git" \
  "remote.origin.url $TMP/remote.git" > "$TMP/repo-two/config-remotes"
printf '%s\n%s\n' "remote.origin.pushurl $TMP/remote.git" \
  "remote.origin.url $TMP/remote.git" > "$TMP/repo-pushurl/config-remotes"
printf '%s\n' "remote.origin.url ../remote.git" > "$TMP/repo-rel/config-remotes"
expect_block 'two url values stay guarded' -C "$TMP/repo-two" push origin main
expect_block 'any pushurl stays guarded' -C "$TMP/repo-pushurl" push origin main
# A remote.<name>.vcs key hands the push to a git-remote-<vcs> helper
# that decides the destination itself, so the key must be completely
# absent even when the url alone would exempt the push; the same url
# without the key stays exempt.
expect_block 'remote vcs key stays guarded' \
  -c "remote.loc.url=$TMP/remote.git" -c remote.loc.vcs=foo push loc main
expect_allow 'remote url without vcs key' \
  -c "remote.loc.url=$TMP/remote.git" push loc main
# A remote.<name>.receivepack key chooses the program — and through it
# the repository — that receives the push, so it must also be
# completely absent even when the url alone would exempt the push.
expect_block 'remote receivepack key stays guarded' \
  -c "remote.loc.url=$TMP/remote.git" -c remote.loc.receivepack=X push loc main
TMPDIR= expect_block 'empty pushurl stays guarded' \
  -c 'remote.origin.pushurl=' -C "$TMP/repo-local" push origin main
TMPDIR= expect_block 'empty url stays guarded' \
  -c 'remote.origin.url=' -C "$TMP/repo-local" push origin main
# A newline inside the url value cannot survive a config value that the
# strict rule would exempt: the rule refuses every newline-bearing value
# outright, whether the newline would split one unusable URL into two
# well-formed ones or not. The values arrive through -c with real
# newlines, the way a quoted multi-line git config value reaches git.
expect_block 'newline in url stays guarded' \
  -C "$TMP/repo-local" -c $'remote.origin.url=git@example.invalid:x.git\n/tmp/t/ok.git' push origin main
expect_block 'two newlines in url stay guarded' \
  -C "$TMP/repo-local" -c $'remote.origin.url=git@example.invalid:x.git\n\n/tmp/t/ok.git' push origin main
# Outside the scope, unresolvable roots and escapes stay guarded.
TMPDIR= expect_block 'local path outside the scope stays guarded' push "$OUTSIDE_DIR/repo.git" main
printf '%s\n' "remote.origin.url $OUTSIDE_DIR/repo.git" > "$TMP/repo-outside-url/config-remotes"
TMPDIR= expect_block 'remote url outside the scope stays guarded' \
  -C "$TMP/repo-outside-url" push origin main
# A symlink under /tmp that points at a bare repository outside the scope
# carries the push out through its target; the resolved path decides.
ln -sfn "$OUTSIDE_DIR/repo.git" "$TMP/link-outside.git"
TMPDIR= expect_block 'symlink under /tmp to an outside bare repo stays guarded' \
  push "$TMP/link-outside.git" main
TMPDIR= expect_block 'path beside /tmp stays guarded' push /tmpfoo/x main
TMPDIR= expect_block 'dotdot escape from /tmp stays guarded' push /tmp/../etc main
TMPDIR=/nonexistent/a/b expect_block 'unresolvable TMPDIR stays guarded' push "$TMP/remote.git" main
# The resolved destination must be an existing bare repository: a gitfile
# (a linked worktree), a non-bare checkout, and the .git suffix lookups
# all stay guarded, while a bare repository whose own name ends in .git
# is the normal convention and stays exempt. Each guarded fixture is a
# real bare repository (mk_bare, so core.bare=true alone would exempt
# it) plus the one defect the test names, so removing that one check
# makes its test fail.
mk_bare "$TMP/wtgit"
printf '%s\n' 'gitdir: /nonexistent/real.git' > "$TMP/wtgit/.git"
mk_bare "$TMP/bare-with-suffix.git"
mk_bare "$TMP/suffixbase"
mk_bare "$TMP/suffixbase.git"
mk_bare "$TMP/suffixdotgit.git"
mk_bare "$TMP/suffixdotgit.git.git"
expect_block 'gitfile worktree stays guarded' push "$TMP/wtgit" main
# A checkout's own .git directory passes the shape checks, so the
# repository's config must say it is bare: core.bare read from the
# destination's config must be true, and a `-c core.bare=...` on the
# push itself must not answer for the destination.
mk_bare "$TMP/checkout.git"
printf '[core]\n\tbare = false\n' > "$TMP/checkout.git/config"
expect_block 'checkout .git directory stays guarded' push "$TMP/checkout.git" main
expect_block '-c core.bare does not answer for the destination' \
  -c core.bare=true push "$TMP/checkout.git" main
# The ref store must live where it is looked at: a commondir file (how a
# linked worktree points at its real repository), a symlinked refs or
# objects path that resolves outside the repository, or a symlink deeper
# in the tree would send the push somewhere the check never examined.
# Each fixture is a real bare repository plus the one defect the test
# names.
mk_bare "$TMP/repo-commondir"
printf '%s\n' "$OUTSIDE_DIR/repo.git" > "$TMP/repo-commondir/commondir"
mk_bare "$TMP/repo-refs-symlink"
rm -rf "$TMP/repo-refs-symlink/refs"
ln -sfn "$OUTSIDE_DIR/repo.git/refs" "$TMP/repo-refs-symlink/refs"
mk_bare "$TMP/repo-objects-symlink"
rm -rf "$TMP/repo-objects-symlink/objects"
ln -sfn "$OUTSIDE_DIR/repo.git/objects" "$TMP/repo-objects-symlink/objects"
mk_bare "$TMP/repo-nested-symlink"
mkdir -p "$TMP/repo-nested-symlink/refs/tags"
ln -sfn "$OUTSIDE_DIR/repo.git/refs/heads" "$TMP/repo-nested-symlink/refs/tags/release"
expect_block 'commondir pointing outside stays guarded' push "$TMP/repo-commondir" main
expect_block 'symlinked refs pointing outside stay guarded' push "$TMP/repo-refs-symlink" main
expect_block 'symlinked objects pointing outside stay guarded' push "$TMP/repo-objects-symlink" main
expect_block 'a nested symlink under refs stays guarded' \
  push "$TMP/repo-nested-symlink" main:refs/tags/release/main
mk_bare "$TMP/repo-reftable"
mkdir "$TMP/repo-reftable/reftable"
expect_block 'a reftable-format destination stays guarded' push "$TMP/repo-reftable" main
mkdir -p "$TMP/bare-no-config/objects" "$TMP/bare-no-config/refs"
printf '%s\n' 'ref: refs/heads/main' > "$TMP/bare-no-config/HEAD"
expect_block 'bare skeleton without core.bare stays guarded' push "$TMP/bare-no-config" main
expect_allow 'a .git-suffixed bare repository is allowed' push "$TMP/bare-with-suffix.git" main
expect_block 'existing path.git beside the path stays guarded' push "$TMP/suffixbase" main
expect_block 'path.git with its own .git stays guarded' push "$TMP/suffixdotgit.git" main
# A trailing slash must not hide the suffix lookups: git strips it when it
# resolves, so the guard checks the typed path without its trailing
# slashes too.
mk_bare "$TMP/fake"
mk_bare "$TMP/fake.git"
expect_block 'trailing slash does not hide path.git stays guarded' push "$TMP/fake/" main
# The option parser is an explicit allowlist scanned over every argument,
# before and after the destination alike: only valueless options may
# appear anywhere (short clusters of the letters f u q v n d, and the
# exact valueless long options), and anything else that starts with -
# keeps the guard — a value-taking option (--receive-pack, --exec,
# --repo, --push-option, -o), an abbreviation or = form of one, an
# unknown option, or a bare -, which git treats as a positional remote
# name. No value is ever skipped, so a destination after such a token is
# never trusted, and an option after the destination cannot redirect the
# push either.
expect_block 'unrecognised long option before destination stays guarded' \
  push --push-opt "$TMP/remote.git" main
expect_block 'abbreviated exec --e before destination stays guarded' \
  push --e "$TMP/remote.git" main
expect_block 'abbreviated exec --ex before destination stays guarded' \
  push --ex "$TMP/remote.git" main
expect_block 'option value form stays guarded' \
  push --push-option=X "$TMP/remote.git" main
expect_block 'receive-pack override stays guarded' \
  push --receive-pack X "$TMP/remote.git" main
expect_block 'exec override stays guarded' \
  push --exec X "$TMP/remote.git" main
expect_block 'bundled short cluster with o stays guarded' push -fo "$TMP/remote.git" main
expect_block 'bundled short cluster ending in o stays guarded' push -qo "$TMP/remote.git" main
expect_block 'bare dash as destination stays guarded' \
  -C "$TMP/repo-loc-dash" push - r HEAD:master
expect_block 'receive-pack after destination stays guarded' \
  push "$TMP/remote.git" main --receive-pack X
expect_block 'receive-pack = form after destination stays guarded' \
  push "$TMP/remote.git" main --receive-pack=X
expect_block 'exec after destination stays guarded' \
  push "$TMP/remote.git" main --exec X
expect_block 'abbreviated exec after destination stays guarded' \
  push "$TMP/remote.git" main --e X
expect_block 'push-option after destination stays guarded' \
  push "$TMP/remote.git" main -o X
expect_block 'push-option before destination stays guarded' \
  push --push-option X "$TMP/remote.git" main
expect_block 'repo override stays guarded' \
  push --repo "$TMP/remote.git" origin main
# The exemption is decided by the full-command-line allowlist scan: `--repo`
# is not on it, so a push carrying `--repo` never gets the exemption even
# when its remote names an exempt repository.
expect_block 'repo override to an exempt remote stays guarded' \
  push --repo "$TMP/remote.git" "$TMP/remote.git" main
expect_block 'unknown option after destination stays guarded' \
  push "$TMP/remote.git" main --unknown
expect_allow 'plain -f before exempt destination' push -f "$TMP/remote.git" main
expect_allow 'force after exempt destination' push "$TMP/remote.git" main --force
expect_allow 'plain -u before exempt destination' push -u "$TMP/remote.git" main
expect_allow 'tags before exempt destination' push --tags "$TMP/remote.git"
expect_allow 'set-upstream before exempt remote' \
  -C "$TMP/repo-loc-dash" push --set-upstream loc main
expect_allow 'dashdash before refspec with exempt destination' \
  push "$TMP/remote.git" -- main
# A destination containing a newline cannot be checked reliably: the
# command substitution reading it strips trailing newlines, so git would
# push to a path (possibly a symlink to somewhere else) different from
# the one that was checked. The literal path stays guarded.
expect_block 'destination with trailing newline stays guarded' \
  push "$TMP/remote.git"$'\n' main
# No insteadOf or pushInsteadOf rule whose value could prefix the
# destination may exist: git matches a rule's value as a prefix of the
# URL, and an exempt destination always starts with /, so an empty value
# (it matches every URL) or a value starting with / keeps the guard,
# whatever URL it would otherwise match — a rule for a network prefix
# (as a code-host login installs) is unrelated and harmless — and a
# failed rewrite lookup stays guarded too.
expect_block 'insteadOf rewrite keeps direct path guarded' \
  -c "url.ssh://example.invalid/x.git.insteadof=$TMP/remote.git" push "$TMP/remote.git" main
expect_block 'insteadOf rewrite keeps a remote url guarded' \
  -c "url.ssh://example.invalid/x.git.insteadof=$TMP/remote.git" \
  -C "$TMP/repo-local" push origin main
expect_block 'insteadOf key with a space stays guarded' \
  -c "url.ssh://example.invalid/x y.git.insteadof=$TMP/remote.git" push "$TMP/remote.git" main
STUB_CONFIG_RC=128 expect_block 'failed rewrite lookup stays guarded' push "$TMP/remote.git" main
# An unrelated insteadOf rule (a code-host rewrite like the one a gh
# login installs) must not take the exemption away: its value cannot
# prefix a local path. The key is spelled with a capital O the way a
# real config file would write it, so the stub's case-insensitive key
# handling is exercised too.
expect_allow 'unrelated insteadOf rule keeps the exemption' \
  -c 'url.https://github.com/.insteadOf=git@github.com:' push "$TMP/remote.git" main
expect_allow 'unrelated insteadOf rule keeps the remote-url exemption' \
  -c 'url.https://github.com/.insteadOf=git@github.com:' \
  -C "$TMP/repo-local" push origin main
# A rule whose value could prefix the destination keeps the guard: a
# value starting with /, and an empty value (it matches every URL).
expect_block 'insteadOf value starting with slash keeps direct path guarded' \
  -c 'url./elsewhere/.insteadof=/tmp/' push "$TMP/remote.git" main
expect_block 'pushInsteadOf value starting with slash keeps direct path guarded' \
  -c "url.x.pushinsteadof=$TMP" push "$TMP/remote.git" main
expect_block 'pushInsteadOf value starting with slash keeps a remote url guarded' \
  -c "url.x.pushinsteadof=$TMP" \
  -C "$TMP/repo-local" push origin main
expect_block 'empty insteadOf value keeps direct path guarded' \
  -c 'url.x.insteadof=' push "$TMP/remote.git" main
expect_block 'empty pushInsteadOf value keeps a remote url guarded' \
  -c 'url.x.pushinsteadof=' -C "$TMP/repo-local" push origin main
# A broken remote lookup fails closed: any unexpected status keeps the
# guard, and a lookup that re-enters the wrapper stops it outright.
STUB_CONFIG_RC=128 expect_block 'failed config lookup stays guarded' \
  -C "$TMP/repo-local" push origin main
STUB_CONFIG_RC=1 expect_block 'absent remote stays guarded' -C "$TMP/repo-local" push origin main
rc=0
out=$(STUB_CONFIG_RC=86 GIT_REAL_OVERRIDE="$TMP/git-e2e" python3 "$ROOT/test/run-with-timeout.py" 10 \
  "$ROOT/scripts/git-wrapper.sh" -C "$TMP/repo-local" push origin main 2>&1) || rc=$?
[ "$rc" -ne 0 ] || { echo 'should stop: config lookup re-entered the wrapper' >&2; exit 1; }
case "$out" in
  *"refusing to run"*) ;;
  *) echo "re-entered lookup stopped without guard message: $out" >&2; exit 1 ;;
esac
rc=0
out=$(STUB_CONFIG_RC=86 GIT_REAL_OVERRIDE="$TMP/git-e2e" python3 "$ROOT/test/run-with-timeout.py" 10 \
  "$ROOT/scripts/git-wrapper.sh" push "$TMP/remote.git" main 2>&1) || rc=$?
[ "$rc" -ne 0 ] || { echo 'should stop: rewrite lookup re-entered the wrapper' >&2; exit 1; }
case "$out" in
  *"refusing to run"*) ;;
  *) echo "re-entered rewrite lookup stopped without guard message: $out" >&2; exit 1 ;;
esac
# The pushurl lookup must also stop the wrapper on a re-entry with its
# refusal message printed, not silently.
rc=0
out=$(STUB_CONFIG_RC=86 GIT_REAL_OVERRIDE="$TMP/git-e2e" python3 "$ROOT/test/run-with-timeout.py" 10 \
  "$ROOT/scripts/git-wrapper.sh" -c "remote.origin.url=$TMP/remote.git" push origin main 2>&1) || rc=$?
[ "$rc" -ne 0 ] || { echo 'should stop: pushurl lookup re-entered the wrapper' >&2; exit 1; }
case "$out" in
  *"refusing to run"*) ;;
  *) echo "re-entered pushurl lookup stopped without guard message: $out" >&2; exit 1 ;;
esac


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
