import AppKit
import FluidAudio
import Foundation
import NaturalLanguage
import TypeWhisperPluginSDK

/// Rescores dictionary terms in a Transcribe 2 transcript on Parakeet's CTC vocabulary model
/// (parakeet-ctc-110m), the way the Parakeet plugin rescores its own transcripts: the same
/// thresholds (each term's `ctcMinSimilarity`, else FluidAudio's floor for the vocabulary
/// size), the same span search and the same guards. A run of words that reads like a term is
/// compared with the term on the audio of those words, and the term replaces them only when
/// it scores better there and the change passes `CohereVocabularyGuard`.
///
/// The iOS app does the same for Cohere Transcribe 2. Cohere's decoder can also be biased
/// toward terms (CrispASR hotwords), which found about as many terms, but with 342 terms in
/// the dictionary it changed 23 (Transcribe 2) and 30 (Nano) of 180 recordings without any
/// term, against 0 and 1 for this rescoring.
enum CohereVocabularyRescoring {
    /// One dictionary term and its own similarity threshold; nil is the automatic one.
    struct Term: Sendable, Equatable {
        let text: String
        let minSimilarity: Float?
    }

    /// The span search's margin around a candidate, as for Parakeet.
    static let marginSeconds = 0.5
    /// Most terms one vocabulary holds, as for Parakeet.
    static let maximumTermCount = 256

    /// The vocabulary for `terms`, nil when none of them has CTC tokens.
    static func vocabulary(for terms: [Term], tokenizer: CtcTokenizer) -> CustomVocabularyContext? {
        let vocabularyTerms = terms.prefix(maximumTermCount).compactMap { term -> CustomVocabularyTerm? in
            let ids = tokenizer.encode(term.text)
            guard !ids.isEmpty else { return nil }
            return CustomVocabularyTerm(
                text: term.text,
                weight: 10.0,
                ctcTokenIds: ids,
                minSimilarity: term.minSimilarity
            )
        }
        return vocabularyTerms.isEmpty ? nil : CustomVocabularyContext(terms: vocabularyTerms)
    }

    /// The rescorer's settings. Acoustic-only rescue can inject unrelated short dictionary words.
    /// The confident-word gate is off because Cohere gives no token confidences: every word of
    /// `tokenTimings` carries 1, and since FluidAudio 0.18 a span heard that confidently loses the
    /// term's bonus, so "Zuthan Marina" stayed instead of becoming "Zeuthen Marina".
    static var rescorerConfig: VocabularyRescorer.Config {
        VocabularyRescorer.Config(spotterRescueEnabled: false, confidentWordBiasGate: false)
    }

    static func makeRescorer(
        spotter: CtcKeywordSpotter,
        vocabulary: CustomVocabularyContext,
        ctcModelDirectory: URL
    ) async throws -> VocabularyRescorer {
        try await VocabularyRescorer.create(
            spotter: spotter,
            vocabulary: vocabulary,
            config: rescorerConfig,
            ctcModelDirectory: ctcModelDirectory
        )
    }

    /// The transcript with the terms the rescorer prefers, before `CohereVocabularyGuard`
    /// checks each change; nil when it changes nothing or refuses.
    static func rescoredCandidate(
        transcript: String,
        tokenTimings: [TokenTiming],
        logProbs: [[Float]],
        frameDuration: Double,
        rescorer: VocabularyRescorer,
        vocabulary: CustomVocabularyContext
    ) -> String? {
        guard !tokenTimings.isEmpty, !logProbs.isEmpty else { return nil }
        let configuration = ContextBiasingConstants.rescorerConfig(forVocabSize: vocabulary.terms.count)
        let output = rescorer.ctcTokenRescore(
            transcript: transcript,
            tokenTimings: tokenTimings,
            logProbs: logProbs,
            frameDuration: frameDuration,
            cbw: configuration.cbw,
            marginSeconds: marginSeconds,
            minSimilarity: max(configuration.minSimilarity, vocabulary.minSimilarity)
        )
        guard output.wasModified, output.text != transcript else { return nil }
        // The span search can shorten an already correct phrase ("uses GitHub Actions" to
        // "GitHub Actions"), and its output has no replacement ranges, so such a result is
        // dropped as a whole.
        guard !output.replacements.contains(where: { replacement in
            replacement.shouldReplace && replacement.replacementWord.map {
                removesTextAroundExistingTerm(original: replacement.originalWord, replacement: $0)
            } == true
        }) else {
            return nil
        }
        return output.text
    }

