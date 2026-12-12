#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-3.0-only WITH LGPL-3.0-linking-exception
# The files of a cbkp release, made by the release run (`ccid release build`; the tests ran on the commit): one static
# x86_64 Linux binary (musl) named cbkp-v<version>-x86_64-unknown-linux-musl. The version and the output directory
# come from the release run; promotion adds SHA256SUMS.
#
# SQLite is compiled in (C code), so the musl target needs a C compiler with musl's headers: zig, with cargo-zigbuild,
# taken from a pinned nixpkgs (substituted, never built), as the other house tools with C code do.
set -euo pipefail
: "${CCID_RELEASE_DIR:?run by ccid release build}"
: "${CCID_RELEASE_VERSION:?run by ccid release build}"
target=x86_64-unknown-linux-musl
root=$(git rev-parse --show-toplevel)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git -C "$root" archive HEAD | tar -x -C "$work"
cd "$work"
export CARGO_TARGET_DIR="$work/target"
export CARGO_NET_GIT_FETCH_WITH_CLI=true

tool_source='github:NixOS/nixpkgs/ffb3c9b700e759be2ef13237c9d8f953b32a1e46'
tool_paths=$(nix build --no-link --print-out-paths \
  "$tool_source#zig" "$tool_source#cargo-zigbuild" "$tool_source#cmake" "$tool_source#file")
for path in $tool_paths; do PATH="$path/bin:$PATH"; done

sysroot=$(rustc --print sysroot)
cargo_home=${CARGO_HOME:-$HOME/.cargo}
# Build paths end up in panic messages and in the C library's error strings: map every local prefix to a neutral one,
# so the binary names no machine.
remap=(--remap-path-prefix="$work=/src" --remap-path-prefix="$sysroot=/rustc")
cflags=("-ffile-prefix-map=$work=/src")
for src in "$cargo_home"/registry/src/*/ "$cargo_home"/git/checkouts/; do
  if [ -d "$src" ]; then
    remap+=(--remap-path-prefix="${src%/}=/cargo")
    cflags+=("-ffile-prefix-map=${src%/}=/cargo")
  fi
done
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C strip=symbols ${remap[*]}"
export CFLAGS_x86_64_unknown_linux_musl="${cflags[*]}"
cargo zigbuild --locked --release --target "$target"

out="$CCID_RELEASE_DIR/cbkp-v${CCID_RELEASE_VERSION}-$target"
install -m 0755 "$CARGO_TARGET_DIR/$target/release/cbkp" "$out"
# The release must be a static binary that runs anywhere, and it must answer with the released version.
file -b "$out" | grep -q 'static' || { echo "cbkp is not statically linked: $(file -b "$out")" >&2; exit 1; }
[ "$(env -i "$out" --version)" = "cbkp $CCID_RELEASE_VERSION" ] || { echo "cbkp --version does not name $CCID_RELEASE_VERSION" >&2; exit 1; }
