import Foundation

/// Joins Dictionary terms that Cohere Transcribe wrote as separate words:
/// "Type Whisper" becomes "TypeWhisper" and "Crisp ASR" becomes "CrispASR"
/// when the Dictionary holds that spelling. Cohere Transcribe 2 hears such
/// names right but puts a space where the name has none. Neither the
/// decoder bias nor CTC rescoring can fix that, because both spellings
/// sound the same.
///
/// Only terms whose spelling shows they are built from parts take part: a
/// capital letter after the first character (TypeWhisper, CrispASR) or
/// letters next to digits (GPT4o). A term like "Everyday" never joins
/// "every day". The words have to split the term where it changes case or
/// between letters and digits, and each of several words needs at least two
/// characters, so "I phone" does not turn into "iPhone". Terms that start
/// or end with punctuation (".NET") are left out, and inside a word only
/// hyphens and the term's own punctuation may stand between its parts.
///
/// A single word only takes the term's spelling when it is written in
/// capitals ("EGFR" becomes "eGFR") or the spell checker does not know it
/// ("Typewhisper" becomes "TypeWhisper"), so "mit" stays "mit" with "MIT"
/// in the Dictionary.
enum CohereTermJoining {
    /// Most words one term may be split into.
    static let maximumParts = 4

    private struct Term {
        let text: String
        /// Offsets in `key` where a part may start.
        let boundaries: Set<Int>
    }

    private struct Word {
        var prefix: Substring
        var core: Substring
        var suffix: Substring
        /// The text between this word and the next one.
        var separator: Substring
    }

    /// The transcript with split terms joined; unchanged when no term
    /// qualifies.
    static func join(_ text: String, terms: [String], isKnownWord: (String) -> Bool) -> String {
        let candidates = joinableTerms(terms)
        guard !candidates.isEmpty else { return text }
        var words = split(text)
        guard !words.isEmpty else { return text }
        var index = 0
        while index < words.count {
            if let match = longestMatch(at: index, in: words, terms: candidates, isKnownWord: isKnownWord) {
                let last = words[index + match.count - 1]
                words[index] = Word(
                    prefix: words[index].prefix,
                    core: Substring(match.term),
                    suffix: Substring(match.possessive) + last.suffix,
                    separator: last.separator
                )
                words.removeSubrange((index + 1)..<(index + match.count))
            }
            index += 1
        }
        return words.map { "\($0.prefix)\($0.core)\($0.suffix)\($0.separator)" }.joined()
    }

    /// Terms with a qualifying spelling, by their lowercased letters and
    /// digits. Two terms with the same letters cancel each other out.
    private static func joinableTerms(_ terms: [String]) -> [String: Term] {
        var result: [String: Term] = [:]
        var ambiguous = Set<String>()
        for raw in terms {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.contains(where: \.isWhitespace),
                  let first = text.first, isLetterOrNumber(first),
                  let last = text.last, isLetterOrNumber(last),
                  let term = term(text) else { continue }
            let key = Self.key(text)
            guard key.count >= 3, !ambiguous.contains(key) else { continue }
            if let existing = result[key], existing.text != text {
                result[key] = nil
                ambiguous.insert(key)
                continue
            }
            result[key] = term
        }
        return result
    }

    private static func term(_ text: String) -> Term? {
        let characters = Array(text).filter { $0.isLetter || $0.isNumber }
        guard characters.count >= 2 else { return nil }
        // Offsets count the folded key, where "ß" takes two characters ("ss").
        var boundaries = Set<Int>()
        var offset = key(String(characters[0])).count
        for index in 1..<characters.count {
            let previous = characters[index - 1]
            let current = characters[index]
            if current.isUppercase || current.isNumber != previous.isNumber {
                boundaries.insert(offset)
            }
            offset += key(String(current)).count
        }
        let hasInnerCapital = characters.dropFirst().contains(where: \.isUppercase)
        let mixesDigits = characters.contains(where: \.isNumber)
            && characters.contains(where: \.isLetter)
        guard hasInnerCapital || mixesDigits else { return nil }
        return Term(text: text, boundaries: boundaries)
    }