    static func removesTextAroundExistingTerm(original: String, replacement: String) -> Bool {
        // Ignore spelling separators so compounds and split names are protected too, while
        // capitalization and spacing corrections remain possible.
        func lettersAndNumbers(_ text: String) -> String {
            String(text.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            ).filter { $0.isLetter || $0.isNumber })
        }
        let source = lettersAndNumbers(original)
        let term = lettersAndNumbers(replacement)
        return !term.isEmpty && source != term && source.contains(term)
    }

    /// One token per word of `text`, timed by Cohere's word times, so the rescorer rebuilds
    /// the text from exactly these words and a text without a replacement stays as it was.
    ///
    /// The timed words are the text's words in order. Words of punctuation alone have no time
    /// and take the end of the word before them. Nil when the words do not spell the text, for
    /// example for Japanese or Chinese text without spaces; that recording goes without rescoring.
    static func tokenTimings(text: String, words: [(text: String, start: Double, end: Double)]) -> [TokenTiming]? {
        let textWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !textWords.isEmpty, !words.isEmpty else { return nil }
        var timings: [TokenTiming] = []
        timings.reserveCapacity(textWords.count)
        var next = 0
        var previousEnd: Double = 0
        for word in textWords {
            if next < words.count, sameWord(words[next].text, word),
               words[next].start.isFinite, words[next].end.isFinite {
                let start = max(previousEnd, words[next].start)
                let end = max(start, words[next].end)
                timings.append(timing(word, start: start, end: end))
                previousEnd = end
                next += 1
            } else if !word.contains(where: { $0.isLetter || $0.isNumber }) {
                timings.append(timing(word, start: previousEnd, end: previousEnd))
            } else {
                return nil
            }
        }
        return next == words.count ? timings : nil
    }

    private static func timing(_ word: String, start: Double, end: Double) -> TokenTiming {
        TokenTiming(token: "\u{2581}" + word, tokenId: 0, startTime: start, endTime: end, confidence: 1)
    }

    /// The same word, or the same letters and digits with other punctuation around them.
    private static func sameWord(_ timed: String, _ written: String) -> Bool {
        let timed = timed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard timed != written else { return true }
        let timedKey = timed.filter { $0.isLetter || $0.isNumber }
        return !timedKey.isEmpty && timedKey == written.filter { $0.isLetter || $0.isNumber }
    }
}

/// The Parakeet plugin's guard for rescored transcripts (`ParakeetVocabularyGuard`), kept as a
/// copy because plugins share no code beyond the SDK. The iOS app checks Cohere's rescoring
/// with the same rules.
enum CohereVocabularyGuard {
    /// Keeps each change between `original` and `rescored` that `accepts` allows, and the
    /// original text, line breaks included, everywhere else.
    ///
    /// `personalNames` are the words of `original` that `personalNames(in:language:)` takes for
    /// names of people; without them every known word outside the rules of `isSettled` is settled.
    static func filter(
        original: String,
        rescored: String,
        personalNames: Set<String> = [],
        isKnownWord: (String) -> Bool
    ) -> String {
        guard original != rescored else { return original }
        let originalWords = original.split(whereSeparator: \.isWhitespace)
        let before = originalWords.map(String.init)
        let after = rescored.split(whereSeparator: \.isWhitespace).map(String.init)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        // Compared without sentence punctuation: a word that only lost its comma is no change, so
        // it cannot vouch for the word after it ("Zorvanek, I" -> "Zorvanek Media").
        for change in after.map(withoutDelimiters).difference(from: before.map(withoutDelimiters)) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }

