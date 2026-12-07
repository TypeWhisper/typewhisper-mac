# Names from Contacts

Dictionary > More Dictionary Actions > Import from Contacts adds the names from the user's contacts as dictionary terms. TypeWhisper for iOS uses the same rules, so both devices create the same terms and the sync merges them.

## Reading

- TypeWhisper asks for access only when the user clicks Import Names. The update at launch never asks; without access it does nothing.
- The fetch requests only the given name, family name, nickname and, with "Include company names" (on by default), organization name. No other field is read.
- Every field becomes its own term. A full name is not added as one term, and a field is not split further ("van der Berg" stays one term).
- A field is trimmed and runs of whitespace become one space. Fields shorter than 2 or longer than 100 characters and fields without a letter are skipped.
- Names are deduplicated by their sync item ID (`UserDataSyncIdentity.dictionaryItemID`, case and diacritic insensitive), among themselves and against existing terms. The first spelling read wins. A name whose term already exists is skipped and the existing term does not change.

## Stored entries and sync

- New entries are terms with `source: "contacts"`, `caseSensitive: false`, `isEnabled: true`, no `ctcMinSimilarity` and `createdAt = updatedAt` = import time.
- The sync carries the source in the existing `source` field. There is no new field and no schema change. Apps that do not know the value read the entry as a manual term: Mac and iOS decode an unknown source as none, Windows as `Manual`, and Linux recognizes only `autoLearned`.
- When the user changes the text, case sensitivity or boosting of an imported term, it becomes a manual term (synced without `source`). Turning it on or off keeps the source.
- Remove Imported Names deletes every term whose source is still `contacts`, including terms imported on another device. The deletions sync as usual. It also turns off the update at launch.

## Update at launch

"Update names when TypeWhisper starts" is a setting of this Mac, off by default, and not synced or exported. When on and access is granted, each launch reads the contacts in the background and:

- adds names that are new since the last read. Names the user deleted from the dictionary stay deleted.
- removes terms whose source is still `contacts`, which this Mac read from its contacts before, and which are no longer there. Terms imported on another device are never removed by this Mac.
- removes nothing when the read returns no names.

An explicit import follows the same rules but also adds names the user deleted before. To remember which names it read, the Mac stores SHA-256 digests of their sync item IDs, not the names.

## Recognition

Imported names come after the user's own and learned terms. Engines with a term budget and the vocabulary for LLM prompts keep the first entries, so a large import never pushes out a term that worked before.
