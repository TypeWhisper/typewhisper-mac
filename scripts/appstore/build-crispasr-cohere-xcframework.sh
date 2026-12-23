#!/bin/bash
# Builds CrispASRCohere.xcframework (CrispASR's cohere_v2 backend for Cohere
# Transcribe 2 and Nano with GGML: Metal, Accelerate/BLAS and CPU) as a static
# library for macOS arm64, deployment target 14.0, plus the precompiled GGML
# Metal kernels (default.metallib, ggml-tensor.metallib) that the App Store
# edition's plugin ships as resources. See Vendor/CrispASRCohere/README.md.
# Applies scripts/appstore/crispasr-ggml-appstore.patch to the ggml submodule.
# Usage: build-crispasr-cohere-xcframework.sh <crispasr-checkout> <output-dir>
set -euo pipefail
SRC="$(cd "$1" && pwd)"
PATCH="$(cd "$(dirname "$0")" && pwd)/crispasr-ggml-appstore.patch"
if ! git -C "$SRC/ggml" apply --reverse --check "$PATCH" 2>/dev/null; then
    git -C "$SRC/ggml" apply "$PATCH"
fi
OUT="$(mkdir -p "$2" && cd "$2" && pwd)"
BUILD="$OUT/build"
MACOS_MIN=14.0
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
VERSION="$(cat "$SRC/VERSION")"
LIBS=(ctc-align crispasr-core ggml ggml-base ggml-cpu ggml-metal ggml-blas)

cmake -S "$SRC" -B "$BUILD/macos" -G Ninja \
    -DCMAKE_OSX_SYSROOT=macosx \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=$MACOS_MIN \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS=-fno-common \
    -DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew \
    -DBUILD_SHARED_LIBS=OFF \
    -DCRISPASR_BUILD_EXAMPLES=OFF -DCRISPASR_BUILD_TESTS=OFF -DCRISPASR_BUILD_SERVER=OFF \
    -DCRISPASR_NO_C2PA_NATIVE=ON -DCRISPASR_OPUS=OFF -DCRISPASR_CURL=OFF -DCRISPASR_SDL2=OFF \
    -DLAME_INCLUDE_DIR=NOTFOUND -DLAME_LIBRARY=NOTFOUND -DMP3LAME_INCLUDE_DIR=NOTFOUND -DMP3LAME_LIBRARY=NOTFOUND \
    -DOPUS_INCLUDE_DIR=NOTFOUND -DOPUS_LIBRARY=NOTFOUND -DOPUSFILE_INCLUDE_DIR=NOTFOUND -DOPUSFILE_LIBRARY=NOTFOUND \
    -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=OFF -DGGML_METAL_USE_BF16=ON \
    -DGGML_METAL_TARGET_OS=macosx \
    -DGGML_BLAS_DEFAULT=ON -DGGML_NATIVE=OFF -DGGML_CPU_ARM_ARCH=armv8.2-a+dotprod+fp16 -DGGML_OPENMP=OFF \
    > "$OUT/configure.log" 2>&1
cmake --build "$BUILD/macos" --target cohere_v2 ggml-metal-lib > "$OUT/build.log" 2>&1

mkdir -p "$OUT/Metal"
for lib in default ggml-tensor; do
    metallib=$(find "$BUILD/macos" -name "$lib.metallib" -not -path "*/CMakeFiles/*" | head -1)
    [ -n "$metallib" ] || { echo "missing $lib.metallib" >&2; exit 1; }
    cp "$metallib" "$OUT/Metal/"
done

built_archive() { # <library>
    local archive
    archive=$(find "$BUILD/macos" -name "lib$1.a" -not -path "*/CMakeFiles/*" | head -1)
    [ -n "$archive" ] || { echo "missing lib$1.a" >&2; exit 1; }
    printf '%s' "$archive"
}
archives=()
for lib in "${LIBS[@]}"; do
    archives+=("$(built_archive "$lib")")
done
# One relocatable object that holds only what the backend needs and exports
# only its C API, so GGML stays private to the plugin.
printf '_cohere_v2_*\n' > "$BUILD/exports.txt"
xcrun --sdk macosx clang -r -target arm64-apple-macos$MACOS_MIN -nostdlib \
    -Wl,-exported_symbols_list,"$BUILD/exports.txt" \
    -Wl,-force_load,"$(built_archive cohere_v2)" "${archives[@]}" \
    -o "$BUILD/CrispASRCohere.o"
undefined="$(nm -u "$BUILD/CrispASRCohere.o")"
if grep -E '^_(fork|vfork|exec.*|posix_spawn.*|popen|system)$' <<<"$undefined"; then
    echo "the library can launch processes" >&2
    exit 1
fi
rm -f "$BUILD/libCrispASRCohere.a"
libtool -static -o "$BUILD/libCrispASRCohere.a" "$BUILD/CrispASRCohere.o"

HEADERS="$BUILD/Headers/CrispASRCohere"
rm -rf "$BUILD/Headers"
mkdir -p "$HEADERS"
cp "$SRC/src/cohere_v2.h" "$HEADERS/"
cat > "$HEADERS/module.modulemap" <<'MM'
module CrispASRCohere {
    header "cohere_v2.h"

    link "c++"
    link framework "Accelerate"
    link framework "Foundation"
    link framework "Metal"

    export *
}
MM
rm -rf "$OUT/CrispASRCohere.xcframework"
xcodebuild -create-xcframework \
    -library "$BUILD/libCrispASRCohere.a" -headers "$BUILD/Headers" \
    -output "$OUT/CrispASRCohere.xcframework"
echo "CrispASR $VERSION ($(git -C "$SRC" rev-parse HEAD))"
find "$OUT/CrispASRCohere.xcframework" -name "*.a" -exec shasum -a 256 {} +
shasum -a 256 "$OUT/Metal"/*.metallib
