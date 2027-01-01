# Shared text rules

The TypeWhisper apps clean up dictations with the same rules on every platform. The rules, limits
and instructions are data. Each app has its own code that reads them, and runs the same cases.

| File in `TypeWhisper/Resources/TextRules` | Contents | Cases in `TypeWhisperTests/Fixtures/TextRules` | Mac code |
| --- | --- | --- | --- |
| `spoken-commands.json` | Requests at the start of a dictation, such as "Make it shorter." | `spoken-commands-cases.json` | `SpokenCommandParser` |
| `answer-check.json` | Limits for checking a language model's answer | `answer-check-cases.json` | `CleanupAnswerCheck` |
| `polish-instructions.json` | Instructions for the language model | none | `PolishInstructions` |
| none | Order of the steps before and after the model | `cleanup-cases.json` | `PolishTextRules` |

Nothing in the app uses these types yet.

## Using the files in another app

1. Copy both folders unchanged, including `SHA256SUMS`, and note the commit they come from.
2. Add a test that compares the copies with `SHA256SUMS`. Turn off line ending conversion for them
   (`-text` in `.gitattributes`), or the checksums differ on Windows.
3. Refuse a file with another `format` than the app was written for.
4. Run every case.

The patterns work in ICU (`NSRegularExpression`) and .NET. Keep to what both support: named groups
as `(?<name>...)`, `\p{L}` classes, no possessive quantifiers. In .NET, use
`RegexOptions.CultureInvariant`.

Lengths count UTF-16 units. Compare letters in NFC. Similarity is twice the longest common
subsequence divided by the sum of both lengths.

The answer check compares both texts word by word. Do not keep a full table of lengths in memory
for that: two dictations of 10,000 words would need 400 MB. The Mac app keeps one bit for each pair
of words. If more than 400 million pairs are left after the common start, it reports `foreign`.

Spoken commands have to see the transcript before any other step, because the punctuation after
the request decides whether it runs.

## Changing a rule

1. Change the file here first, never in a copy.
2. Raise `version` in the file. Raise `format` only when an app that reads the old format would
   misread the file.
3. Add a case with an invented text. No text from users, and no names of people we know.
4. Run `scripts/update_text_rules_checksums.sh` and `TextRulesTests`.
5. For spoken commands, check new sentences that nobody used for tuning. A change is only worth it
   if it recognizes more requests and runs no additional ordinary sentence.
