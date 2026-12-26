#!/bin/bash
set -euo pipefail

GIT_REAL="${GIT_REAL_OVERRIDE:-/usr/libexec/git-real/git}"

# Refuse a GIT_REAL that resolves to this wrapper itself: directly, through a
# symlink, or through one of the wrapper-installed git paths. Every git call
# would otherwise re-enter the wrapper without end (each alias and config
# lookup forks another copy) and exhaust the container. The check runs in
# executed and sourced mode alike, before any function can call $GIT_REAL.
# An unset or empty override keeps the installed real binary, and falls back
# to a bare filename resolved on PATH only when that binary is absent; PATH
# must not name the wrapper.
if [ -n "${GIT_REAL_OVERRIDE:-}" ]; then
  GIT_REAL="${GIT_REAL_OVERRIDE}"
elif [ ! -e /usr/libexec/git-real/git ] && command -v git >/dev/null 2>&1; then
  GIT_REAL="$(command -v git)"
fi
__gw_self_real=$(readlink -f -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]:-$0}")
__gw_git_real_resolved=$(readlink -f -- "$GIT_REAL" 2>/dev/null || printf '%s' "$GIT_REAL")
for __gw_forbidden in "$__gw_self_real" /usr/bin/git /usr/libexec/git-core/git; do
  __gw_forbidden_real=$(readlink -f -- "$__gw_forbidden" 2>/dev/null || printf '%s' "$__gw_forbidden")
  if [ "$__gw_git_real_resolved" = "$__gw_forbidden_real" ]; then
    echo "git wrapper: GIT_REAL ($GIT_REAL) resolves to the wrapper itself ($__gw_forbidden_real); refusing to run" >&2
    exit 1
  fi
done
unset __gw_self_real __gw_git_real_resolved __gw_forbidden __gw_forbidden_real

# A wrapper re-entered from one of its own internal lookups is always a loop:
# git-real's config, remote get-url, --list-cmds and friends never run hooks,
# so the only way GW_INTERNAL can be set here is a shim or recursion evading
# the checks above. Refuse immediately with a distinct code (86) and let the
# parent fail closed on it.
if [ -n "${GW_INTERNAL:-}" ]; then
  echo "git wrapper: re-entered from an internal lookup (GW_INTERNAL); refusing to run" >&2
  exit 86
fi

# Run one internal git lookup with GW_INTERNAL exported so a re-entered
# wrapper exits 86 instead of recursing. Callers run this inside a command
# substitution, so the exit here cannot stop the wrapper by itself: the
# caller must capture $? and exit 1 itself when it is 86 (fail closed; the
# refusal message has already been printed here). Any other status is
# passed through for the caller to tolerate. Git's stderr is suppressed.
# Usage: __gw_lookup <reentry-message> cmd args...
__gw_lookup() {
  local message="$1"
  shift
  local rc=0
  GW_INTERNAL=1 "$GIT_REAL" "$@" 2>/dev/null || rc=$?
  if [ "$rc" -eq 86 ]; then
    echo "git wrapper: $message; refusing to run" >&2
    exit 86
  fi
  return "$rc"
}

# Count wrapper entries so an unexpected nesting loop fails closed even if a
# future change evades the checks above. Legitimate nesting through hooks and
# aliases stays far below this cap. One to three digits are accepted, so an
# overlong value cannot overflow or be misread, and `10#` keeps a leading
# zero from being taken as octal.
case "${GW_DEPTH:-0}" in
  [0-9]|[0-9][0-9]|[0-9][0-9][0-9]) ;;
  *)
    echo "git wrapper: GW_DEPTH is not a number of at most three digits ('${GW_DEPTH-}'); refusing to run" >&2
    exit 1
    ;;
esac
: "${GW_DEPTH:=0}"
GW_DEPTH=$((10#$GW_DEPTH + 1))
export GW_DEPTH
if [ "$GW_DEPTH" -gt 16 ]; then
  echo "git wrapper: nested git wrapper depth exceeded (GW_DEPTH=$GW_DEPTH); refusing to run" >&2
  exit 1
fi

GW_GLOBAL_OPTS=()
GW_PUSH_ARGS=()
GW_BUILTINS_LOADED=0
GW_BUILTINS=""
GW_DEPRECATED=""
GW_EXEC_PATH=""
GW_ALIAS_VALUES=()

# Normalize a refname to its full form. Short names (e.g. "main") are
# interpreted as branches under refs/heads/. Anything already under refs/
# is left alone.
__gw_to_full_refname() {
  case "$1" in
    refs/*) printf '%s' "$1" ;;
    *)      printf 'refs/heads/%s' "$1" ;;
  esac
}

# Emit the protected-ref allowlist in full-refname form, one per line.
# Reads GIT_PROTECTED_BRANCHES at call time so tests (and operators) can
# override the list per-invocation.
__gw_protected_refs() {
  local p
  for p in ${GIT_PROTECTED_BRANCHES:-main master}; do
    __gw_to_full_refname "$p"
    printf '\n'
  done
}

# Check if a normalised refname matches the protected allowlist.
__gw_is_protected_ref() {
  local candidate="$1" pref
  while IFS= read -r pref; do
    [ -z "$pref" ] && continue
    [ "$candidate" = "$pref" ] && return 0
  done < <(__gw_protected_refs)
  return 1
}

# Normalize one push URL to host/path (for example,
# github.com/acme/widgets).
__gw_normalize_push_url() {
  local url="$1" host path
  [ -n "$url" ] || return 1
  case "$url" in *$'\n'*|*$'\r'*) return 1 ;; esac
  case "$url" in *://*) url="${url#*://}" ;; esac
  url="${url#*@}"
  case "$url" in *:*) url="${url%%:*}/${url#*:}" ;; esac
  url="${url%/}"
  url="${url%.git}"
  case "$url" in */*) ;; *) return 1 ;; esac
  host="${url%%/*}"
  path="${url#*/}"
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  [ -n "$host" ] && [ -n "$path" ] || return 1
  printf '%s/%s' "$host" "$path"
}

