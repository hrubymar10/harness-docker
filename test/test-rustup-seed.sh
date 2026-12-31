#!/bin/bash
# The writable rustup home is seeded from the image's read-only one on every
# container start: a fresh home copies the image's settings with the image's
# toolchain as the default under its image- name and links it, a default the
# user set survives as long as the toolchain it names resolves and one that
# does not is re-pointed, a user-installed toolchain is never touched, and an
# unusable home or image fails closed so the entrypoint can fall back to the
# read-only image home. The helper is exercised directly, without Docker,
# gosu or a real rustup.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/harness-rustup-seed.XXXXXX")
chmod 755 "$TMP"
restore() { chmod -R u+rwx "$TMP" 2>/dev/null || true; rm -rf "$TMP"; }
trap restore EXIT

PASS=0
FAIL=0
ok()   { echo "  PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
seed() { # RUSTUP_HOME image-home -> runs the helper; output on stdout/stderr
  RUSTUP_HOME="$1" "$ROOT/scripts/rustup-seed.sh" "$2"
}

echo
echo "═══ rustup home seeding ═══"

# The image home names one installed toolchain, the way rustup-init leaves it.
img="$TMP/image-rustup"
mkdir -p "$img/toolchains/stable-x86_64-unknown-linux-gnu/cargo/bin"
printf 'version = "12"\ndefault_toolchain = "stable-x86_64-unknown-linux-gnu"\nprofile = "minimal"\n' > "$img/settings.toml"

# A fresh home gets a copy of the image settings with the image toolchain as
# the default under its image- name, and a link under that name to the image's
# toolchain directory; no link carries the real toolchain name, which a
# project's pin would otherwise collide with.
w="$TMP/writable"
mkdir -p "$w"
if out=$(seed "$w" "$img" 2>&1); then
  ok "seeding a fresh home succeeds"
else
  fail "seeding a fresh home failed: $out"
fi
grep -Fq 'default_toolchain = "image-stable-x86_64-unknown-linux-gnu"' "$w/settings.toml" \
  && ok "the image toolchain is the default under its image- name" \
  || fail "the seeded default is wrong: $(cat "$w/settings.toml")"
grep -Fq 'profile = "minimal"' "$w/settings.toml" \
  && ok "the image's settings are carried over" \
  || fail "the seeded settings lost the image's other entries"
if [[ -L "$w/toolchains/image-stable-x86_64-unknown-linux-gnu" \
      && "$(readlink "$w/toolchains/image-stable-x86_64-unknown-linux-gnu")" == "$img/toolchains/stable-x86_64-unknown-linux-gnu" ]]; then
  ok "the image toolchain is linked under its image- name"
else
  fail "the image toolchain is not linked: $(ls -la "$w/toolchains")"
fi
[[ ! -e "$w/toolchains/stable-x86_64-unknown-linux-gnu" && ! -L "$w/toolchains/stable-x86_64-unknown-linux-gnu" ]] \
  && ok "no link shadows the real toolchain name" \
  || fail "a link carries the real toolchain name"

# Rerunning the seed changes nothing (idempotent).
before=$(cat "$w/settings.toml")
seed "$w" "$img" >/dev/null 2>&1 \
  && [[ "$(cat "$w/settings.toml")" == "$before" ]] \
  && ok "re-seeding an up-to-date home changes nothing" \
  || fail "re-seeding changed the home"

# A default the user set survives the seed as long as the toolchain it names
# resolves: a real directory stands in for an installed toolchain here.
mkdir -p "$w/toolchains/nightly-x86_64-unknown-linux-gnu"
printf 'default_toolchain = "nightly-x86_64-unknown-linux-gnu"\n' > "$w/settings.toml"
seed "$w" "$img" >/dev/null 2>&1
grep -Fq 'default_toolchain = "nightly-x86_64-unknown-linux-gnu"' "$w/settings.toml" \
  && ok "a user default that resolves is kept" \
  || fail "the seed re-pointed a resolving user default: $(cat "$w/settings.toml")"

# A default that does not resolve (the toolchain it named is gone, or the
# settings never had a usable one) is re-pointed at the image's toolchain on
# the next seed, and the settings keep one default line.
printf 'default_toolchain = "1.85.0-x86_64-unknown-linux-gnu"\n' > "$w/settings.toml"
if out=$(seed "$w" "$img" 2>&1); then
  ok "re-seeding a home with an unresolvable default succeeds"
else
  fail "re-seeding an unresolvable default failed: $out"
fi
grep -Fq 'default_toolchain = "image-stable-x86_64-unknown-linux-gnu"' "$w/settings.toml" \
  && ok "an unresolvable default is re-pointed at the image toolchain" \
  || fail "the unresolvable default was not re-pointed: $(cat "$w/settings.toml")"
if [[ $(grep -c '^default_toolchain' "$w/settings.toml") == 1 ]]; then
  ok "the re-point keeps one default line"
else
  fail "the re-point left more than one default line"
fi
rm -rf "$w/toolchains/nightly-x86_64-unknown-linux-gnu"

# A user-installed toolchain under the image link's name wins over the link.
rm -f "$w/toolchains/image-stable-x86_64-unknown-linux-gnu"
mkdir -p "$w/toolchains/image-stable-x86_64-unknown-linux-gnu/probe"
seed "$w" "$img" >/dev/null 2>&1
if [[ -d "$w/toolchains/image-stable-x86_64-unknown-linux-gnu/probe" && ! -L "$w/toolchains/image-stable-x86_64-unknown-linux-gnu" ]]; then
  ok "a real directory is not replaced by the image link"
else
  fail "the image link replaced a user-installed toolchain"
fi

# A symlink the user pointed elsewhere is not removed, and one into the image
# home that still resolves is kept.
rm -rf "$w/toolchains/image-stable-x86_64-unknown-linux-gnu"
mkdir -p "$TMP/elsewhere-toolchain"
ln -s "$TMP/elsewhere-toolchain" "$w/toolchains/custom"
ln -sf "$img/toolchains/stable-x86_64-unknown-linux-gnu" "$w/toolchains/image-stable-x86_64-unknown-linux-gnu"
seed "$w" "$img" >/dev/null 2>&1
[[ -L "$w/toolchains/custom" && "$(readlink "$w/toolchains/custom")" == "$TMP/elsewhere-toolchain" ]] \
  && ok "a user symlink pointing outside the image home is kept" \
  || fail "a user symlink pointing outside the image home was changed"
[[ -L "$w/toolchains/image-stable-x86_64-unknown-linux-gnu" ]] \
  && ok "a resolving image link is kept" \
  || fail "a resolving image link was removed"

# Two generations must not disturb each other: a rebuild that changes the
# image's toolchain seeds a fresh generation directory and neither re-points
# the previous generation's default nor removes its links, and the store keeps
# every link of both. The image links carry the image- name, so a project's
# pin to the previous image version's real toolchain name is not shadowed by
# a stale link.
root2="$TMP/rustup-gen-root"
mkdir -p "$root2"
imgA="$TMP/image-gen-a"; imgB="$TMP/image-gen-b"
mkdir -p "$imgA/toolchains/1.85.0-x86_64-unknown-linux-gnu/cargo/bin"
mkdir -p "$imgB/toolchains/1.87.0-x86_64-unknown-linux-gnu/cargo/bin"
printf 'version = "12"\ndefault_toolchain = "1.85.0-x86_64-unknown-linux-gnu"\n' > "$imgA/settings.toml"
printf 'version = "12"\ndefault_toolchain = "1.87.0-x86_64-unknown-linux-gnu"\n' > "$imgB/settings.toml"
genA="$root2/gen-1.85.0-x86_64-unknown-linux-gnu"
genB="$root2/gen-1.87.0-x86_64-unknown-linux-gnu"
seed "$genA" "$imgA" >/dev/null 2>&1
seed "$genB" "$imgB" >/dev/null 2>&1
[[ "$(awk -F'"' '$1 ~ /^default_toolchain/ {print $2; exit}' "$genA/settings.toml")" == "image-1.85.0-x86_64-unknown-linux-gnu" ]] \
  && [[ "$(awk -F'"' '$1 ~ /^default_toolchain/ {print $2; exit}' "$genB/settings.toml")" == "image-1.87.0-x86_64-unknown-linux-gnu" ]] \
  && [[ -L "$root2/toolchains/image-1.85.0-x86_64-unknown-linux-gnu" ]] \
  && [[ -L "$root2/toolchains/image-1.87.0-x86_64-unknown-linux-gnu" ]] \
  && [[ "$genA/toolchains" == "$(readlink "$genA/toolchains" | sed "s|^|$(dirname "$genA")/|;s|^$root2/||")" || "$(readlink "$genA/toolchains")" == "$root2/toolchains" ]] \
  && ok "each generation keeps its own default and links" \
  || fail "the generations disturbed each other: $(ls "$root2")"
[[ ! -e "$root2/toolchains/1.85.0-x86_64-unknown-linux-gnu" && ! -L "$root2/toolchains/1.85.0-x86_64-unknown-linux-gnu" ]] \
  && ok "a pin to the previous image version's name is not shadowed" \
  || fail "a link carries a real toolchain name in the shared store"
# Re-seeding the newer generation (every container start runs the seed) leaves
# the previous generation's default and links alone.
seed "$genB" "$imgB" >/dev/null 2>&1
[[ "$(awk -F'"' '$1 ~ /^default_toolchain/ {print $2; exit}' "$genA/settings.toml")" == "image-1.85.0-x86_64-unknown-linux-gnu" ]] \
  && [[ -L "$root2/toolchains/image-1.85.0-x86_64-unknown-linux-gnu" ]] \
  && [[ "$(awk -F'"' '$1 ~ /^default_toolchain/ {print $2; exit}' "$genB/settings.toml")" == "image-1.87.0-x86_64-unknown-linux-gnu" ]] \
  && ok "a re-seed leaves the other generation's default and links alone" \
  || fail "the re-seed changed the other generation: $(ls "$root2/toolchains")"

# A user toolchain in the shared store is visible to both generations and
# never removed by either seed.
mkdir -p "$root2/toolchains/nightly-2025-12-01-x86_64-unknown-linux-gnu"
seed "$genA" "$imgA" >/dev/null 2>&1
seed "$genB" "$imgB" >/dev/null 2>&1
[[ -d "$genA/toolchains/nightly-2025-12-01-x86_64-unknown-linux-gnu" \
   && -d "$genB/toolchains/nightly-2025-12-01-x86_64-unknown-linux-gnu" ]] \
  && ok "the shared store reaches every generation" \
  || fail "the user toolchain is not shared: $(ls "$root2/toolchains")"

# Fail closed: a gen- directory that names another image generation would let
# two generations share one default, so the seed refuses it and leaves the
# home untouched; the entrypoint then falls back to the read-only home.
root3="$TMP/rustup-mismatch-root"
mkdir -p "$root3/gen-1.85.0-x86_64-unknown-linux-gnu"
printf 'garbage-marker\n' > "$root3/gen-1.85.0-x86_64-unknown-linux-gnu/settings.toml"
if seed "$root3/gen-1.85.0-x86_64-unknown-linux-gnu" "$imgB" 2>"$TMP/mismatch.err"; then
  fail "a misnamed generation directory seeded anyway"
else
  ok "a gen directory naming another generation fails closed"
fi
grep -Fq "does not name this image's generation" "$TMP/mismatch.err" \
  || fail "the mismatch failure printed no reason"
[[ "$(cat "$root3/gen-1.85.0-x86_64-unknown-linux-gnu/settings.toml")" == "garbage-marker" ]] \
  && ok "the failed seed left the misnamed home untouched" \
  || fail "the failed seed changed the misnamed home"

# Fail closed: an image home without a parsable default leaves the writable
# home untouched, and the entrypoint falls back.
img_bad="$TMP/image-bad"
mkdir -p "$img_bad"
printf 'garbage\n' > "$img_bad/settings.toml"
w_bad="$TMP/writable-bad"
mkdir -p "$w_bad"
printf 'default_toolchain = "1.85.0-x86_64-unknown-linux-gnu"\n' > "$w_bad/settings.toml"
if seed "$w_bad" "$img_bad" 2>"$TMP/bad.err"; then
  fail "an image home without a default toolchain seeded anyway"
else
  ok "an unparsable image home fails closed"
fi
[[ "$(cat "$w_bad/settings.toml")" == 'default_toolchain = "1.85.0-x86_64-unknown-linux-gnu"' ]] \
  && ok "the failed seed left the writable home untouched" \
  || fail "the failed seed changed the writable home"
grep -Fq 'names no default toolchain' "$TMP/bad.err" \
  || fail "the failure printed no reason"

# Fail closed: the image names a toolchain it does not have.
img_missing="$TMP/image-missing"
mkdir -p "$img_missing"
printf 'default_toolchain = "9.9.9-x86_64-unknown-linux-gnu"\n' > "$img_missing/settings.toml"
if seed "$w_bad" "$img_missing" 2>"$TMP/missing.err"; then
  fail "an image home without the toolchain directory seeded anyway"
else
  ok "an image home missing its toolchain directory fails closed"
fi
grep -Fq 'has no toolchain directory' "$TMP/missing.err" \
  || fail "the missing-toolchain failure printed no reason"

# Fail closed: an unwritable home.
w_ro="$TMP/writable-ro"
mkdir -p "$w_ro/toolchains"
chmod 500 "$w_ro"
if seed "$w_ro" "$img" 2>"$TMP/ro.err"; then
  fail "an unwritable home seeded anyway"
else
  ok "an unwritable home fails closed"
fi
grep -Fq 'is not a writable directory' "$TMP/ro.err" \
  || fail "the unwritable failure printed no reason"

# Fail closed: a relative RUSTUP_HOME.
if RUSTUP_HOME=relative/path "$ROOT/scripts/rustup-seed.sh" "$w" 2>"$TMP/rel.err"; then
  fail "a relative RUSTUP_HOME seeded anyway"
else
  ok "a relative RUSTUP_HOME is refused"
fi

# A settings.toml without a default that ends with a table: the inserted line
# must stay top-level, ahead of the first header, where rustup reads it.
w_ov="$TMP/writable-overrides"
mkdir -p "$w_ov"
printf 'version = "12"\n\n[overrides]\n"/project" = "nightly"\n' > "$w_ov/settings.toml"
if seed "$w_ov" "$img" 2>"$TMP/ov.err"; then
  ok "seeding a home whose settings end with a table succeeds"
else
  fail "seeding a table-tailed home failed: $(cat "$TMP/ov.err")"
fi
first_default=$(grep -n '^default_toolchain' "$w_ov/settings.toml" | head -1 | cut -d: -f1)
first_table=$(grep -n '^\[' "$w_ov/settings.toml" | head -1 | cut -d: -f1)
img_default=$(awk -F'"' '$1 ~ /^default_toolchain/ {print $2; exit}' "$img/settings.toml")
if [[ -n "$first_default" && -n "$first_table" && "$first_default" -lt "$first_table" ]] \
    && grep -Fq "default_toolchain = \"image-$img_default\"" "$w_ov/settings.toml"; then
  ok "the default lands before the first table header"
else
  fail "the default landed inside a table or is missing: $(cat "$w_ov/settings.toml")"
fi
# A file with no table at all still gets the appended line.
w_notable="$TMP/writable-no-table"
mkdir -p "$w_notable"
printf 'version = "12"\n' > "$w_notable/settings.toml"
seed "$w_notable" "$img" >/dev/null 2>&1 \
  && grep -Fq "default_toolchain = \"image-$img_default\"" "$w_notable/settings.toml" \
  && ok "a table-less settings.toml gains the default line" \
  || fail "a table-less settings.toml did not gain the default line"

# The seed-failure fallback reaches docker exec sessions: the entrypoint's
# export does not, so the session wrapper and the login-shell profile re-apply
# it from the marker a failed seed leaves behind.
marker="$TMP/rustup-fallback-home"
printf '%s\n' /usr/local/rustup > "$marker"
mkdir -p "$TMP/fake-harness"
printf '#!/bin/sh\nprintf "%%s\\n" "${RUSTUP_HOME-unset}"\n' > "$TMP/fake-harness/claude"
chmod +x "$TMP/fake-harness/claude"
ln -sf "$ROOT/scripts/harness-session.sh" "$TMP/fake-harness/claude-session"
out=$(env -i PATH="$TMP/fake-harness:/usr/bin:/bin" RUSTUP_HOME="$TMP/unwritable-home" \
  HARNESS_DOCKER_RUSTUP_FALLBACK_FILE="$marker" \
  "$TMP/fake-harness/claude-session" </dev/null 2>&1)
[[ "$out" == "/usr/local/rustup" ]] \
  && ok "the session wrapper re-applies the fallback home" \
  || fail "the session wrapper kept the unusable RUSTUP_HOME: $out"
out=$(env -i PATH="/usr/bin:/bin" RUSTUP_HOME="$TMP/unwritable-home" \
  HARNESS_DOCKER_RUSTUP_FALLBACK_FILE="$marker" \
  sh -c '. "$0/scripts/profile-path.sh"; printf "%s\n" "$RUSTUP_HOME"' "$ROOT" 2>&1)
[[ "$out" == "/usr/local/rustup" ]] \
  && ok "the login-shell profile re-applies the fallback home" \
  || fail "the profile kept the unusable RUSTUP_HOME: $out"
# Without a marker nothing changes, so a healthy mount keeps the compose value.
out=$(env -i PATH="$TMP/fake-harness:/usr/bin:/bin" RUSTUP_HOME="$TMP/writable" \
  HARNESS_DOCKER_RUSTUP_FALLBACK_FILE="$TMP/no-such-marker" \
  "$TMP/fake-harness/claude-session" </dev/null 2>&1)
[[ "$out" == "$TMP/writable" ]] \
  && ok "no marker leaves RUSTUP_HOME alone" \
  || fail "a missing marker changed RUSTUP_HOME: $out"
# The entrypoint writes the marker on a failed seed and clears it otherwise;
# the session wrapper and the login-shell profile re-apply it, and
# `harness-docker-ctrl shell` passes it with `docker exec -e`.
grep -Fq '/run/harness-docker/rustup-fallback-home' "$ROOT/scripts/entrypoint.sh" \
  && grep -Fq 'rustup-fallback-home' "$ROOT/scripts/harness-session.sh" \
  && grep -Fq 'rustup-fallback-home' "$ROOT/scripts/profile-path.sh" \
  && grep -Fq 'rustup-fallback-home' "$ROOT/bin/harness-docker-ctrl" \
  && ok "the marker path is shared by the writer and every reader" \
  || fail "the marker path is not wired through the writer and all readers"

echo
echo "═══════════════════════════════"
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] && echo "rustup seeding: ok" || { echo "SOME TESTS FAILED"; exit 1; }
