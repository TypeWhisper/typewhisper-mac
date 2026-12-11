import AppKit
import FluidAudio
import Foundation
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

    static func makeRescorer(
        spotter: CtcKeywordSpotter,
        vocabulary: CustomVocabularyContext,
        ctcModelDirectory: URL
    ) async throws -> VocabularyRescorer {
        try await VocabularyRescorer.create(
            spotter: spotter,
            vocabulary: vocabulary,
            // Acoustic-only rescue can inject unrelated short dictionary words.
            config: VocabularyRescorer.Config(spotterRescueEnabled: false),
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
/// copy because plugins share no code beyond the SDK.
enum CohereVocabularyGuard {
    /// Keeps each change between `original` and `rescored` that `accepts` allows, and the
    /// original text, line breaks included, everywhere else.
    static func filter(original: String, rescored: String, isKnownWord: (String) -> Bool) -> String {
        guard original != rescored else { return original }
        let originalWords = original.split(whereSeparator: \.isWhitespace)
        let before = originalWords.map(String.init)
        let after = rescored.split(whereSeparator: \.isWhitespace).map(String.init)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in after.difference(from: before) {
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
            if accepts(replaced: replaced, replacement: replacement, isKnownWord: isKnownWord) {
                output += original[copiedUpTo..<originalWords[start].startIndex]
                output += carryingDelimiters(from: replaced, to: replacement).joined(separator: " ")
                copiedUpTo = originalWords[i - 1].endIndex
            }
        }
        guard copiedUpTo > original.startIndex else { return original }
        return output + original[copiedUpTo...]
    }

    /// A change is kept when it only joins, recases or adds symbols to words ("type whisper" ->
    /// "TypeWhisper", "C" -> "C++"), or when it rewrites at least one unknown word and every known
    /// word it removes is spelled inside the term ("PostGur SQL" -> "PostgreSQL", but not
    /// "Tasmine sent" -> "Tasmeen").
    static func accepts(replaced: [String], replacement: [String], isKnownWord: (String) -> Bool) -> Bool {
        guard !replaced.isEmpty, !replacement.isEmpty else { return false }
        if joiningKey(replaced) == joiningKey(replacement) {
            let kept = edgeSymbols(replacement)
            return edgeSymbols(replaced).allSatisfy { kept[$0.key, default: 0] >= $0.value }
        }
        let term = letters(replacement.joined())
        let known = replaced.map { word in
            let word = bare(word)
            return !word.contains(where: \.isLetter) || isKnownWord(word)
        }
        return known.contains(false) && zip(replaced, known).allSatisfy { word, isKnown in
            !isKnown || term.contains(letters(word))
        }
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

    /// The dictation language, or the user's languages when it is detected, plus English,
    /// which users mix into every language.
    @MainActor
    static func spellCheckLanguages(for language: String?) -> [String] {
        let available = NSSpellChecker.shared.availableLanguages
        let requested = (language.map { [$0] } ?? Locale.preferredLanguages) + ["en"]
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

/// Carries the changes that the rescoring and the joining made to a transcript into its timed
/// segments.
enum CohereSegmentCorrections {
    /// `segments` with the words that changed between `original` and `corrected`, or nil when
    /// the segments' words do not spell `original`. A change that spans two segments goes to
    /// the first one; a segment left without words is dropped and the one before it ends where
    /// it ended.
    static func apply(
        from original: String,
        to corrected: String,
        in segments: [PluginTranscriptionSegment]
    ) -> [PluginTranscriptionSegment]? {
        guard original != corrected else { return segments }
        let before = words(original)
        let segmentWords = segments.map { words($0.text) }
        guard !before.isEmpty, Array(segmentWords.joined()) == before,
              let replacements = replacements(from: before, to: words(corrected)) else { return nil }

        var result: [PluginTranscriptionSegment] = []
        var index = 0
        for (segment, wordsInSegment) in zip(segments, segmentWords) {
            let range = index..<(index + wordsInSegment.count)
            index = range.upperBound
            let newWords = Array(replacements[range].joined())
            if newWords == wordsInSegment {
                result.append(segment)
            } else if newWords.isEmpty {
                if let previous = result.popLast() {
                    result.append(PluginTranscriptionSegment(
                        text: previous.text,
                        start: previous.start,
                        end: max(previous.end, segment.end)
                    ))
                }
            } else {
                result.append(PluginTranscriptionSegment(
                    text: newWords.joined(separator: " "),
                    start: segment.start,
                    end: segment.end
                ))
            }
        }
        return result
    }

    /// For each word of `before`, the words of `after` that take its place: an unchanged word
    /// keeps itself, the first word of a changed run takes the whole new run and the others
    /// take nothing. Words added without replacing any follow the word before them.
    private static func replacements(from before: [String], to after: [String]) -> [[String]]? {
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in after.difference(from: before) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        var result = Array(repeating: [String](), count: before.count)
        var leading: [String] = []
        var i = 0
        var j = 0
        while i < before.count || j < after.count {
            if i < before.count, j < after.count, !removed.contains(i), !inserted.contains(j) {
                result[i] = [after[j]]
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
                result[start] = added
            } else if added.isEmpty {
                return nil
            } else if start > 0 {
                result[start - 1] += added
            } else {
                leading = added
            }
        }
        result[0] = leading + result[0]
        return result
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}
