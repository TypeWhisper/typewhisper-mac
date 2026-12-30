#!/bin/bash
# Builds the helper for macOS arm64. The same sources and toolchain give the same program, apart
# from its build ID, which depends on the folder.
# Also writes the link to the source commit, which the plugin shows and contains.
# Usage: build.sh <folder of the plugin>
set -euo pipefail
TOOLCHAIN=1.101.0
HERE="$(cd "$(dirname "$0")" && pwd)"
PLUGIN="$(cd "$1" && pwd)"
OUT="$PLUGIN/Helpers/tinyasr-helper"
CARGO="${CARGO:-$HOME/.cargo/bin/cargo}"
TARGET="${CARGO_TARGET_DIR:-$HERE/target}"

"$CARGO" --version | grep -q "^cargo $TOOLCHAIN " || { echo "expected Rust $TOOLCHAIN" >&2; exit 1; }
cd "$HERE"
[ -z "$(git status --porcelain -- .)" ] || { echo "commit the sources first" >&2; exit 1; }
COMMIT="$(git log -1 --format=%H -- .)"
# The remapped paths keep the builder's folders out of the program.
MACOSX_DEPLOYMENT_TARGET=14.0 \
RUSTFLAGS="--remap-path-prefix=$HERE=tinyasr-helper --remap-path-prefix=$HOME=home" \
    "$CARGO" build --release --locked --target aarch64-apple-darwin --target-dir "$TARGET"
mkdir -p "$(dirname "$OUT")"
cp "$TARGET/aarch64-apple-darwin/release/tinyasr-helper" "$OUT"
# Without -q: grep would stop early, and the failing pipe would count as "not found".
if strings "$OUT" | grep -F -- "$HOME" >/dev/null; then echo "the program names a folder of the builder" >&2; exit 1; fi
echo "https://github.com/TypeWhisper/typewhisper-mac/tree/$COMMIT/Vendor/TinyASRHelper" > "$PLUGIN/HELPER-SOURCE.txt"
shasum -a 256 "$OUT"
