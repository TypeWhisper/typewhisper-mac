#!/bin/bash
# Prints why an archive failed, for the public workflow log.
#
# The source of the modules at Packages/TypeWhisperModules is not public, so lines
# that name them are only counted. Compiler excerpts ("  | `- error: ...") name no
# file and are left out; the same error is also reported with its file.
#
# Usage: scripts/appstore/print_archive_errors.sh <xcodebuild log>
set -euo pipefail

log="$1"
causes="$(grep -E '(^|[[:space:]])(fatal )?error: |^Undefined symbols|^ld: |^\*\* .* \*\*$' "$log" \
    | grep -Ev '^[[:space:]]*\|' | sort -u || true)"
public="$(grep -v 'TypeWhisperModules' <<<"$causes" | head -50 || true)"
hidden="$(grep -c 'TypeWhisperModules' <<<"$causes" || true)"

[[ -z "$public" ]] || printf '%s\n' "$public"
if [[ "$hidden" -gt 0 ]]; then
    echo "Not shown: $hidden error line(s) in the modules. Build the pinned commit locally to see them."
elif ! grep -Eq 'error: |^Undefined symbols|^ld: ' <<<"$public"; then
    echo "The log names no error. This output is not complete; reproduce the archive with scripts/appstore/testflight-local.sh."
fi
