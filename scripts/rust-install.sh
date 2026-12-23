#!/bin/bash
set -euo pipefail

# Install Rust into the container with rustup.
# Usage: rust-install.sh <version>
# Example: rust-install.sh 1.85.0
# The toolchain lives in the system-wide RUSTUP_HOME and CARGO_HOME below, with
# rustfmt, clippy and rust-analyzer on a minimal profile. rustup-init is the
# build for this architecture and libc and is verified against its published
# SHA-256 before it runs.

VERSION="${1:?Usage: rust-install.sh <version> (e.g. 1.85.0)}"
export RUSTUP_HOME=/usr/local/rustup
export CARGO_HOME=/usr/local/cargo
ARCH=$(uname -m)
LIBC=gnu
if compgen -G '/lib/ld-musl-*.so.1' >/dev/null; then LIBC=musl; fi
case "$ARCH" in
  x86_64) TARGET=x86_64-unknown-linux-${LIBC} ;;
  aarch64) TARGET=aarch64-unknown-linux-${LIBC} ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

echo "Installing Rust ${VERSION} (${TARGET})..."

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
BASE="https://static.rust-lang.org/rustup/dist/${TARGET}"
curl -fsSL "${BASE}/rustup-init" -o "${WORK}/rustup-init"
curl -fsSL "${BASE}/rustup-init.sha256" -o "${WORK}/rustup-init.sha256"
EXPECTED=$(awk '{print $1; exit}' "${WORK}/rustup-init.sha256")
[[ "$EXPECTED" =~ ^[0-9a-f]{64}$ ]] || { echo "Malformed rustup-init checksum" >&2; exit 1; }
ACTUAL=$(sha256sum "${WORK}/rustup-init" | awk '{print $1}')
[[ "$ACTUAL" == "$EXPECTED" ]] || { echo "rustup-init checksum mismatch" >&2; exit 1; }
chmod +x "${WORK}/rustup-init"

"${WORK}/rustup-init" -y --no-modify-path --profile minimal \
  --default-toolchain "$VERSION" \
  -c rustfmt -c clippy -c rust-analyzer

# rustup hard-links its proxies; symlinks survive a layer copy as one binary.
for proxy in "${CARGO_HOME}"/bin/*; do
  [[ "$(basename "$proxy")" == rustup ]] || ln -sf rustup "$proxy"
done
chmod -R a+rX "$RUSTUP_HOME" "$CARGO_HOME"

echo "Rust installed (RUSTUP_HOME=${RUSTUP_HOME}, CARGO_HOME=${CARGO_HOME})"
"${CARGO_HOME}/bin/rustc" --version