        var output = ""
        var copiedUpTo = original.startIndex
        var i = 0
        var j = 0
        while i < before.count || j < after.count {
            if i < before.count, j < after.count, !removed.contains(i), !inserted.contains(j) {
                i += 1
                j += 1
                continue
            }
            let start = i
            var replaced: [String] = []
            var replacement: [String] = []
            while (i < before.count && removed.contains(i)) || (j < after.count && inserted.contains(j)) {
                while i < before.count, removed.contains(i) { replaced.append(before[i]); i += 1 }
                while j < after.count, inserted.contains(j) { replacement.append(after[j]); j += 1 }
            }
            // `accepts` refuses a change that removes no word, so `start < i`.
            guard accepts(replaced: replaced, replacement: replacement, personalNames: personalNames, isKnownWord: isKnownWord) else { continue }
            if replaced.count > 1, replaced.count == replacement.count {
                // Neighbouring words replaced one by one keep their own punctuation and the text
                // between them: "Zeuten!\n\nPratic." becomes "Zeuthen!\n\nPraatik.".
                for (offset, word) in replacement.enumerated() {
                    let source = originalWords[start + offset]
                    output += original[copiedUpTo..<source.startIndex]
                    output += carryingDelimiters(from: [String(source)], to: [word])[0]
                    copiedUpTo = source.endIndex
                }
            } else {
                // Words drawn into one term lose the text between them, so a line break between
                // them ends the name.
                guard !original[originalWords[start].startIndex..<originalWords[i - 1].endIndex]
                    .contains(where: \.isNewline) else { continue }
                output += original[copiedUpTo..<originalWords[start].startIndex]
                output += carryingDelimiters(from: replaced, to: replacement).joined(separator: " ")
                copiedUpTo = originalWords[i - 1].endIndex
            }
        }
        guard copiedUpTo > original.startIndex else { return original }
        return output + original[copiedUpTo...]
    }

    /// A change is kept when it only joins, recases or adds symbols to words ("type whisper" ->
    /// "TypeWhisper", "C" -> "C++"), or when it rewrites at least one word that is not
    /// `isSettled` and every settled word it removes is spelled inside the term ("PostGur SQL" ->
    /// "PostgreSQL", but not "Tasmine sent" -> "Tasmeen"). A word of one or two letters is spelled
    /// inside almost any term, so it does not count there: "Ask Tasmine, a friend" stays. A
    /// settled word may also go when the change draws it into fewer words with no punctuation
    /// between them and the term is about as long as those words, as with a name heard in pieces
    /// ("Corbin Jan" -> "Korbinian"). With a comma between them ("Corbin, Jan") or a term much
    /// shorter than the words ("Tasmine sent"), the term would swallow a word of the sentence.
    static func accepts(
        replaced: [String],
        replacement: [String],
        personalNames: Set<String> = [],
        isKnownWord: (String) -> Bool
    ) -> Bool {
        guard !replaced.isEmpty, !replacement.isEmpty else { return false }
        if joiningKey(replaced) == joiningKey(replacement) {
            let kept = edgeSymbols(replacement)
            return edgeSymbols(replaced).allSatisfy { kept[$0.key, default: 0] >= $0.value }
        }
        // Only the punctuation around the whole run is carried over, so a change in the number of
        // words may not cross punctuation inside it: "Kay, Mana", "Kay— Mana" and "Kay—+ Mana"
        // stay even when neither word is settled. Symbols next to the punctuation do not hide it.
        if replaced.count > 1, replaced.count != replacement.count {
            let isEdge: (Character) -> Bool = { $0.isPunctuation || $0.isSymbol }
            let inner = replaced.dropLast().contains { word in
                word.reversed().prefix(while: isEdge).contains(where: \.isPunctuation)
            } || replaced.dropFirst().contains { word in
                word.prefix(while: isEdge).contains(where: \.isPunctuation)
            }
            guard !inner else { return false }
        }
        let term = letters(replacement.joined())
        let settled = replaced.map { isSettled(bare($0), personalNames: personalNames, isKnownWord: isKnownWord) }
        let joinsPieces = replaced.count > replacement.count
            && term.count * 5 >= letters(replaced.joined()).count * 4
            && replaced.dropLast().allSatisfy { $0.last.map { $0.isLetter || $0.isNumber } ?? false }
        return settled.contains(false) && zip(replaced, settled).allSatisfy { word, isSettled in
            let spelled = letters(word)
            return !isSettled || joinsPieces || (spelled.count > 2 && term.contains(spelled))
        }
    }

    /// A word the rescoring may not take on its own: one without letters, or one the spell
    /// checker knows that is short ("I"), among the most frequent words (`CohereCommonWords`:
    /// "morgen", "keine", "soon"), starts in lower case ("maximalen") or is no name of a person
    /// in the sentence (`personalNames`: "Die Rendite", "Postgres"). A rare known name stays
    /// open, because the model often hears a rare name as another name ("Kristof" for
    /// "Krzysztof", "Annalise" for "Anneliese"), and the CTC model has already compared both on
    /// the audio. Without the word list every known word is settled.
    ///
    /// The iOS app leaves every rare known word open. Here the CTC rescoring proposes many more
    /// changes (Cohere's words carry no confidences, so the confident-word gate is off), and that
    /// rule turned 18 instead of 4 of 3,140 benchmark clips of ordinary speech into worse text
    /// ("Die Miete" -> "Dietlinde", "Rendite" -> "Henrike").
    static func isSettled(_ word: String, personalNames: Set<String> = [], isKnownWord: (String) -> Bool) -> Bool {
        guard word.contains(where: \.isLetter) else { return true }
        guard isKnownWord(word) else { return false }
        return word.count <= 2
            || word.first?.isLowercase == true
            || CohereCommonWords.isEmpty
            || CohereCommonWords.contains(word)
            || !personalNames.contains(word)
    }

    /// The words of `text` that the system's name tagger takes for names of people in their
    /// sentence ("Thanks, Kristof." but not "Die Rendite stieg."), in the dictation `language`
    /// or, when it is detected, in the language the tagger recognizes.
    static func personalNames(in text: String, language: String?) -> Set<String> {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let code = language?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
        if let code, !["", "auto", "und"].contains(code) {
            tagger.setLanguage(NLLanguage(rawValue: code), range: text.startIndex..<text.endIndex)
        }
        var names = Set<String>()
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitPunctuation, .omitWhitespace]
        ) { tag, range in
            if tag == .personalName { names.insert(String(text[range])) }
            return true
        }
        return names
    }

    /// The word without the sentence punctuation around it.
    private static func withoutDelimiters(_ word: String) -> String {
        String(word.drop { openingDelimiters.contains($0) }
            .reversed().drop { trailingDelimiters.contains($0) }.reversed())
    }

    /// Symbols such as "+" and "#" belong to terms ("C++", "C#"), so only sentence punctuation
    /// and closing quotes and brackets are carried over.
    private static let trailingDelimiters: Set<Character> = [
        ".", ",", ";", ":", "!", "?", "…", "\"", "'", "”", "’", "»", ")", "]", "}",
    ]

    private static let openingDelimiters: Set<Character> = ["\"", "'", "“", "‘", "„", "«", "(", "[", "{"]

    /// The rescorer drops the punctuation around a word it replaces: "to Tasmine." becomes
    /// "to Tasmeen", and "(C.)" becomes "C++".
    static func carryingDelimiters(from replaced: [String], to replacement: [String]) -> [String] {
        guard let first = replaced.first, let last = replaced.last, !replacement.isEmpty else { return replacement }
        var words = replacement
        let leading = String(first.prefix { openingDelimiters.contains($0) })
        if !leading.isEmpty {
            words[0] = leading + String(words[0].drop { openingDelimiters.contains($0) })
        }
        let trailing = String(last.reversed().prefix { trailingDelimiters.contains($0) }.reversed())
        if !trailing.isEmpty {
            let end = words.count - 1
            words[end] = String(words[end].reversed().drop { trailingDelimiters.contains($0) }.reversed()) + trailing
        }
        return words
    }

    /// Symbols at the outer edges that belong to the word, not the sentence, such as "++" in C++,
    /// with how often each occurs.
    private static func edgeSymbols(_ words: [String]) -> [Character: Int] {
        let text = words.joined()
        let isEdge: (Character) -> Bool = { $0.isPunctuation || $0.isSymbol }
        let leading = text.prefix(while: isEdge).filter { !openingDelimiters.contains($0) }
        let trailing = text.reversed().prefix(while: isEdge).filter { !trailingDelimiters.contains($0) }
        var counts: [Character: Int] = [:]
        for symbol in Array(leading) + trailing { counts[symbol, default: 0] += 1 }
        return counts
    }

    /// The dictation language, or the user's languages when it is detected ("auto" or "und"
    /// name none), plus English, which users mix into every language.
    @MainActor
    static func spellCheckLanguages(
        for language: String?,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> [String] {
        let available = NSSpellChecker.shared.availableLanguages
        let named = language.flatMap { ["", "auto", "und"].contains($0.lowercased()) ? nil : $0 }
        let requested = (named.map { [$0] } ?? preferredLanguages) + ["en"]
        var languages: [String] = []
        for code in requested {
            let primary = code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            guard let match = available.first(where: { $0 == primary })
                ?? available.first(where: { $0.hasPrefix(primary + "_") }),
                !languages.contains(match) else { continue }
            languages.append(match)
        }
        return languages
    }

    @MainActor
    static func isKnownWord(_ word: String, languages: [String]) -> Bool {
        let checker = NSSpellChecker.shared
        return languages.contains { language in
            checker.checkSpelling(
                of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
            ).location == NSNotFound
        }
    }

    private static func bare(_ word: String) -> String {
        word.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    /// Ignores case, spaces and the symbols at the outer edges ("C" -> "C++", "NET" -> ".NET"),
    /// but not punctuation inside a word or accents, so "can't" -> "cant" and "schon" -> "schön"
    /// are not a mere recasing.
    private static func joiningKey(_ words: [String]) -> String {
        words.joined()
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    private static func letters(_ text: String) -> String {
        String(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber })
    }
}

/// The 5,000 most frequent words of German, English, Spanish, French, Italian and Dutch
/// (`common-words.txt`, from the Leipzig Corpora Collection, see THIRD_PARTY_LICENSE.txt). Past
/// this rank a word appears only a few times even in an hour of speech.
enum CohereCommonWords {
    private static let words: Set<String> = {
        guard let url = CohereLocalPlugin.localizationBundle.url(forResource: "common-words", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map(String.init))
    }()

    static var isEmpty: Bool { words.isEmpty }

    /// Ignores case and the punctuation at either end: "Und," and "und" are the same word.
    static func contains(_ word: String) -> Bool {
        words.contains(word.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased())
    }
}

/// Carries the changes that the rescoring and the joining made to a transcript into its timed
/// segments or words.
enum CohereSegmentCorrections {
    /// One change: the original words in `range` became `words`.
    private struct Change {
        let range: Range<Int>
        let words: [String]
    }

    /// `segments` with the words that changed between `original` and `corrected`, or nil when
    /// the segments' words do not spell `original`. A change stays in the segment of its first
    /// word; one that reaches into later segments merges them, so a joined term is shown for as
    /// long as it is spoken.
    static func apply(
        from original: String,
        to corrected: String,
        in segments: [PluginTranscriptionSegment]
    ) -> [PluginTranscriptionSegment]? {
        guard original != corrected else { return segments }
        let before = words(original)
        let segmentWords = segments.map { words($0.text) }
        guard !before.isEmpty, Array(segmentWords.joined()) == before,
              let changes = changes(from: before, to: words(corrected)) else { return nil }

        var segmentOfWord: [Int] = []
        for (index, wordsInSegment) in segmentWords.enumerated() {
            segmentOfWord += Array(repeating: index, count: wordsInSegment.count)
        }
        var changesBySegment = Array(repeating: [Change](), count: segments.count)
        for change in changes {
            changesBySegment[segmentOfWord[change.range.lowerBound]].append(change)
        }

        var result: [PluginTranscriptionSegment] = []
        var first = 0
        while first < segments.count {
            var last = first
            var newWords: [String] = []
            var index = first
            while index <= last {
                for change in changesBySegment[index] {
                    newWords += change.words
                    last = max(last, segmentOfWord[change.range.upperBound - 1])
                }
                index += 1
            }
            if last == first, newWords == segmentWords[first] {
                result.append(segments[first])
            } else {
                result.append(PluginTranscriptionSegment(
                    text: newWords.joined(separator: " "),
                    start: segments[first].start,
                    end: segments[last].end
                ))
            }
            first = last + 1
        }
        return result
    }

    /// The changes from `before` to `after`, one per original word that stays and one per
    /// changed run. Words added without replacing any join the change before them. A run with
    /// several joined terms ("Type Whisper Crisp ASR" -> "TypeWhisper CrispASR") splits into one
    /// change per term where the letters line up.
    private static func changes(from before: [String], to after: [String]) -> [Change]? {
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in after.difference(from: before) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        var changes: [Change] = []
        var leading: [String] = []
        var i = 0
        var j = 0
        while i < before.count || j < after.count {
            if i < before.count, j < after.count, !removed.contains(i), !inserted.contains(j) {
                changes.append(Change(range: i..<(i + 1), words: [after[j]]))
                i += 1
                j += 1
                continue
            }
            let start = i
            var added: [String] = []
            while (i < before.count && removed.contains(i)) || (j < after.count && inserted.contains(j)) {
                while i < before.count, removed.contains(i) { i += 1 }
                while j < after.count, inserted.contains(j) { added.append(after[j]); j += 1 }
            }
            if start < i {
                changes += split(Change(range: start..<i, words: added), before: before)
            } else if added.isEmpty {
                return nil
            } else if let previous = changes.popLast() {
                changes.append(Change(range: previous.range, words: previous.words + added))
            } else {
                leading = added
            }
        }
        if !leading.isEmpty, let first = changes.first {
            changes[0] = Change(range: first.range, words: leading + first.words)
        }
        return changes
    }

    /// One change per new word, so each keeps its own time: a new word that spells the next
    /// original words joins them ("Type Whisper" -> "TypeWhisper"), and any other new word replaces
    /// one original word ("Zeuten" -> "Zeuthen"). The change itself when the words do not line up.
    private static func split(_ change: Change, before: [String]) -> [Change] {
        guard change.words.count > 1 else { return [change] }
        var parts: [Change] = []
        var index = change.range.lowerBound
        for word in change.words {
            guard index < change.range.upperBound else { return [change] }
            let target = CohereTermJoining.key(word)
            var spelled = ""
            var end = index
            while end < change.range.upperBound, spelled.count < target.count {
                spelled += CohereTermJoining.key(before[end])
                end += 1
            }
            if target.isEmpty || spelled != target {
                end = index + 1
            }
            parts.append(Change(range: index..<end, words: [word]))
            index = end
        }
        return index == change.range.upperBound ? parts : [change]
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}