__gw_is_exempt_push_url() {
  local url="$1" identity exempt normalized_exempt
  identity=$(__gw_normalize_push_url "$url") || return 1
  for exempt in ${GIT_PROTECTED_BRANCH_EXEMPT_REPOS:-}; do
    normalized_exempt=$(__gw_normalize_push_url "$exempt") || continue
    [ "$identity" = "$normalized_exempt" ] && return 0
  done
  return 1
}

# Resolve the actual push destination(s). Every URL must match a
# host-controlled exemption; mixed or unparseable multi-pushurl remotes fail
# closed. Repository-local identity never authorizes the exemption.
__gw_is_branch_exempt_destination() {
  local destination="$1" urls url saw_url=0
  case "$destination" in *$'\n'*|*$'\r'*) return 1 ;; esac
  case "$destination" in
    *://*|*@*:*|*/*) urls="$destination" ;;
    *)
      __gw_rc=0
      urls=$(__gw_lookup 'internal remote lookup re-entered the wrapper' ${GW_GLOBAL_OPTS[@]+"${GW_GLOBAL_OPTS[@]}"} remote get-url --push --all "$destination") || __gw_rc=$?
      if [ "$__gw_rc" -eq 86 ]; then exit 1; fi
      ;;
  esac
  [ -n "$urls" ] || return 1
  while IFS= read -r url; do
    [ -n "$url" ] || return 1
    saw_url=1
    __gw_is_exempt_push_url "$url" || return 1
  done <<< "$urls"
  [ "$saw_url" -eq 1 ] || return 1
  return 0
}

