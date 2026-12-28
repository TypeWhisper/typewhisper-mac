#!/bin/bash
# Takes the apps of local App Store builds out of Launch Services.
#
# Xcode registers every app it builds, also the app of each insertion key
# (Contents/Library/InsertionKeys). macOS then offers their services, and the
# frontmost app hands F keys to a build nobody uses. The files stay in place;
# launching an app registers it again.
#
# build-dev.sh and release-audit.sh run this after each build. Run it yourself
# after calling xcodebuild directly or testing in Xcode.
#
# Usage: scripts/appstore/unregister_builds.sh [folder]
#   folder   build output to unregister, default: build/ of this checkout
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
folder="${1:-$repo_root/build}"
case "$folder" in
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
# Launch Services stores paths without "..", "." and symbolic links.
folder="$(perl -MCwd=realpath -e 'print realpath($ARGV[0]) // ""' "$folder")"
if [[ -z "$folder" ]]; then
    echo "No such folder: ${1:-build}" >&2
    exit 1
fi

lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
pbs=/System/Library/CoreServices/pbs

# Only apps below the folder. Paths come from Launch Services, not from the
# disk, because an app can stay registered after its files are gone.
registered_apps() {
    "$lsregister" -dump 2>/dev/null \
        | sed -nE 's/^path: +(.*\.app)( \(0x[0-9a-f]+\))?$/\1/p' \
        | FOLDER="$folder/" awk 'index($0, ENVIRON["FOLDER"]) == 1 && !seen[$0]++'
}

apps="$(registered_apps)"
[[ -n "$apps" ]] || exit 0

# Right after a build macOS is still registering apps, so one pass can miss some.
left="$apps"
for _ in 1 2 3 4 5; do
    while IFS= read -r app; do
        "$lsregister" -u "$app" >/dev/null 2>&1 || true
    done <<<"$left"
    sleep 1
    left="$(registered_apps)"
    [[ -n "$left" ]] || break
done

# Makes macOS build its list of services again.
"$pbs" -flush >/dev/null 2>&1 || true
"$pbs" -update >/dev/null 2>&1 || true

if [[ -n "$left" ]]; then
    echo "Still registered with Launch Services:" >&2
    while IFS= read -r app; do echo "  $app" >&2; done <<<"$left"
    exit 1
fi
echo "Unregistered $(grep -c . <<<"$apps") apps of local builds."
