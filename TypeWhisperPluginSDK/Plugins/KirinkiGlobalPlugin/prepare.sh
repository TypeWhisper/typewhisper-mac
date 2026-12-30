#!/bin/bash
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
mkdir -p "$KIRINKI_ROOT"
cd "$KIRINKI_ROOT"
revision=ce75215bc6523349849b7a239e8759f66dda9e6b
curl --retry 3 -fsSL "https://github.com/Feanor-Labs/kirinki/archive/$revision.tar.gz" -o source.tar.gz
echo '6cf03e5c38c80fa7ac51e43140d66996339c8844e24b652e282c818b7f2affef  source.tar.gz' | shasum -a 256 -c -
tar xzf source.tar.gz --strip-components=1 "kirinki-$revision/cpp"
cmake -G "Unix Makefiles" -S cpp -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DKIRINKI_BUILD_SHARED=OFF \
    -DKIRINKI_BUILD_TESTS=OFF -DKIRINKI_BUILD_CLI=OFF -DKIRINKI_ENABLE_WERROR=OFF
cmake --build build --target kirinki -j 4
