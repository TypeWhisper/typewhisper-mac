#!/usr/bin/env bash
# Writes the checksums of the text rules that other TypeWhisper apps copy (docs/text-rules.md).
set -euo pipefail
cd "$(dirname "$0")/.."
# A file that cannot be read has to stop the script before it replaces the list.
sums=""
for file in TypeWhisper/Resources/TextRules/*.json TypeWhisperTests/Fixtures/TextRules/*.json; do
  sum="$(shasum -a 256 "$file" | cut -d ' ' -f 1)"
  sums+="$sum  $(basename "$file")"$'\n'
done
printf '%s' "$sums" > TypeWhisperTests/Fixtures/TextRules/SHA256SUMS
