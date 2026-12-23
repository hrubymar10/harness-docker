#!/bin/bash
set -euo pipefail
exec </dev/null
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/prune-wolfi-image.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/apk"

cat > "$TMP/bin/strip" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STRIP_LOG"
if [ -n "${FAIL_MATCH:-}" ]; then
  case "$*" in *"$FAIL_MATCH"*) exit 1 ;; esac
fi
exit 0
EOF
cat > "$TMP/bin/apk" <<'EOF'
#!/bin/bash
if [ "${1:-}" = info ] && [ "${2:-}" = -L ] && [ -n "${3:-}" ]; then
  cat "$APK_LISTS/$3.list" 2>/dev/null || exit 1
  exit 0
fi
exit 2
EOF
chmod +x "$TMP/bin/strip" "$TMP/bin/apk"
export PATH="$TMP/bin:$PATH"
export STRIP_LOG="$TMP/strip.log"
export APK_LISTS="$TMP/apk"

elf() {
  printf '\177ELF\002\001\001' > "$1"
  chmod 755 "$1"
}
archive() {
  printf '!<arch>\n' > "$1"
}
run_prune() {
  PRUNE_ROOT="$R" FAIL_MATCH="${FAIL_MATCH-}" "$SCRIPT" "$@"
}

# Base mode strips all known paths and removes docs, man, info and locales.
R="$TMP/root-base"
mkdir -p "$R/usr/lib" "$R/usr/bin" "$R/usr/libexec/gcc/aarch64/14" \
  "$R/usr/lib/chromium" "$R/usr/share/doc/base" "$R/usr/share/man/man1" \
  "$R/usr/share/info" "$R/usr/share/locale/en/LC_MESSAGES"
archive "$R/usr/lib/libbase.a"
elf "$R/usr/bin/node"
elf "$R/usr/libexec/gcc/aarch64/14/cc1"
elf "$R/usr/lib/chromium/chrome"
printf 'doc\n' > "$R/usr/share/doc/base/README"
printf 'man\n' > "$R/usr/share/man/man1/base.1"
printf 'info\n' > "$R/usr/share/info/base.info"
printf 'locale\n' > "$R/usr/share/locale/en/LC_MESSAGES/base.mo"
: > "$STRIP_LOG"
run_prune base
grep -Fq -- "--strip-debug $R/usr/lib/libbase.a" "$STRIP_LOG"
grep -Fq -- "--strip-unneeded $R/usr/bin/node" "$STRIP_LOG"
grep -Fq -- "--strip-unneeded $R/usr/libexec/gcc/aarch64/14/cc1" "$STRIP_LOG"
grep -Fq -- "--strip-unneeded $R/usr/lib/chromium/chrome" "$STRIP_LOG"
for dir in doc man info locale; do
  [[ ! -e "$R/usr/share/$dir" ]]
done

# Package mode touches only files owned by the named packages and leaves other
# packages' docs, archives and binaries alone.
R="$TMP/root-packages"
mkdir -p "$R/usr/bin" "$R/usr/lib" "$R/usr/share/doc/owned" \
  "$R/usr/share/doc/other" "$R/usr/share/man/man1" "$R/usr/share/info" \
  "$R/usr/share/locale/fr"
