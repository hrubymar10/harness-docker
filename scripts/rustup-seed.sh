#!/bin/bash
set -euo pipefail

# Seed the writable rustup home for this generation of the image.
# Usage: rustup-seed.sh [image-rustup-home]
#
# With Rust in the image, the controller mounts a writable host directory and
# points RUSTUP_HOME at a per-generation subdirectory of it, so a project
# whose rust-toolchain.toml pins another toolchain can install one. Two
# generations must never disturb each other: a rebuild that changes the image's
# Rust version must not re-point the default or delete toolchain links that
# sessions still running on the previous generation use, so the home is keyed
# on the image's toolchain name (version plus target) and the entrypoint runs
# this seed only inside that generation's directory. The directory holds the
# generation's settings.toml and a toolchains symlink to the shared
# <parent>/toolchains directory, where the image's links and the toolchains a
# user installed are shared across generations and never pruned by the seed:
# a link that no longer resolves may still be in use by another generation,
# so stale links are manual cleanup (see docs/setup.md). The image's link is
# named image-<toolchain name>, a name no real toolchain can have, so a stale
# image link cannot shadow a project's pin to a real toolchain of the same
# name; each generation's default_toolchain is that image- name.
#
# The default is managed loosely: a default the user set with `rustup default`
# stays as long as the toolchain it names resolves, and only a missing or
# unresolvable default is re-pointed at the image's toolchain.
#
# Exits nonzero without touching anything when the seed cannot be done; the
# entrypoint then falls back to the image's read-only home with a warning.

IMAGE_HOME=${1:-/usr/local/rustup}

case "${RUSTUP_HOME:-}" in
    /*) ;;
    *) echo "rustup-seed: RUSTUP_HOME must be absolute and set" >&2; exit 64 ;;
esac
[[ -e "$RUSTUP_HOME" ]] || mkdir -p "$RUSTUP_HOME" 2>/dev/null || true
[[ -d "$RUSTUP_HOME" && -w "$RUSTUP_HOME" ]] || {
    echo "rustup-seed: $RUSTUP_HOME is not a writable directory" >&2
    exit 1
}

# The image home must name its default toolchain; anything unparseable fails
# closed before the writable home is touched. The name is what rustup writes:
# a version or channel plus the target triple. The check is a regex test, not
# a case pattern, so no letter range is spelled out for old bash collations.
DEFAULT=$(awk -F'"' '$1 ~ /^default_toolchain/ {print $2; exit}' "$IMAGE_HOME/settings.toml") || DEFAULT=""
if [[ -z "$DEFAULT" || "$DEFAULT" =~ [^A-Za-z0-9._-] ]]; then
    echo "rustup-seed: $IMAGE_HOME/settings.toml names no default toolchain" >&2
    exit 1
fi
[[ -d "$IMAGE_HOME/toolchains/$DEFAULT" ]] || {
    echo "rustup-seed: the image home has no toolchain directory for $DEFAULT" >&2
    exit 1
}

# The controller names this directory after the image's toolchain (compose
# derives the same name from the platform the image is built for). A gen-
# directory that names another generation would let two image generations
# share one default, so fail closed and let the entrypoint fall back to the
# read-only home. The name is validated above, so it is safe in a pattern.
case "${RUSTUP_HOME##*/}" in
    "gen-$DEFAULT") ;;
    gen-*)
        echo "rustup-seed: $RUSTUP_HOME does not name this image's generation (gen-$DEFAULT)" >&2
        exit 1 ;;
esac

# The generation directory lives under the mounted parent, which the
# controller points RUSTUP_HOME at, and links into the shared toolchain store
# beside it.
PARENT=$(dirname "$RUSTUP_HOME")
STORE="$PARENT/toolchains"
mkdir -p "$RUSTUP_HOME" "$STORE"
if [[ ! -L "$RUSTUP_HOME/toolchains" ]]; then
    [[ ! -e "$RUSTUP_HOME/toolchains" ]] || {
        # A real toolchains directory can only come from a same-named
        # generation whose store was not shared yet; move its entries to the
        # store rather than losing them.
        for entry in "$RUSTUP_HOME"/toolchains/*; do
            [[ -e "$entry" ]] || continue
            mv "$entry" "$STORE/$(basename "$entry")" 2>/dev/null || true
        done
        rmdir "$RUSTUP_HOME/toolchains"
    }
    ln -s "$STORE" "$RUSTUP_HOME/toolchains"
fi

# The image's toolchain is named under its image- name both as the default
# and as the link into the image home, so neither can collide with a real
# toolchain name a project pins or installs.
DEFAULT_IMAGE="image-$DEFAULT"

if [[ ! -f "$RUSTUP_HOME/settings.toml" ]]; then
    # A fresh home starts as a copy of the image's settings, so the schema
    # version and profile the image's rustup wrote are carried over, with the
    # default re-pointed at the image's toolchain under its image- name.
    cp "$IMAGE_HOME/settings.toml" "$RUSTUP_HOME/settings.toml"
    sed "s|^default_toolchain = .*|default_toolchain = \"$DEFAULT_IMAGE\"|" \
        "$RUSTUP_HOME/settings.toml" > "$RUSTUP_HOME/.settings.toml.seed" \
        && mv "$RUSTUP_HOME/.settings.toml.seed" "$RUSTUP_HOME/settings.toml"
else
    CURRENT=$(awk -F'"' '$1 ~ /^default_toolchain/ {print $2; exit}' "$RUSTUP_HOME/settings.toml") || CURRENT=""
    if [[ -z "$CURRENT" || "$CURRENT" =~ [^A-Za-z0-9._-] ]]; then
        # A top-level TOML key is valid only before the first table header; an
        # appended line would land inside a trailing table such as [overrides]
        # and rustup would still see no default. Insert before the first
        # header, or append when the file has none.
        awk -v line="default_toolchain = \"$DEFAULT_IMAGE\"" '
            !inserted && /^\[/ { print line; inserted = 1 }
            { print }
            END { if (!inserted) print line }
        ' "$RUSTUP_HOME/settings.toml" > "$RUSTUP_HOME/.settings.toml.seed" \
            && mv "$RUSTUP_HOME/.settings.toml.seed" "$RUSTUP_HOME/settings.toml"
    elif [[ "$CURRENT" != "$DEFAULT_IMAGE" && ! -e "$RUSTUP_HOME/toolchains/$CURRENT" ]]; then
        # The default does not resolve, so re-point it at the image's
        # toolchain. A default that still resolves is the user's choice and
        # stays, even across a rebuild: the generation directory is keyed on
        # the image's toolchain name, so within it the image's toolchain
        # never changes. The validated names cannot break the sed expression.
        sed "s|^default_toolchain = .*|default_toolchain = \"$DEFAULT_IMAGE\"|" \
            "$RUSTUP_HOME/settings.toml" > "$RUSTUP_HOME/.settings.toml.seed" \
            && mv "$RUSTUP_HOME/.settings.toml.seed" "$RUSTUP_HOME/settings.toml"
    fi
fi

LINK="$RUSTUP_HOME/toolchains/$DEFAULT_IMAGE"
if [[ -d "$LINK" && ! -L "$LINK" ]]; then
    :
else
    ln -sfn "$IMAGE_HOME/toolchains/$DEFAULT" "$LINK"
fi

# The image link is per generation and lives in the shared store; links are
# never pruned here. A link that no longer resolves in this container may be
# in use by a session still running on another generation, so stale links are
# manual cleanup (docs/setup.md). The image- name keeps a stale image link
# from shadowing a real toolchain of the same name a project pins.