    private static func longestMatch(
        at start: Int,
        in words: [Word],
        terms: [String: Term],
        isKnownWord: (String) -> Bool
    ) -> (term: String, count: Int, possessive: String)? {
        let first = words[start]
        guard !first.core.isEmpty else { return nil }
        for count in stride(from: min(maximumParts, words.count - start), through: 1, by: -1) {
            let span = words[start..<(start + count)]
            guard spanIsClean(span) else { continue }
            let last = span.last!
            for possessive in possessiveForms(of: last.core) {
                var cores = span.map(\.core)
                cores[cores.count - 1] = last.core.dropLast(possessive.count)
                let keys = cores.map { key(String($0)) }
                guard !keys.contains(where: \.isEmpty) else { continue }
                if count > 1, keys.contains(where: { $0.count < 2 }) { continue }
                guard let term = terms[keys.joined()] else { continue }
                var offset = 0
                var alignsWithTerm = true
                for key in keys.dropLast() {
                    offset += key.count
                    if !term.boundaries.contains(offset) { alignsWithTerm = false }
                }
                guard alignsWithTerm,
                      cores.allSatisfy({ marksAreAllowed(in: $0, term: term.text) })
                else { continue }
                let written = cores.map(String.init).joined(separator: " ")
                guard written != term.text else { continue }
                if count == 1, !cores[0].contains(where: hyphens.contains),
                   cores[0].contains(where: \.isLowercase), isKnownWord(written) { continue }
                return (term.text, count, possessive)
            }
        }
        return nil
    }

    /// The span's words follow each other with single spaces and carry
    /// punctuation only in front of the first word and after the last one.
    private static func spanIsClean(_ span: ArraySlice<Word>) -> Bool {
        for (position, word) in span.enumerated() {
            if word.core.isEmpty { return false }
            if position > 0, !word.prefix.isEmpty { return false }
            if position < span.count - 1 {
                if !word.suffix.isEmpty || word.separator != " " { return false }
            }
        }
        return true
    }

    /// Whether the characters between the letters and digits of a word are
    /// hyphens or punctuation the term itself contains: "Type-Whisper" and
    /// "Asp.net" may become a term, "Type,Whisper" stays.
    private static func marksAreAllowed(in core: Substring, term: String) -> Bool {
        core.allSatisfy { character in
            isLetterOrNumber(character)
                || hyphens.contains(character)
                || term.contains(character)
        }
    }

    private static let hyphens: Set<Character> = ["-", "\u{2010}", "\u{2011}"]

    private static func isLetterOrNumber(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    /// The endings a last word may carry after the term: none, or a
    /// possessive "'s".
    private static func possessiveForms(of core: Substring) -> [String] {
        var forms = [""]
        for ending in ["'s", "\u{2019}s"] where core.count > ending.count && core.hasSuffix(ending) {
            forms.append(ending)
        }
        return forms
    }

    /// Lowercased letters and digits without diacritics.
    static func key(_ text: String) -> String {
        String(
            text.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .filter { $0.isLetter || $0.isNumber }
        )
    }

    /// Words with the punctuation around them and the whitespace after them.
    /// Whitespace at the start becomes a word without letters.
    private static func split(_ text: String) -> [Word] {
        var words: [Word] = []
        var index = text.startIndex
        while index < text.endIndex {
            let tokenEnd = text[index...].firstIndex(where: \.isWhitespace) ?? text.endIndex
            let separatorEnd = text[tokenEnd...].firstIndex(where: { !$0.isWhitespace }) ?? text.endIndex
            let token = text[index..<tokenEnd]
            let coreStart = token.firstIndex(where: { $0.isLetter || $0.isNumber }) ?? token.endIndex
            let coreEnd = token[coreStart...].lastIndex(where: { $0.isLetter || $0.isNumber })
                .map { token.index(after: $0) } ?? coreStart
            words.append(Word(
                prefix: token[token.startIndex..<coreStart],
                core: token[coreStart..<coreEnd],
                suffix: token[coreEnd..<token.endIndex],
                separator: text[tokenEnd..<separatorEnd]
            ))
            index = separatorEnd
        }
        return words
    }
}