elf "$R/usr/bin/cargo-audit"
elf "$R/usr/bin/other"
archive "$R/usr/lib/libowned.a"
archive "$R/usr/lib/libother.a"
printf 'doc\n' > "$R/usr/share/doc/owned/README"
printf 'doc\n' > "$R/usr/share/doc/other/README"
printf 'man\n' > "$R/usr/share/man/man1/owned.1"
printf 'info\n' > "$R/usr/share/info/owned.info"
printf 'locale\n' > "$R/usr/share/locale/fr/owned.mo"
cat > "$APK_LISTS/cargo-audit.list" <<'EOF'
cargo-audit-0.1-r0 contains:
usr/bin/cargo-audit
usr/lib/libowned.a
usr/share/doc/owned/README
usr/share/man/man1/owned.1
usr/share/info/owned.info
usr/share/locale/fr/owned.mo
EOF
: > "$STRIP_LOG"
run_prune packages cargo-audit
grep -Fq -- "--strip-unneeded $R/usr/bin/cargo-audit" "$STRIP_LOG"
grep -Fq -- "--strip-debug $R/usr/lib/libowned.a" "$STRIP_LOG"
if grep -Fq -- "/usr/bin/other" "$STRIP_LOG"; then echo 'unowned binary was stripped' >&2; exit 1; fi
if grep -Fq -- "/usr/lib/libother.a" "$STRIP_LOG"; then echo 'unowned archive was stripped' >&2; exit 1; fi
[[ ! -e "$R/usr/share/doc/owned/README" ]]
[[ ! -e "$R/usr/share/man/man1/owned.1" ]]
[[ ! -e "$R/usr/share/info/owned.info" ]]
[[ ! -e "$R/usr/share/locale/fr/owned.mo" ]]
[[ -e "$R/usr/share/doc/other/README" ]]
[[ -e "$R/usr/bin/other" ]]
[[ -e "$R/usr/lib/libother.a" ]]

# Upgrade mode parses right-padded apk counters and handles all twelve packages.
R="$TMP/root-upgrade"
mkdir -p "$R/usr/lib" "$R/usr/share/doc/keep"
printf 'doc\n' > "$R/usr/share/doc/keep/README"
archive "$R/usr/lib/libkeep.a"
for i in $(seq 1 12); do
  pkg=$(printf 'pkg%02d' "$i")
  archive "$R/usr/lib/lib$pkg.a"
  mkdir -p "$R/usr/share/doc/$pkg"
  printf 'doc\n' > "$R/usr/share/doc/$pkg/README"
  cat > "$APK_LISTS/$pkg.list" <<EOF
$pkg-1.0-r0 contains:
usr/lib/lib$pkg.a
usr/share/doc/$pkg/README
EOF
done
upgrade_log="$TMP/upgrade.log"
{
  echo 'fetch https://apk.cgr.dev/chainguard/aarch64/APKINDEX.tar.gz'
  for i in $(seq 1 12); do
    pkg=$(printf 'pkg%02d' "$i")
    printf '(%2d/12) Upgrading %s (1.0-r0 -> 1.0-r1)\n' "$i" "$pkg"
  done
  echo 'OK: 1424 MiB in 160 packages'
} > "$upgrade_log"
: > "$STRIP_LOG"
run_prune upgrade "$upgrade_log"
for i in $(seq 1 12); do
  pkg=$(printf 'pkg%02d' "$i")
  grep -Fq -- "--strip-debug $R/usr/lib/lib$pkg.a" "$STRIP_LOG"
  [[ ! -e "$R/usr/share/doc/$pkg/README" ]]
done
if grep -Fq -- "/usr/lib/libkeep.a" "$STRIP_LOG"; then echo 'unowned archive was stripped' >&2; exit 1; fi
[[ -e "$R/usr/share/doc/keep/README" ]]
[[ -e "$R/usr/lib/libkeep.a" ]]

# A failing strip warns and does not abort the rest of the run.
R="$TMP/root-error"
mkdir -p "$R/usr/lib" "$R/usr/lib/chromium" "$R/usr/bin" "$R/usr/share/doc/error"
archive "$R/usr/lib/libbad.a"
archive "$R/usr/lib/libgood.a"
elf "$R/usr/lib/chromium/bad-chrome"
elf "$R/usr/lib/chromium/chrome"
elf "$R/usr/bin/node"
printf 'doc\n' > "$R/usr/share/doc/error/README"
: > "$STRIP_LOG"
FAIL_MATCH=bad run_prune base > "$TMP/fail.out" 2> "$TMP/fail.err"
grep -Fq 'strip failed' "$TMP/fail.err"
[[ $(grep -c 'strip failed' "$TMP/fail.err") -ge 2 ]]
grep -Fq -- "--strip-debug $R/usr/lib/libgood.a" "$STRIP_LOG"
grep -Fq -- "--strip-unneeded $R/usr/lib/chromium/chrome" "$STRIP_LOG"
grep -Fq -- "--strip-unneeded $R/usr/bin/node" "$STRIP_LOG"
[[ ! -e "$R/usr/share/doc" ]]

echo 'prune wolfi image: ok'
