import Foundation

/// The dictionary terms of one transcription. The engine prefers them while it listens but may
/// write them like other words, so their own spelling is put back afterwards.
struct TinyASRTerms: Sendable {
    let texts: [String]
    /// Terms with capitals inside, such as TypeWhisper, by their letters. A term like Notion or
    /// IT stays as the engine wrote it, since it may be the ordinary word.
    private let spellings: [String: String]
    /// Terms of several words, the longest first.
    private let phrases: [[String]]

    init(_ texts: [String]) {
        self.texts = texts
        phrases = texts.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            .filter { $0.count > 1 }
            .sorted { $0.count > $1.count }
        spellings = texts.filter(Self.hasOwnSpelling).reduce(into: [:]) { $0[Self.key($1)] = $1 }
    }

    /// Changes only the case of a term and a space inside it ("Type Whisper").
    func applySpelling(to words: [RecognizedWord]) -> [RecognizedWord] {
        guard !spellings.isEmpty || !phrases.isEmpty else { return words }
        let words = applyPhrases(to: words)
        var result: [RecognizedWord] = []
        for word in words {
            if let previous = result.last, !word.joinsPrevious, let joined = joined(previous, word) {
                result[result.count - 1] = joined
            } else {
                result.append(RecognizedWord(
                    text: spelled(word.text), start: word.start, end: word.end, joinsPrevious: word.joinsPrevious
                ))
            }
        }
        return result
    }

    /// "home assistant" becomes "Home Assistant". A capital the engine wrote first stays: it may
    /// start the sentence.
    private func applyPhrases(to words: [RecognizedWord]) -> [RecognizedWord] {
        var words = words
        for phrase in phrases where phrase.count <= words.count {
            var start = 0
            while start + phrase.count <= words.count {
                guard let texts = spelled(phrase, words[start..<start + phrase.count]) else {
                    start += 1
                    continue
                }
                for (offset, text) in texts.enumerated() {
                    let word = words[start + offset]
                    words[start + offset] = RecognizedWord(
                        text: text, start: word.start, end: word.end, joinsPrevious: word.joinsPrevious
                    )
                }
                start += phrase.count
            }
        }
        return words
    }

    private func spelled(_ phrase: [String], _ words: ArraySlice<RecognizedWord>) -> [String]? {
        var result: [String] = []
        for (part, word) in zip(phrase, words) {
            guard let range = word.text.range(of: part, options: .caseInsensitive) else { return nil }
            let before = word.text[..<range.lowerBound], after = word.text[range.upperBound...]
            // Punctuation only around the whole term.
            guard !before.contains(where: { $0.isLetter || $0.isNumber }), !after.contains(where: { $0.isLetter || $0.isNumber }),
                  before.isEmpty || result.isEmpty, after.isEmpty || result.count == phrase.count - 1 else { return nil }
            let keepsCapital = result.isEmpty && word.text[range].first?.isUppercase == true
            result.append(before + (keepsCapital ? part.prefix(1).uppercased() + part.dropFirst() : part) + after)
        }
        return result
    }

    /// Two words that are one term split at one of its capitals.
    private func joined(_ first: RecognizedWord, _ second: RecognizedWord) -> RecognizedWord? {
        guard first.text.last?.isLetter == true, second.text.first?.isLetter == true else { return nil }
        let head = String(first.text.reversed().prefix { $0.isLetter }.reversed())
        let tail = second.text.prefix { $0.isLetter }
        guard let term = spellings[Self.key(head + tail)], !term.contains(" "),
              term.dropFirst(head.count).first?.isUppercase == true else { return nil }
        return RecognizedWord(
            text: first.text.dropLast(head.count) + term + second.text.dropFirst(tail.count),
            start: first.start, end: second.end, joinsPrevious: first.joinsPrevious
        )
    }

    /// The term may stand in a compound ("Typewhisper-App") or have a genitive s.
    private func spelled(_ word: String) -> String {
        word.split(separator: "-", omittingEmptySubsequences: false).map { part in
            let start = part.firstIndex { $0.isLetter || $0.isNumber } ?? part.startIndex
            let end = part.lastIndex { $0.isLetter || $0.isNumber }.map(part.index(after:)) ?? part.startIndex
            guard start < end else { return String(part) }
            let core = part[start..<end]
            if let term = spellings[Self.key(core)] { return part[..<start] + term + part[end...] }
            if core.last == "s", let term = spellings[Self.key(core.dropLast())] {
                return part[..<start] + term + "s" + part[end...]
            }
            return String(part)
        }.joined(separator: "-")
    }

    private static func key(_ text: some StringProtocol) -> String { text.lowercased() }

    private static func hasOwnSpelling(_ term: String) -> Bool {
        guard !term.contains(where: { $0.isWhitespace || $0 == "-" }), term.contains(where: \.isLowercase) else { return false }
        return term.dropFirst().contains(where: \.isUppercase)
    }
}
