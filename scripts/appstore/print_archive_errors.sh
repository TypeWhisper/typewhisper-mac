#!/bin/bash
# Prints why an archive failed, for the public workflow log.
#
# The source of the modules at Packages/TypeWhisperModules is not public, so lines
# that name them are only counted. Compilers also print source excerpts, which name no
# file, so only lines that start like a diagnostic count: with "error:", a file path or
# a tool's name.
#
# Usage: scripts/appstore/print_archive_errors.sh <xcodebuild log>
set -euo pipefail

log="$1"
diagnostic='^((/[[:alnum:]_][^|]*|[[:alnum:]_+.-]+): )?(fatal )?error: |^Undefined symbols|^ld: '
causes="$(grep -E "$diagnostic" "$log" | grep -v '^ld: warning: ' | sort -u || true)"
public="$(grep -v 'TypeWhisperModules' <<<"$causes" | head -50 || true)"
hidden="$(grep -c 'TypeWhisperModules' <<<"$causes" || true)"

[[ -z "$public" ]] || printf '%s\n' "$public"
if [[ "$hidden" -gt 0 ]]; then
    echo "Not shown: $hidden error line(s) in the modules. Build the pinned commit locally to see them."
elif [[ -z "$public" ]]; then
    echo "The log names no error. This output is not complete; reproduce the archive with scripts/appstore/testflight-local.sh."
fi