# True when an insteadOf or pushInsteadOf rule exists whose value could
# prefix a local-path destination: git matches a rule's value as a prefix
# of the URL, and an exempt destination always starts with `/`, so only a
# value that is empty (it matches every URL) or starts with `/` can
# redirect such a push; a rule for `https://github.com/` (as a gh login
# installs) is unrelated and harmless here. The values are read
# NUL-delimited with `config -z --get-regexp` the way git prints them:
# each record is the key, a newline, the value, and a NUL. A value
# containing a newline, an unexpected record shape, or any lookup status
# other than "none found", keeps the guard; a status of 86 (an internal
# lookup re-entered the wrapper) stops the wrapper outright, as at the
# other call sites.
__gw_url_is_rewritten() {
  local out __gw_rc=0 record value
  out=$(__gw_lookup 'internal config lookup re-entered the wrapper' ${GW_GLOBAL_OPTS[@]+"${GW_GLOBAL_OPTS[@]}"} \
    config -z --get-regexp $'^url\\..*\\.(insteadof|pushinsteadof)$' | tr '\0' '\037') || __gw_rc=$?
  [ "$__gw_rc" -eq 86 ] && {
    echo "git wrapper: internal config lookup re-entered the wrapper; refusing to run" >&2
    exit 1
  }
  case "$__gw_rc" in
    0)
      # One record per unit separator (the NUL mapped to \037, a byte no
      # config value can carry, since a command substitution cannot hold
      # NUL bytes): <key>\n<value>.
      while IFS= read -r -d $'\037' record; do
        case "$record" in
          *$'\n'*) value=${record#*$'\n'} ;;
          *) return 0 ;;
        esac
        # A value with a newline cannot be checked as a prefix safely.
        case "$value" in *$'\n'*|*$'\r'*) return 0 ;; esac
        case "$value" in
          ''|/*) return 0 ;;
        esac
      done <<< "$out"
      return 1
      ;;
    1) return 1 ;;
    *) return 0 ;;
  esac
}

# Print the first positional argument after `git push` — the destination —
# after scanning every argument, before and after it alike, against an
# explicit allowlist of valueless options. Nothing is printed when every
# argument is an option.
#
# The allowlist is closed: before `--`, every token that starts with `-`
# (wherever it sits, before or after the destination) must be one of the
# valueless options listed below — a short cluster made only of the letters
# f u q v n d, or one of the exact long options — and anything else that
# starts with `-` fails closed. No value-taking option is skipped and no
# value is consumed here: an option whose value git would read as the next
# argument (--receive-pack, --exec, --repo, --push-option, -o, an
# abbreviation of one of them, or a `--opt=value` form) keeps the guard, as
# does a bare `-`, which git treats as a positional (a remote named `-`)
# while this parser could mistake a following refspec for the destination.
# `--` switches to positional-only mode for the remaining arguments. Every
# argument is scanned, before and after the first positional alike: an
# option after the destination is still an option to git (it could choose
# the receiving program or redirect the push), so the scan cannot stop at
# the destination.
__gw_push_destination() {
  local seen_dashdash=0 arg destination=
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    if [ "$seen_dashdash" -eq 0 ]; then
      case "$arg" in
        --)
          seen_dashdash=1
          continue
          ;;
        # Valueless short-option clusters: each letter is a valueless
        # git push option (f force, u set-upstream, q quiet, v verbose,
        # n dry-run, d delete), so a cluster of only these letters takes
        # no value and cannot hide the destination. The letters are
        # spelled out: a letter range in a pattern is locale-dependent
        # under some collations and rejected by lint.
        -[fuvqnd]*)
          case "${arg#-}" in
            *[!fuvqnd]*) return 1 ;;
          esac
          continue
          ;;
        # Exact valueless long options, no = form, no abbreviation: a
        # value-taking option (--receive-pack, --exec, --repo,
        # --push-option, -o) or an unknown option could read the
        # destination as its value or change the receiving program, so
        # everything not on this list stays guarded.
        --force|--force-with-lease|--tags|--follow-tags|--all|--branches|--mirror|--delete|--set-upstream|--quiet|--verbose|--dry-run|--no-verify|--atomic|--prune|--porcelain|--progress|--no-progress|--thin|--no-thin)
          continue
          ;;
        # Anything else that starts with - (including a bare -, which
        # git treats as a positional remote name) fails closed.
        -*) return 1 ;;
      esac
    fi
    # The first positional is the destination. One containing a newline
    # cannot be checked reliably: the command substitution this
    # function's caller wraps around it strips trailing newlines, so git
    # would push to a path (possibly a symlink to somewhere else)
    # different from the one that was checked. Stay guarded, like the
    # configured-URL branch does for its values. The scan keeps going
    # either way: an option later in the command line is still an option
    # to git.
    if [ -z "$destination" ]; then
      case "$arg" in
        *$'\n'*) return 1 ;;
      esac
      destination=$arg
    fi
  done
  [ -n "$destination" ] || return 1
  printf '%s\n' "$destination"
  return 0
}

# True when the push destination P is an existing bare repository directory
# under /tmp or, when TMPDIR is set, non-empty and absolute, under $TMPDIR.
# P must be absolute and is resolved with `readlink -f` (resolving `..`,
# redundant slashes and symlinks); the resolved path must equal or sit below
# `readlink -f /tmp` or `readlink -f "$TMPDIR"`, with an unset or empty
# TMPDIR root skipped and a relative TMPDIR never a root (it resolves
# against the cwd and would exempt the cwd tree). The repository must be
# bare as git would use it:
# P/HEAD is a regular file, P/objects and P/refs are directories, and
# P/.git does not exist — a gitfile P/.git (how every linked worktree
# points at its real repository) or a non-bare checkout stays guarded —
# and the repository's own config must set core.bare to true, read with
# the resolved path as --git-dir (a checkout's .git directory passes the
# skeleton checks but its config says bare=false), as do worktrees
# through the suffix lookups: neither the path as typed with
# a .git suffix (P.git) nor P.git/.git may exist, with the typed path's
# trailing slashes stripped first. A commondir file, a symlinked
# objects or refs path (objects, refs, refs/heads, refs/tags, and
# packed-refs or HEAD when they exist) that resolves outside the
# repository, or any symlink at all below refs or objects, keeps the
# guard — the store the push would write to must be the one that was
# checked, with no symlink anywhere in the ref or object store. A path
# that cannot be resolved, or a set root that cannot be resolved, fails
# closed.
__gw_local_push_url_in_scope() {
  local path="$1" root resolved typed
  case "$path" in
    /*) : ;;
    *)  return 1 ;;
  esac
  [ -n "$path" ] || return 1
  resolved=$(readlink -f -- "$path" 2>/dev/null) || return 1
  [ -n "$resolved" ] || return 1
  local in_scope=0 __gw_rc=0 __gw_bare=''
  root=$(readlink -f -- /tmp 2>/dev/null) || root=''
  if [ -n "$root" ]; then
    case "$resolved" in
      "$root"|"$root"/*) in_scope=1 ;;
    esac
  fi
  # A set but unresolvable TMPDIR root fails closed even when the path
  # already sits under /tmp: the guard cannot know where such a TMPDIR
  # would place a destination. An unset, empty or relative TMPDIR is
  # skipped — a relative TMPDIR resolves against the cwd, which would
  # make the cwd tree exempt wherever the wrapper runs, so only an
  # absolute TMPDIR counts as a root.
  case "${TMPDIR:-}" in
    /*)
      root=$(readlink -f -- "$TMPDIR" 2>/dev/null) || return 1
      [ -n "$root" ] || return 1
      case "$resolved" in
        "$root"|"$root"/*) in_scope=1 ;;
      esac
      ;;
  esac
  [ "$in_scope" -eq 1 ] || return 1
  # An existing bare repository only: HEAD a regular file, objects and
  # refs directories, and no .git inside — a gitfile would make this a
  # linked worktree pointing somewhere the suffix check cannot follow.
  [ -f "$resolved/HEAD" ] || return 1
  [ -d "$resolved/objects" ] || return 1
  [ -d "$resolved/refs" ] || return 1
  [ ! -e "$resolved/.git" ] || return 1
  [ ! -L "$resolved/.git" ] || return 1
  # A commondir file would relocate the ref store to another repository
  # (this is how linked worktrees point at their real one), so its mere
  # presence keeps the guard.
  [ ! -e "$resolved/commondir" ] || return 1
  # A reftable-format repository keeps its refs in a reftable directory,
  # which the loose-refs checks below do not cover, so any reftable
  # entry — file, directory or symlink — keeps the guard.
  [ ! -e "$resolved/reftable" ] && [ ! -L "$resolved/reftable" ] || return 1
  # The ref store must live where it is looked at: a symlinked objects
  # or refs directory (or one of their standard children) could send the
  # pushed objects and refs anywhere on the filesystem. Every one of
  # these paths that exists must resolve, after readlink -f, under the
  # resolved repository path itself; a path that cannot be resolved
  # fails closed too. Beyond the standard names, any symlink at all
  # below refs or objects keeps the guard: a symlink deeper in the tree,
  # such as refs/tags/release pointing at another repository's refs,
  # would let a refspec path like refs/tags/release/main write outside
  # the checked tree. A find error fails closed as well.
  local store_name store_real nested=''
  for store_name in objects refs refs/heads refs/tags packed-refs HEAD; do
    [ -e "$resolved/$store_name" ] || continue
    store_real=$(readlink -f -- "$resolved/$store_name" 2>/dev/null) || return 1
    [ -n "$store_real" ] || return 1
    case "$store_real" in
      "$resolved"|"$resolved"/*) : ;;
      *) return 1 ;;
    esac
  done
  nested=$(find "$resolved/refs" "$resolved/objects" -type l -print -quit 2>/dev/null) || return 1
  [ -z "$nested" ] || return 1
  # The skeleton above would also pass for a checkout's own .git
  # directory, so the repository's config must say it is bare: core.bare
  # read with the resolved path as --git-dir must be exactly one value,
  # true. The push's own global options are deliberately not passed: a
  # `-c core.bare=...` on the command line must not answer for the
  # destination. A missing key, a second value, an embedded newline, any
  # value other than true, or an unexpected lookup status stays
  # guarded; a re-entry stops the wrapper.
  __gw_rc=0
  __gw_bare=$(__gw_lookup 'internal config lookup re-entered the wrapper' \
    --git-dir="$resolved" config --get-all core.bare) || __gw_rc=$?
  case "$__gw_rc" in
    86)
      echo "git wrapper: internal config lookup re-entered the wrapper; refusing to run" >&2
      exit 1
      ;;
    0) [ "$__gw_bare" = true ] || return 1 ;;
    *) return 1 ;;
  esac
  # Git also tries the path as typed with a .git suffix and that suffix's
  # .git; neither may exist, or the push would land in a repository this
  # check never examined. Trailing slashes are stripped first so a typed
  # path like /tmp/x/fake/ is checked for /tmp/x/fake.git too.
  typed=$path
  while [ "$typed" != "${typed%/}" ]; do typed=${typed%/}; done
  [ ! -e "$typed.git" ] || return 1
  [ ! -L "$typed.git" ] || return 1
  [ ! -e "$typed.git/.git" ] || return 1
  [ ! -L "$typed.git/.git" ] || return 1
  return 0
}

# True when the push destination is exempt: a single local repository under
# /tmp or, when set, non-empty and absolute, $TMPDIR, reached in one of two
# strict forms only. Everything else stays guarded.
#
# 1. Destination form:
#   (a) a literal absolute path argument starting with `/` — git refuses a
#       remote name that starts with a slash, so the lookup is skipped and
#       the path itself is checked; a destination containing a newline
#       stays guarded (the command substitution reading it would strip
#       trailing newlines, so the checked path could differ from the one
#       git pushes to); or
#   (b) a remote name matching [A-Za-z0-9._-]+ (no slash, no colon), where
#       remote.<n>.pushurl, remote.<n>.vcs and remote.<n>.receivepack are
#       completely absent (any value, even empty, stays guarded; a vcs
#       key hands the push to a git-remote-<vcs> helper and a
#       receivepack key chooses the receiving program, both of which
#       could decide a destination of their own) and
#       remote.<n>.url has exactly one value, read
#       NUL-delimited (`config -z --get-all`, each record a bare value with
#       no key, git's own format) and that value must be newline-free and
#       an absolute path starting with `/`.
#   No file:// support at all: any file:// destination or URL stays
#   guarded, and so does every relative path or URL, wherever git would
#   resolve it from. The destination parser runs an explicit allowlist
#   over every argument, before and after the destination alike: only
#   valueless options may appear anywhere — short clusters made only of
#   the letters f u q v n d, and the exact long options --force,
#   --force-with-lease (no = form), --tags, --follow-tags, --all,
#   --branches, --mirror, --delete, --set-upstream, --quiet, --verbose,
#   --dry-run, --no-verify, --atomic, --prune, --porcelain, --progress,
#   --no-progress, --thin, --no-thin — and anything else that starts
#   with `-` keeps the guard: a value-taking option (--receive-pack,
#   --exec, --repo, --push-option, -o), an abbreviation or = form of
#   one, or an unknown option could read the destination as its value
#   or choose the receiving program, and a bare `-` is a positional
#   (a remote named `-`) that this parser could never tell from an
#   option. No value is ever skipped or consumed: whatever follows such
#   a token is not trusted. `--` switches to positional-only mode, and
#   a destination containing a newline stays guarded (the command
#   substitution reading it would strip trailing newlines, so the
#   checked path could differ from the one git pushes to).
# 2. No insteadOf or pushInsteadOf rule whose value is empty or starts
#    with / may exist in the effective configuration (only such a value
#    could prefix a local-path destination; a network-prefix rewrite is
#    unrelated), and a failed rewrite lookup stays guarded.
# 3. The path (after readlink -f) must be an existing bare repository in
#    the scope whose config sets core.bare to true, with the suffix
#    lookups ruled out on the typed path with its trailing slashes
#    stripped, no commondir file, and every ref-store path that exists
#    resolving under the repository with no symlink anywhere below refs
#    or objects (see __gw_local_push_url_in_scope).
# 4. Every lookup runs through __gw_lookup with the push's global options;
#    any status other than "found" or "absent" stays guarded, and 86 stops
#    the wrapper.
__gw_is_local_push_destination() {
  local destination url __gw_rc=0
  destination=$(__gw_push_destination "$@") || return 1
  [ -n "$destination" ] || return 1
  case "$destination" in
    /*)
      url="$destination"
      ;;
    *)
      # A remote name may contain only letters, digits, dots, underscores
      # and hyphens — no slash, no colon, no scheme. The letters are
      # spelled out: a letter range in a pattern is locale-dependent
      # under some collations and rejected by lint.
      case "$destination" in
        *[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*|'') return 1 ;;
      esac
      # No pushurl at all: any value, even an empty one, stays guarded.
      # The lookup runs in a subshell: inside it __gw_lookup's exit 86
      # only ends the subshell, so the status is captured below and the
      # 86) arm prints the refusal and exits 1, like the 86 handling
      # everywhere else; the redirected stdout is unused.
      __gw_rc=0
      ( __gw_lookup 'internal config lookup re-entered the wrapper' ${GW_GLOBAL_OPTS[@]+"${GW_GLOBAL_OPTS[@]}"} \
        config --get-all "remote.$destination.pushurl" ) >/dev/null || __gw_rc=$?
      case "$__gw_rc" in
        1) : ;;
        0) return 1 ;;
        86)
          echo "git wrapper: internal config lookup re-entered the wrapper; refusing to run" >&2
          exit 1
          ;;
        *) return 1 ;;
      esac
      # A remote.<n>.vcs key hands the push to a git-remote-<vcs>
      # helper, which decides where the push lands on its own, so the
      # key must be completely absent: any value, even an empty one,
      # stays guarded. The lookup runs in a subshell like the pushurl
      # one above.
      __gw_rc=0
      ( __gw_lookup 'internal config lookup re-entered the wrapper' ${GW_GLOBAL_OPTS[@]+"${GW_GLOBAL_OPTS[@]}"} \
        config --get-all "remote.$destination.vcs" ) >/dev/null || __gw_rc=$?
      case "$__gw_rc" in
        1) : ;;
        0) return 1 ;;
        86)
          echo "git wrapper: internal config lookup re-entered the wrapper; refusing to run" >&2
          exit 1
          ;;
        *) return 1 ;;
      esac
      # A remote.<n>.receivepack key chooses the program — and through
      # it the repository — that receives the push, so it must also be
      # completely absent, like pushurl and vcs above. The lookup runs
      # in a subshell like the pushurl one above.
      __gw_rc=0
      ( __gw_lookup 'internal config lookup re-entered the wrapper' ${GW_GLOBAL_OPTS[@]+"${GW_GLOBAL_OPTS[@]}"} \
        config --get-all "remote.$destination.receivepack" ) >/dev/null || __gw_rc=$?
      case "$__gw_rc" in
        1) : ;;
        0) return 1 ;;
        86)
          echo "git wrapper: internal config lookup re-entered the wrapper; refusing to run" >&2
          exit 1
          ;;
        *) return 1 ;;
      esac
      # Exactly one url value, read NUL-delimited with no key: git prints
      # value\0 per value. A command substitution cannot hold NUL bytes
      # (bash drops them with a stderr warning), so each record delimiter
      # is mapped to the unit separator first — a byte no config value can
      # carry — and the single trailing separator is stripped below. One
      # clean value arrives whole; anything else survives as an embedded
      # separator or newline (a second value, a newline inside the value,
      # a trailing newline) and is guarded. The pipefail'd pipeline keeps
      # the lookup's own status.
      local url
      __gw_rc=0
      url=$(__gw_lookup 'internal config lookup re-entered the wrapper' ${GW_GLOBAL_OPTS[@]+"${GW_GLOBAL_OPTS[@]}"} \
        config -z --get-all "remote.$destination.url" 2>/dev/null | tr '\0' '\037') || __gw_rc=$?
      if [ "$__gw_rc" -eq 86 ]; then
        echo "git wrapper: internal config lookup re-entered the wrapper; refusing to run" >&2
        exit 1
      fi
      [ "$__gw_rc" -eq 0 ] || return 1
      url=${url%$'\037'}
      # One value exactly: a second value or a newline anywhere in the
      # value (leading, embedded, trailing) stays guarded, as does an
      # empty value; the value must be an absolute path.
      [ -n "$url" ] || return 1
      case "$url" in
        *$'\037'*) return 1 ;;
        *$'\n'*) return 1 ;;
        /*) : ;;
        *) return 1 ;;
      esac
      ;;
  esac
  # The predicate returns 0 when a rewrite rule whose value could prefix
  # the destination exists (stay guarded) and 1 when none does.
  __gw_url_is_rewritten && return 1
  __gw_local_push_url_in_scope "$url" || return 1
  return 0
}

# Returns 0 if the push should be blocked, 1 if it should be allowed.
# Args: everything after `git push` (the subcommand has already been consumed).
should_block_push() {
  local seen_dashdash=0
  local positionals=()
  local arg

  while [ $# -gt 0 ]; do
    arg="$1"; shift
    if [ "$seen_dashdash" -eq 0 ]; then
      case "$arg" in
        --)
          seen_dashdash=1
          continue
          ;;
        # Options taking a value as the *next* argument. Skipping just the
        # flag would leave the value to be parsed as the remote, letting
        # `-o foo origin HEAD:main` smuggle a protected destination past us.
        --repo|--push-option|--receive-pack|--exec|-o)
          [ $# -gt 0 ] && shift
          continue
          ;;
        -*)
          continue
          ;;
      esac
    fi
    positionals+=("$arg")
  done

  # No remote → nothing to protect; let the real git surface its own error.
  [ "${#positionals[@]}" -eq 0 ] && return 1

  __gw_is_branch_exempt_destination "${positionals[0]}" && return 1

  # Under `set -u`, bash before 4.4 treats an expansion of an empty array as
  # an unbound variable, so every possibly-empty `[@]` expansion uses the
  # `${arr[@]+"${arr[@]}"}` idiom below.
  local refspecs=(${positionals[@]+"${positionals[@]:1}"})

  # `git push <remote>` with no refspec pushes the current branch. Block
  # iff HEAD points at a protected ref.
  if [ "${#refspecs[@]}" -eq 0 ]; then
    local head_ref __gw_rc=0
    head_ref=$(__gw_lookup 'internal HEAD lookup re-entered the wrapper' ${GW_GLOBAL_OPTS[@]+"${GW_GLOBAL_OPTS[@]}"} symbolic-ref HEAD) || __gw_rc=$?
    if [ "$__gw_rc" -eq 86 ]; then exit 1; fi
    [ -z "$head_ref" ] && return 1
    __gw_is_protected_ref "$head_ref" && return 0
    return 1
  fi

  local refspec stripped dst norm
  for refspec in ${refspecs[@]+"${refspecs[@]}"}; do
    # Drop the leading `+` force marker so `+HEAD:refs/heads/main` is parsed
    # as `HEAD:refs/heads/main`.
    stripped="${refspec#+}"
    case "$stripped" in
      *:*) dst="${stripped##*:}" ;;
      *)   dst="$stripped" ;;
    esac
    # Empty dst with no source (rare; e.g. a stray `:`) — skip.
    [ -z "$dst" ] && continue
    norm=$(__gw_to_full_refname "$dst")
    __gw_is_protected_ref "$norm" && return 0
  done

  return 1
}

# Returns 0 if the push includes one or more tags, 1 otherwise.
# Covers the documented forms: `--tags`, `--follow-tags`, `--mirror`, an
# explicit `refs/tags/<name>` refspec destination, and the `<remote> tag
# <name>` two-word shorthand.
should_block_tag_push() {
  local seen_dashdash=0
  local positionals=()
  local arg

  while [ $# -gt 0 ]; do
    arg="$1"; shift
    if [ "$seen_dashdash" -eq 0 ]; then
      case "$arg" in
        --)
          seen_dashdash=1
          continue
          ;;
        --tags|--follow-tags|--mirror)
          return 0
          ;;
        --repo|--push-option|--receive-pack|--exec|-o)
          [ $# -gt 0 ] && shift
          continue
          ;;
        -*)
          continue
          ;;
      esac
    fi
    positionals+=("$arg")
  done

  # `git push <remote> tag <name>` — documented shorthand for pushing a
  # single tag.
  if [ "${#positionals[@]}" -ge 3 ] && [ "${positionals[1]}" = "tag" ]; then
    return 0
  fi

  local refspecs=(${positionals[@]+"${positionals[@]:1}"})
  local refspec stripped dst
  for refspec in ${refspecs[@]+"${refspecs[@]}"}; do
    stripped="${refspec#+}"
    case "$stripped" in
      *:*) dst="${stripped##*:}" ;;
      *)   dst="$stripped" ;;
    esac
    [ -z "$dst" ] && continue
    case "$dst" in
      refs/tags/*) return 0 ;;
    esac
  done

  return 1
}

# Parse leading Git global options from one argv. Sets:
# __gw_parsed_globals (options collected), __gw_parsed_rest (subcommand and
# args, or args starting at an unrecognised option), __gw_parsed_unknown (1 if
# parsing stopped on an option we do not recognise).
__gw_split_globals() {
  __gw_parsed_globals=()
  __gw_parsed_rest=()
  __gw_parsed_unknown=0
  local -a args=("$@")
  local i=0 n=${#args[@]} arg

  while [ "$i" -lt "$n" ]; do
    arg="${args[$i]}"
    case "$arg" in
      -C|-c|--git-dir|--work-tree|--namespace|--config-env|--exec-path|--super-prefix|--list-cmds|--attr-source|--shallow-file)
        __gw_parsed_globals+=("$arg")
        if [ $((i + 1)) -lt "$n" ]; then
          __gw_parsed_globals+=("${args[$((i + 1))]}")
          i=$((i + 2))
        else
          i=$((i + 1))
        fi
        ;;
      --git-dir=*|--work-tree=*|--namespace=*|--config-env=*|--exec-path=*|--super-prefix=*|--list-cmds=*|--attr-source=*)
        __gw_parsed_globals+=("$arg")
        i=$((i + 1))
        ;;
      -p|-P|--paginate|--no-pager|--bare|--no-replace-objects|--literal-pathspecs|--glob-pathspecs|--noglob-pathspecs|--icase-pathspecs|--no-optional-locks|--no-advice|--no-lazy-fetch|-v|--version|-h|--help|--html-path|--man-path|--info-path)
        __gw_parsed_globals+=("$arg")
        i=$((i + 1))
        ;;
      -*)
        __gw_parsed_unknown=1
        while [ "$i" -lt "$n" ]; do
          __gw_parsed_rest+=("${args[$i]}")
          i=$((i + 1))
        done
        return 0
        ;;
      *)
        while [ "$i" -lt "$n" ]; do
          __gw_parsed_rest+=("${args[$i]}")
          i=$((i + 1))
        done
        return 0
        ;;
    esac
  done
  return 0
}

# Run the push guard with the collected global options and report the same
# messages as before.
__gw_enforce_push() {
  # A push whose destination is a disposable test repository under /tmp
  # or $TMPDIR skips both the tag and the protected-branch check.
  # Every other destination, local or network, keeps the usual blocks.
  if __gw_is_local_push_destination "$@"; then
    return 0
  fi
  if should_block_tag_push "$@"; then
    echo "git push of tags is blocked inside this container" >&2
    return 1
  fi
  if should_block_push "$@"; then
    echo "git push to a protected branch is blocked inside this container" >&2
    echo "Protected branches: ${GIT_PROTECTED_BRANCHES:-main master}" >&2
    return 1
  fi
  return 0
}

# True when the token contains quoting or backslash characters that the
# alias parser must not guess about.
__gw_token_has_quote_or_backslash() {
  case "$1" in
    *"'"*|*'"'*|*\\*) return 0 ;;
  esac
  return 1
}

# True when an alias value contains quoting, a backslash or a newline.
__gw_alias_has_quoting() {
  case "$1" in
    *"'"*|*'"'*|*\\*|*$'\n'*) return 0 ;;
  esac
  return 1
}

# True when the name is a Git builtin or an existing git-<name> command, so a
# plain alias with that name is ignored by Git and must not be resolved here.
# Deprecated builtins are excluded because Git still lets an alias with such a
# name run. The builtin and deprecated lists are computed at most once per
# call, only when an alias exists.
__gw_is_git_builtin_or_command() {
  local name="$1"
  shift
  if [ "$GW_BUILTINS_LOADED" -eq 0 ]; then
    __gw_rc=0
    GW_BUILTINS=$(__gw_lookup 'internal builtin list lookup re-entered the wrapper' ${1+"$@"} --list-cmds=builtins) || __gw_rc=$?
    if [ "$__gw_rc" -eq 86 ]; then exit 1; fi
    __gw_rc=0
    GW_DEPRECATED=$(__gw_lookup 'internal deprecated list lookup re-entered the wrapper' ${1+"$@"} --list-cmds=deprecated) || __gw_rc=$?
    if [ "$__gw_rc" -eq 86 ]; then exit 1; fi
    if [ -n "$GW_DEPRECATED" ]; then
      GW_DEPRECATED="$GW_DEPRECATED
pack-redundant
whatchanged"
    else
      GW_DEPRECATED="pack-redundant
whatchanged"
    fi
    __gw_rc=0
    GW_EXEC_PATH=$(__gw_lookup 'internal exec-path lookup re-entered the wrapper' ${1+"$@"} --exec-path) || __gw_rc=$?
    if [ "$__gw_rc" -eq 86 ]; then exit 1; fi
    GW_BUILTINS_LOADED=1
  fi
  local line
  while IFS= read -r line; do
    if [ "$line" = "$name" ]; then
      return 1
    fi
  done <<< "$GW_DEPRECATED"
  while IFS= read -r line; do
    if [ "$line" = "$name" ]; then
      return 0
    fi
  done <<< "$GW_BUILTINS"
  if command -v "git-$name" >/dev/null 2>&1; then
    return 0
  fi
  if [ -n "$GW_EXEC_PATH" ] && [ -x "$GW_EXEC_PATH/git-$name" ]; then
    return 0
  fi
  return 1
}

# Look up both alias spellings. Git can have alias.<name> and
# alias.<name>.command set together, so both values must be considered.
__gw_get_alias_values() {
  local name="$1"
  shift
  GW_ALIAS_VALUES=()
  local value
  __gw_rc=0
  value=$(__gw_lookup 'internal alias lookup re-entered the wrapper' ${1+"$@"} config --get "alias.$name") || __gw_rc=$?
  if [ "$__gw_rc" -eq 86 ]; then exit 1; fi
  if [ -n "$value" ]; then
    GW_ALIAS_VALUES+=("$value")
  fi
  __gw_rc=0
  value=$(__gw_lookup 'internal alias lookup re-entered the wrapper' ${1+"$@"} config --get "alias.$name.command") || __gw_rc=$?
  if [ "$__gw_rc" -eq 86 ]; then exit 1; fi
  if [ -n "$value" ]; then
    GW_ALIAS_VALUES+=("$value")
  fi
  [ "${#GW_ALIAS_VALUES[@]}" -gt 0 ]
}

# Resolve one alias chain. Positional arguments are:
#   depth cmd arg_count global_count visited_count args... globals... visited...
# Returns 0 when an allowed push expansion was found (setting GW_GLOBAL_OPTS
# and GW_PUSH_ARGS), 1 for no push expansion, and 2 when the guard must fail
# closed.
__gw_resolve_alias_step() {
  local depth="$1" cmd="$2" argc="$3" gargc="$4" vc="$5"
  shift 5
  local -a args=() globals=() visited=()
  local i
  for ((i = 0; i < argc; i++)); do
    args+=("$1")
    shift
  done
  for ((i = 0; i < gargc; i++)); do
    globals+=("$1")
    shift
  done
  for ((i = 0; i < vc; i++)); do
    visited+=("$1")
    shift
  done

  local seen=0 v
  for v in ${visited[@]+"${visited[@]}"}; do
    if [ "$v" = "$cmd" ]; then
      seen=1
      break
    fi
  done
  if [ "$seen" -eq 1 ]; then
    return 1
  fi
  if [ "$depth" -ge 8 ]; then
    echo "git push guard: alias expansion is too deep or ambiguous" >&2
    return 2
  fi

  local -a values=()
  if ! __gw_get_alias_values "$cmd" ${globals[@]+"${globals[@]}"}; then
    return 1
  fi
  values=(${GW_ALIAS_VALUES[@]+"${GW_ALIAS_VALUES[@]}"})
  if __gw_is_git_builtin_or_command "$cmd" ${globals[@]+"${globals[@]}"}; then
    return 1
  fi

  local -a next_visited=(${visited[@]+"${visited[@]}"})
  next_visited+=("$cmd")

  local found_push=0 alias_val first_word token
  local -a words=() parsed_globals=() parsed_rest=() new_globals=() new_args=()
  for alias_val in ${values[@]+"${values[@]}"}; do
    case "$alias_val" in
      '!'*) continue ;;
    esac

    words=()
    IFS=$' \t\n' read -r -a words -d '' <<< "$alias_val" || true
    [ "${#words[@]}" -gt 0 ] || continue

    __gw_split_globals ${words[@]+"${words[@]}"}
    parsed_globals=(${__gw_parsed_globals[@]+"${__gw_parsed_globals[@]}"})
    parsed_rest=(${__gw_parsed_rest[@]+"${__gw_parsed_rest[@]}"})
    local parsed_unknown="$__gw_parsed_unknown"
    local gcount="${#parsed_globals[@]}"
    [ "${#parsed_rest[@]}" -gt 0 ] || continue

    local special=0
    for ((i = 0; i < gcount; i++)); do
      token="${words[$i]}"
      if __gw_token_has_quote_or_backslash "$token"; then
        special=1
        break
      fi
    done
    first_word="${parsed_rest[0]}"
    if [ "$special" -eq 0 ] && __gw_token_has_quote_or_backslash "$first_word"; then
      special=1
    fi
    if [ "$special" -eq 1 ]; then
      echo "git push guard: refusing quoted alias that may hide a push" >&2
      return 2
    fi

    if [ "$parsed_unknown" -ne 0 ]; then
      local push_at=-1
      for ((i = 0; i < ${#parsed_rest[@]}; i++)); do
        if [ "${parsed_rest[$i]}" = "push" ]; then
          push_at=$i
          break
        fi
      done
      if [ "$push_at" -ge 0 ]; then
        echo "git push guard: refusing alias with an unknown leading option before push" >&2
        return 2
      fi
      continue
    fi

    new_globals=(${globals[@]+"${globals[@]}"})
    for ((i = 0; i < gcount; i++)); do
      new_globals+=("${parsed_globals[$i]}")
    done
    new_args=()
    for ((i = 1; i < ${#parsed_rest[@]}; i++)); do
      new_args+=("${parsed_rest[$i]}")
    done
    for ((i = 0; i < ${#args[@]}; i++)); do
      new_args+=("${args[$i]}")
    done

    if [ "$first_word" = "push" ]; then
      if __gw_alias_has_quoting "$alias_val"; then
        echo "git push guard: refusing quoted alias that may hide a push" >&2
        return 2
      fi
      GW_GLOBAL_OPTS=(${new_globals[@]+"${new_globals[@]}"})
      if ! __gw_enforce_push ${new_args[@]+"${new_args[@]}"}; then
        return 2
      fi
      GW_PUSH_ARGS=(${new_args[@]+"${new_args[@]}"})
      found_push=1
      continue
    fi

    if __gw_is_git_builtin_or_command "$first_word" ${new_globals[@]+"${new_globals[@]}"}; then
      continue
    fi

    if __gw_get_alias_values "$first_word" ${new_globals[@]+"${new_globals[@]}"}; then
      local sub_status=0
      __gw_resolve_alias_step $((depth + 1)) "$first_word" "${#new_args[@]}" "${#new_globals[@]}" "${#next_visited[@]}" ${new_args[@]+"${new_args[@]}"} ${new_globals[@]+"${new_globals[@]}"} ${next_visited[@]+"${next_visited[@]}"} || sub_status=$?
      if [ "$sub_status" -eq 2 ]; then
        return 2
      fi
      if [ "$sub_status" -eq 0 ]; then
        if __gw_alias_has_quoting "$alias_val"; then
          echo "git push guard: refusing quoted alias that may hide a push" >&2
          return 2
        fi
        found_push=1
      fi
    fi
  done

  [ "$found_push" -eq 1 ] && return 0
  return 1
}

# If the subcommand is a plain alias that expands to push, set GW_GLOBAL_OPTS
# and GW_PUSH_ARGS for the guard and return 0. Return 1 for no push alias and
# 2 when the guard must fail closed.
__gw_resolve_alias_push() {
  local cmd="$1"
  shift
  local -a args=("$@")
  local -a globals=(${GW_GLOBAL_OPTS[@]+"${GW_GLOBAL_OPTS[@]}"})
  local -a visited=()
  __gw_resolve_alias_step 0 "$cmd" "${#args[@]}" "${#globals[@]}" "${#visited[@]}" ${args[@]+"${args[@]}"} ${globals[@]+"${globals[@]}"} ${visited[@]+"${visited[@]}"}
}

# When sourced (e.g. by tests), expose the functions and stop here. Without
# this guard the `exec` below would replace the test process with git.
if [ "${BASH_SOURCE[0]:-$0}" != "$0" ]; then
  return 0
fi

__gw_split_globals "$@"
globals=(${__gw_parsed_globals[@]+"${__gw_parsed_globals[@]}"})
rest=(${__gw_parsed_rest[@]+"${__gw_parsed_rest[@]}"})

if [ "$__gw_parsed_unknown" -eq 1 ]; then
  # An unrecognised leading option must not hide a later push behind a value
  # we cannot parse. Guard a literal push token, then let git report the
  # unknown option if the guard allows it.
  push_index=-1
  for ((i = 0; i < ${#rest[@]}; i++)); do
    if [ "${rest[$i]}" = "push" ]; then
      push_index=$i
      break
    fi
  done
  if [ "$push_index" -ge 0 ]; then
    GW_GLOBAL_OPTS=(${globals[@]+"${globals[@]}"})
    GW_PUSH_ARGS=()
    for ((i = push_index + 1; i < ${#rest[@]}; i++)); do
      GW_PUSH_ARGS+=("${rest[$i]}")
    done
    __gw_enforce_push ${GW_PUSH_ARGS[@]+"${GW_PUSH_ARGS[@]}"} || exit 1
  fi

  # The unknown option may be a flag or take a separate value. Parse the
  # remaining tokens both ways and guard any push or push alias they reveal.
  for unknown_offset in 1 2; do
    if [ "$unknown_offset" -le "${#rest[@]}" ]; then
      cand_tokens=()
      for ((i = unknown_offset; i < ${#rest[@]}; i++)); do
        cand_tokens+=("${rest[$i]}")
      done
      __gw_split_globals ${cand_tokens[@]+"${cand_tokens[@]}"}
      if [ "$__gw_parsed_unknown" -eq 0 ] && [ "${#__gw_parsed_rest[@]}" -gt 0 ]; then
        cand_globals=(${globals[@]+"${globals[@]}"})
        for ((i = 0; i < ${#__gw_parsed_globals[@]}; i++)); do
          cand_globals+=("${__gw_parsed_globals[$i]}")
        done
        cand_cmd="${__gw_parsed_rest[0]}"
        cand_args=()
        for ((i = 1; i < ${#__gw_parsed_rest[@]}; i++)); do
          cand_args+=("${__gw_parsed_rest[$i]}")
        done
        GW_GLOBAL_OPTS=(${cand_globals[@]+"${cand_globals[@]}"})
        if [ "$cand_cmd" = "push" ]; then
          __gw_enforce_push ${cand_args[@]+"${cand_args[@]}"} || exit 1
        elif __gw_resolve_alias_push "$cand_cmd" ${cand_args[@]+"${cand_args[@]}"}; then
          __gw_enforce_push ${GW_PUSH_ARGS[@]+"${GW_PUSH_ARGS[@]}"} || exit 1
        else
          alias_status=$?
          if [ "$alias_status" -eq 2 ]; then
            exit 1
          fi
        fi
      fi
    fi
  done
  exec "$GIT_REAL" "$@"
fi

if [ "${#rest[@]}" -eq 0 ]; then
  exec "$GIT_REAL" "$@"
fi

cmd="${rest[0]}"
cmd_args=()
for ((i = 1; i < ${#rest[@]}; i++)); do
  cmd_args+=("${rest[$i]}")
done

# Block push to protected branches and any push that includes tags.
if [ "$cmd" = "push" ]; then
  GW_GLOBAL_OPTS=(${globals[@]+"${globals[@]}"})
  __gw_enforce_push ${cmd_args[@]+"${cmd_args[@]}"} || exit 1
  exec "$GIT_REAL" ${globals[@]+"${globals[@]}"} push ${cmd_args[@]+"${cmd_args[@]}"}
fi

# Expand plain aliases that target push so the guard sees the real push args.
GW_GLOBAL_OPTS=(${globals[@]+"${globals[@]}"})
if __gw_resolve_alias_push "$cmd" ${cmd_args[@]+"${cmd_args[@]}"}; then
  __gw_enforce_push ${GW_PUSH_ARGS[@]+"${GW_PUSH_ARGS[@]}"} || exit 1
else
  alias_status=$?
  if [ "$alias_status" -eq 2 ]; then
    exit 1
  fi
fi

# All other git commands pass through unchanged.
exec "$GIT_REAL" "$@"
