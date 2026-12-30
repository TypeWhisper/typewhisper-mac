#!/usr/bin/env bash
# Writes the checksums of the text rules that other TypeWhisper apps copy (docs/text-rules.md).
set -euo pipefail
cd "$(dirname "$0")/.."
for file in TypeWhisper/Resources/TextRules/*.json TypeWhisperTests/Fixtures/TextRules/*.json; do
  printf '%s  %s\n' "$(shasum -a 256 "$file" | cut -d ' ' -f 1)" "$(basename "$file")"
done > TypeWhisperTests/Fixtures/TextRules/SHA256SUMS
