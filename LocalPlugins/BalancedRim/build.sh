#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
host="${TYPEWHISPER_APP:-/Applications/TypeWhisper.app}"
frameworks="$host/Contents/Frameworks"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$host/Contents/Info.plist")"
[[ "$version" == 1.8.3 ]] || { echo 'This plugin build targets TypeWhisper 1.8.3; verify SDK compatibility before using other versions.' >&2; exit 1; }
[[ "$(uname -m)" == arm64 ]] || { echo 'Apple Silicon required.' >&2; exit 1; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/sdk" "$work/module" "$work/BalancedRimPlugin.bundle/Contents/MacOS" "$work/BalancedRimPlugin.bundle/Contents/Resources"
git -C "$repo" archive v1.8.3 TypeWhisperPluginSDK/Sources/TypeWhisperPluginSDK | tar -x -C "$work/sdk"
sdk="$work/sdk/TypeWhisperPluginSDK/Sources/TypeWhisperPluginSDK"
# Remove two unused SwiftUI views requiring Xcode-only macro tooling; compile
# the remaining matching SDK declarations and link the installed SDK binary.
python3 - "$sdk" <<'PY'
import pathlib, sys
p=pathlib.Path(sys.argv[1]); f=p/'TypeWhisperPlugin.swift'; s=f.read_text(); a=s.index('public struct MemoryRowView: View {'); b=s.index('public struct MemoryQuery:',a); f.write_text(s[:a]+s[b:]); (p/'PluginModelImportButton.swift').rename(p/'PluginModelImportButton.swift.excluded')
PY
swiftc -swift-version 6 -target arm64-apple-macosx14.0 -parse-as-library -emit-module -module-name TypeWhisperPluginSDK -emit-module-path "$work/module/TypeWhisperPluginSDK.swiftmodule" "$sdk/"*.swift
swiftc -swift-version 6 -target arm64-apple-macosx14.0 -parse-as-library -whole-module-optimization -emit-object -module-name BalancedRimPlugin -I "$work/module" -F "$frameworks" "$here/Sources/"*.swift -o "$work/plugin.o"
app="$work/BalancedRimPlugin.bundle"
swiftc -target arm64-apple-macosx14.0 "$work/plugin.o" -F "$frameworks" -framework TypeWhisperPluginSDK -Xlinker -bundle -Xlinker -rpath -Xlinker "$frameworks" -o "$app/Contents/MacOS/BalancedRimPlugin"
cp "$here/Resources/Info.plist" "$app/Contents/"
cp "$here/Resources/manifest.json" "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
swiftc -swift-version 6 -parse-as-library -target arm64-apple-macosx14.0 -I "$work/module" -F "$frameworks" -framework TypeWhisperPluginSDK -Xlinker -rpath -Xlinker "$frameworks" "$here/Tests/LoadCheck.swift" -o "$work/check-plugin"
"$work/check-plugin" "$app"
out="${1:-$here/build}"
mkdir -p "$out"
ditto -c -k --keepParent "$app" "$out/BalancedRimPlugin-arm64.zip"
(cd "$out" && shasum -a 256 BalancedRimPlugin-arm64.zip > SHA256SUMS.txt)
echo "Built and tested: $out/BalancedRimPlugin-arm64.zip"
