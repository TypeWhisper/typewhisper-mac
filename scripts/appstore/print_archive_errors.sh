#!/bin/bash
# Prints why an archive failed, for the public workflow log.
#
# The source of the modules at Packages/TypeWhisperModules is not public, so nothing
# that could come from it is printed, only counted:
# - Lines that name the modules.
# - Errors without a file, unless they start like one of Xcode's signing errors or say
#   that the disk is full. Swift reports some errors that way, and their text can name
#   a type or symbol.
# Compilers also print source excerpts. Only lines that start like a diagnostic count:
# with "error:", a file path or a tool's name.
#
# Usage: scripts/appstore/print_archive_errors.sh <xcodebuild log>
set -euo pipefail

log="$1"
diagnostic='^((/[[:alnum:]_][^|]*|[[:alnum:]_+.-]+|<unknown>:0): )?(fatal )?error: |^Undefined symbols|^ld: '
without_file='^(<unknown>:0: )?(fatal )?error: '
environment='^error: (No profiles for |No signing certificate |No Account |Provisioning profile |Signing for |Entitlements file |"[^"]*" (requires a|has conflicting) provisioning |No space left on device)'

causes="$(grep -E "$diagnostic" "$log" | grep -v '^ld: warning: ' | sort -u || true)"
public="$(awk -v without_file="$without_file" -v environment="$environment" '
    /TypeWhisperModules/ { next }
    $0 ~ without_file && $0 !~ environment { next }
    { print }
' <<<"$causes")"
total="$(grep -c . <<<"$causes" || true)"
shown="$(grep -c . <<<"$public" || true)"

[[ -z "$public" ]] || printf '%s\n' "$public"
if [[ "$total" -gt "$shown" ]]; then
    echo "Not shown: $((total - shown)) error line(s) from the modules or without a file. Build the pinned commit locally to see them."
elif [[ "$total" -eq 0 ]]; then
    echo "The log names no error. This output is not complete; reproduce the archive with scripts/appstore/testflight-local.sh."
fi
