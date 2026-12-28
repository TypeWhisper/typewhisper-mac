import Foundation

enum PunctuationApplicationMode {
    case selectiveFallback
    case fullFallback
}

@MainActor
final class SpeechPunctuationService {
    private let rulesLoader: PunctuationRulesLoader
    private struct CompiledRule {
        let rule: PunctuationReplacementRule
        let regex: NSRegularExpression
        /// Private-use stand-in for rules with explicit spacing, swapped back after spacing is normalized.
        /// Keeps a dictated `"` or `#` attached without changing how transcribed `"` or `C#` are spaced.
        let placeholder: Character?
        /// What replaces the phrase, including a no-break space where the language wants one.
        let insertion: String
        let absorbsAdjacentMarks: Bool
    }
    private var compiledRules: [String: [CompiledRule]] = [:]
    // Engines such as Apple Speech emit "ですか ？": full-width punctuation never takes a leading space.
    private let spaceBeforeFullWidthPunctuationRegex = try! NSRegularExpression(
        pattern: #"(?<=\S)\h+(?=[、。，．？！：；）］｝」』】〉》])"#
    )

    init(rulesLoader: PunctuationRulesLoader = PunctuationRulesLoader()) {
        self.rulesLoader = rulesLoader
    }

    func normalize(
        text: String,
        language: String?,
        mode: PunctuationApplicationMode = .fullFallback
    ) -> String {
        guard !text.isEmpty,
              let languageCode = PunctuationLanguageNormalizer.normalize(language),
              let ruleSet = rulesLoader.ruleSet(for: language) else {
            return text
        }

        // A written email address is a value, not dictation: `anna@my-hashtag.com` keeps its
        // `hashtag`, while commands around the address still apply.
        return SpokenEmailAddressRewriter.preservingWrittenAddresses(in: text) { text in
            normalize(text: text, languageCode: languageCode, ruleSet: ruleSet, mode: mode)
        }
    }

    private func normalize(
        text: String,
        languageCode: String,
        ruleSet: PunctuationRuleSet,
        mode: PunctuationApplicationMode
    ) -> String {
        var result = text
        var preservedPhrases: [String] = []
        let spacedMarks = Set(ruleSet.spacedMarks ?? "")
        let absorbsAdjacentMarks = ruleSet.absorbsAdjacentMarks ?? false

        let rules: [CompiledRule]
        if let cached = compiledRules[languageCode] {
            rules = cached
        } else {
            rules = ruleSet.rules.sorted(by: { $0.phrase.count > $1.phrase.count }).enumerated().compactMap { index, rule in
                guard let regex = try? NSRegularExpression(
                    pattern: phrasePattern(for: rule, absorbsAdjacentMarks: absorbsAdjacentMarks),
                    options: [.caseInsensitive]
                ) else { return nil }
                let placeholder = rule.spacing.flatMap { _ in
                    Unicode.Scalar(Self.placeholderBase + UInt32(index)).map(Character.init)
                }
                let mark = rule.replacement.count == 1 ? rule.replacement.first : nil
                let leadingSpace = if let mark, spacedMarks.contains(mark) {
                    "\u{A0}"
                } else if absorbsAdjacentMarks, isOpening(rule) {
                    // The match can include the space after an absorbed comma; doubles collapse later.
                    " "
                } else {
                    ""
                }
                return CompiledRule(
                    rule: rule,
                    regex: regex,
                    placeholder: placeholder,
                    insertion: leadingSpace + (placeholder.map(String.init) ?? rule.replacement),
                    absorbsAdjacentMarks: absorbsAdjacentMarks
                )
            }
            compiledRules[languageCode] = rules
        }

        for compiled in rules {
            result = replaceWholePhrase(compiled, in: result, preservedPhrases: &preservedPhrases)
        }
        result = Self.unmasking(preservedPhrases, in: result)
        let replacementApplied = result != text

        switch mode {
        case .selectiveFallback where !replacementApplied:
            return text
        default:
            var placeholderBehaviors: [Character: TokenBehavior] = [:]
            for compiled in rules {
                guard let placeholder = compiled.placeholder, let spacing = compiled.rule.spacing else { continue }
                placeholderBehaviors[placeholder] = spacing == .opening ? .opening : .closing
            }
            var spaced = normalizeSpacing(
                in: result,
                placeholderBehaviors: placeholderBehaviors,
                spacedMarks: spacedMarks
            )
            for compiled in rules {
                guard let placeholder = compiled.placeholder else { continue }
                spaced = spaced.replacingOccurrences(of: String(placeholder), with: compiled.rule.replacement)
            }
            return spaced
        }
    }

    // Start of Supplementary Private Use Area-A; speech engines never emit these scalars.
    private static let placeholderBase: UInt32 = 0xF0000

    private static let preservedPhraseMaskBase = placeholderBase + 0x1000

    /// Hides a phrase an exception kept from the shorter rules, so `point` does not match inside a
    /// kept "point-virgule".
    private static func preservedPhraseMask(_ index: Int) -> String? {
        Unicode.Scalar(preservedPhraseMaskBase + UInt32(index)).map { String(Character($0)) }
    }

    /// The kept phrase that `character` hides, if it is a mask.
    private static func preservedPhrase(maskedBy character: Character, in preservedPhrases: [String]) -> String? {
        let scalars = character.unicodeScalars
        guard let scalar = scalars.first, scalars.count == 1, scalar.value >= preservedPhraseMaskBase else { return nil }
        let index = Int(scalar.value - preservedPhraseMaskBase)
        return index < preservedPhrases.count ? preservedPhrases[index] : nil
    }

    private static func unmasking(_ preservedPhrases: [String], in text: String) -> String {
        preservedPhrases.enumerated().reduce(text) { result, preserved in
            guard let mask = preservedPhraseMask(preserved.offset) else { return result }
            return result.replacingOccurrences(of: mask, with: preserved.element)
        }
    }

    func removeSpacesBeforeFullWidthPunctuation(in text: String) -> String {
        spaceBeforeFullWidthPunctuationRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: ""
        )
    }

    private func replaceWholePhrase(
        _ compiled: CompiledRule,
        in text: String,
        preservedPhrases: inout [String]
    ) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let matches = compiled.regex.matches(in: text, options: [], range: range)
        guard !matches.isEmpty else {
            return text
        }

        // A single word has no shorter rule inside it and stays visible as context for its neighbors.
        let masksPreservedPhrase = compiled.rule.phrase.contains { !$0.isLetter }
        var result = text
        var replaced = false
        for match in matches.reversed() {
            if let exceptions = compiled.rule.exceptions,
               let phraseRange = Range(match.range(at: 1), in: text),
               isOrdinaryWord(
                   at: phraseRange,
                   in: text,
                   exceptions: exceptions,
                   preservedPhrases: preservedPhrases
               ) {
                if masksPreservedPhrase,
                   let mask = Self.preservedPhraseMask(preservedPhrases.count),
                   let resultRange = Range(match.range(at: 1), in: result) {
                    preservedPhrases.append(String(text[phraseRange]))
                    result.replaceSubrange(resultRange, with: mask)
                }
                continue
            }
            guard let originalMatchRange = Range(match.range, in: text) else { continue }
            guard let matchRange = Range(match.range, in: result) else { continue }
            let effectiveReplacement: String

            // A rule that absorbs adjacent marks has already taken the duplicate into its match.
            if !compiled.absorbsAdjacentMarks, shouldSuppressDuplicateReplacement(
                in: text,
                range: originalMatchRange,
                replacement: compiled.rule.replacement,
                category: compiled.rule.category
            ) {
                effectiveReplacement = ""
            } else {
                effectiveReplacement = compiled.insertion
            }

            result.replaceSubrange(matchRange, with: effectiveReplacement)
            replaced = true
        }

        return replaced ? result.trimmingCharacters(in: .whitespacesAndNewlines) : result
    }

    /// Whether the words around the phrase show that it was meant as a word, as in "un point".
    private func isOrdinaryWord(
        at range: Range<String.Index>,
        in text: String,
        exceptions: PunctuationRuleExceptions,
        preservedPhrases: [String]
    ) -> Bool {
        // Kept phrases still count as context: "deux" in "trois virgule deux points de pourcentage".
        // Read lazily: only the nearest words count, and this runs for every match in the text.
        let charactersBefore = text[..<range.lowerBound].lazy.reversed().flatMap { character in
            Self.preservedPhrase(maskedBy: character, in: preservedPhrases).map { Array($0.reversed()) } ?? [character]
        }
        let charactersAfter = text[range.upperBound...].lazy.flatMap { character in
            Self.preservedPhrase(maskedBy: character, in: preservedPhrases).map { Array($0) } ?? [character]
        }
        let preceding = adjacentWords(in: charactersBefore, joiningElisions: true)
            .map { String($0.reversed()) }
        let following = adjacentWords(in: charactersAfter, joiningElisions: false)

        func matches(_ entries: [String]?, _ words: [String]) -> Bool {
            (entries ?? []).contains { entry in
                let entryWords = entry.split(separator: " ").map(String.init)
                return words.starts(with: entryWords)
            }
        }
        // Preceding words are collected from the phrase backwards.
        let precedingEntries = exceptions.after?.map { $0.split(separator: " ").reversed().joined(separator: " ") }
        if matches(precedingEntries, preceding) || matches(exceptions.before, following) {
            return true
        }

        if let numberWords = exceptions.betweenNumbers,
           let previous = preceding.first,
           let next = following.first,
           [previous, next].allSatisfy({ word in numberWords.contains(word) || word.allSatisfy(\.isNumber) }) {
            return true
        }

        if exceptions.atClauseStart == true, !following.isEmpty {
            let previous = previousNonWhitespaceCharacter(in: text, before: range.lowerBound)
            return previous.map { ",.;:!?".contains($0) } ?? true
        }
        return false
    }

    /// Up to three lowercased words with only spaces, hyphens or apostrophes between them.
    /// `joiningElisions` keeps "d'un" as one word instead of "d" and "un".
    private func adjacentWords(
        in characters: some Sequence<Character>,
        joiningElisions: Bool
    ) -> [String] {
        var words: [String] = []
        var word = ""
        for character in characters {
            if character.isLetter || character.isNumber {
                word.append(character)
            } else if joiningElisions, "'’".contains(character), !word.isEmpty {
                word.append("'")
            } else if character.isNewline || !(character.isWhitespace || "-\u{2011}'’".contains(character)) {
                break
            } else if !word.isEmpty {
                words.append(word.lowercased())
                word = ""
                if words.count == 3 { return words }
            }
        }
        if !word.isEmpty { words.append(word.lowercased()) }
        return words
    }

    private func isOpening(_ rule: PunctuationReplacementRule) -> Bool {
        rule.spacing == .opening || ["(", "[", "{"].contains(rule.replacement)
    }

    /// Group 1 is the phrase itself, without the marks it absorbs.
    private func phrasePattern(for rule: PunctuationReplacementRule, absorbsAdjacentMarks: Bool) -> String {
        let phrase = "(\(wholePhrasePattern(for: rule.phrase)))"
        guard absorbsAdjacentMarks else { return phrase }

        // Engines put a comma or period where the speaker paused around the command.
        let before: String
        let after: String
        if rule.category == .punctuation {
            let mark = NSRegularExpression.escapedPattern(for: rule.replacement)
            // A period before a dictated comma can belong to an abbreviation ("etc.").
            before = rule.replacement == "," ? "," : "[,.\(mark)]"
            after = "[,.\(mark)]"
        } else {
            before = ","
            after = isOpening(rule) ? "," : "(?!)"
        }
        return #"(?:(?<!\.)\#(before)\h*)?\#(phrase)(?:\h*\#(after)(?![.\p{N}]))?"#
    }

    private func wholePhrasePattern(for phrase: String) -> String {
        let escapedWords = phrase
            .split(whereSeparator: \.isWhitespace)
            .map {
                NSRegularExpression.escapedPattern(for: String($0))
                    .replacingOccurrences(of: "'", with: "['’]")
            }
            .joined(separator: #"\s+"#)
        // A phrase glued to "#" or "@" is a tag or handle ("#hashtag", "@period"), not a dictated symbol.
        return #"(?<![\p{L}\p{N}#@])\#(escapedWords)(?![\p{L}\p{N}])"#
    }

    private func normalizeSpacing(
        in text: String,
        placeholderBehaviors: [Character: TokenBehavior],
        spacedMarks: Set<Character>
    ) -> String {
        let openingTokens = CharacterSet(charactersIn: "([{")
        let closingTokens = CharacterSet(charactersIn: ")]}")
        let inlineTokens = CharacterSet(charactersIn: ",.:;?!")
        let unspacedTokens = CharacterSet(charactersIn: "、。？！：；（）［］｛｝「」『』【】〈〉《》")
        let unspacedOpeningTokens = CharacterSet(charactersIn: "（［｛「『【〈《")

        var result = ""
        var index = text.startIndex
        var nextNonWhitespaceIndex = text.startIndex
        var lineBreaksInRun = 0

        while index < text.endIndex {
            let character = text[index]

            if character.isWhitespace {
                let nextIndex = text.index(after: index)
                let nextCharacter = nextIndex < text.endIndex ? text[nextIndex] : nil
                // Scan each whitespace run once, even when preserving the existing
                // per-character spacing rules for punctuation and mixed scripts.
                if nextNonWhitespaceIndex <= index {
                    nextNonWhitespaceIndex = index
                    lineBreaksInRun = 0
                    while nextNonWhitespaceIndex < text.endIndex && text[nextNonWhitespaceIndex].isWhitespace {
                        if text[nextNonWhitespaceIndex].isNewline { lineBreaksInRun += 1 }
                        nextNonWhitespaceIndex = text.index(after: nextNonWhitespaceIndex)
                    }
                }
                let followingNonWhitespace = nextNonWhitespaceIndex < text.endIndex ? text[nextNonWhitespaceIndex] : nil

                // Paragraphs and list items the engine wrote stay on their own lines, unless a mark
                // attaches across the break: "hello\n?" becomes "hello?".
                if lineBreaksInRun > 0,
                   let previous = result.last,
                   let followingNonWhitespace,
                   behavior(for: previous, opening: openingTokens, closing: closingTokens, inline: inlineTokens, placeholders: placeholderBehaviors) != .opening,
                   !isMember(previous, of: unspacedOpeningTokens),
                   !spacedMarks.contains(followingNonWhitespace),
                   !isMember(followingNonWhitespace, of: unspacedTokens) || isMember(followingNonWhitespace, of: unspacedOpeningTokens),
                   [nil, .opening].contains(behavior(for: followingNonWhitespace, opening: openingTokens, closing: closingTokens, inline: inlineTokens, placeholders: placeholderBehaviors)) {
                    result.append(lineBreaksInRun == 1 ? "\n" : "\n\n")
                    index = nextNonWhitespaceIndex
                    continue
                }

                if let previous = result.last,
                   behavior(for: previous, opening: openingTokens, closing: closingTokens, inline: inlineTokens, placeholders: placeholderBehaviors) == .opening {
                    index = nextIndex
                    continue
                }

                if let followingNonWhitespace, spacedMarks.contains(followingNonWhitespace) {
                    let run = text[index..<nextNonWhitespaceIndex]
                    if let previous = result.last, !previous.isWhitespace, !spacedMarks.contains(previous) {
                        result.append(run.last { $0 == "\u{A0}" || $0 == "\u{202F}" } ?? " ")
                    }
                    index = nextNonWhitespaceIndex
                    continue
                }

                if let previous = result.last,
                   isMember(previous, of: unspacedTokens),
                   shouldRemoveSpaceAfterUnspacedToken(
                    previous,
                    next: followingNonWhitespace,
                    openingTokens: unspacedOpeningTokens
                   ) {
                    index = nextIndex
                    continue
                }

                if let followingNonWhitespace,
                   isMember(followingNonWhitespace, of: unspacedTokens) {
                    index = nextIndex
                    continue
                }

                if let nextCharacter,
                   let nextBehavior = behavior(for: nextCharacter, opening: openingTokens, closing: closingTokens, inline: inlineTokens, placeholders: placeholderBehaviors) {
                    if nextBehavior == .opening, !result.isEmpty, !result.last!.isWhitespace {
                        result.append(" ")
                    }
                    index = nextIndex
                    continue
                }

                if !result.isEmpty, !result.last!.isWhitespace {
                    result.append(" ")
                }
                index = nextIndex
                continue
            }

            if let behavior = behavior(for: character, opening: openingTokens, closing: closingTokens, inline: inlineTokens, placeholders: placeholderBehaviors) {
                if (behavior == .closing || behavior == .inline) && !spacedMarks.contains(character) {
                    while result.last == " " {
                        result.removeLast()
                    }
                }

                result.append(character)
                index = text.index(after: index)
                continue
            }

            result.append(character)
            index = text.index(after: index)
        }

        return result
    }

    private func isMember(_ character: Character, of characterSet: CharacterSet) -> Bool {
        character.unicodeScalars.allSatisfy { characterSet.contains($0) }
    }

    private func shouldRemoveSpaceAfterUnspacedToken(
        _ previous: Character,
        next: Character?,
        openingTokens: CharacterSet
    ) -> Bool {
        if isMember(previous, of: openingTokens) {
            return true
        }

        guard let next else {
            return true
        }

        return isUnspacedScript(next)
    }

    private func isUnspacedScript(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, // Hiragana and Katakana
                 0x3400...0x9FFF, // CJK ideographs
                 0x20000...0x2A6DF, // CJK extension B
                 0x2A700...0x2B73F, // CJK extension C
                 0x2B740...0x2B81F, // CJK extension D
                 0x2B820...0x2CEAF, // CJK extension E-F
                 0x2CEB0...0x2EBEF, // CJK extension F-I
                 0x30000...0x323AF, // CJK extension G-H
                 0xF900...0xFAFF, // CJK compatibility ideographs
                 0xFF00...0xFFEF: // Halfwidth and fullwidth forms
                return true
            default:
                return false
            }
        }
    }

    private func shouldSuppressDuplicateReplacement(
        in text: String,
        range: Range<String.Index>,
        replacement: String,
        category: PunctuationRuleCategory
    ) -> Bool {
        guard category == .punctuation,
              replacement.count == 1,
              let replacementCharacter = replacement.first else {
            return false
        }

        return isDuplicatePunctuation(
            previousNonWhitespaceCharacter(in: text, before: range.lowerBound),
            replacement: replacementCharacter
        ) || isDuplicatePunctuation(
            nextNonWhitespaceCharacter(in: text, after: range.upperBound),
            replacement: replacementCharacter
        )
    }

    private func isDuplicatePunctuation(_ candidate: Character?, replacement: Character) -> Bool {
        guard let candidate else { return false }
        return canonicalPunctuationCharacter(candidate) == canonicalPunctuationCharacter(replacement)
    }

    private func canonicalPunctuationCharacter(_ character: Character) -> Character {
        switch character {
        case "。": "."
        case "、": ","
        case "？": "?"
        case "！": "!"
        case "：": ":"
        case "；": ";"
        default: character
        }
    }

    private func previousNonWhitespaceCharacter(
        in text: String,
        before index: String.Index
    ) -> Character? {
        var current = index
        while current > text.startIndex {
            let previous = text.index(before: current)
            let character = text[previous]
            if !character.isWhitespace {
                return character
            }
            current = previous
        }
        return nil
    }

    private func nextNonWhitespaceCharacter(
        in text: String,
        after index: String.Index
    ) -> Character? {
        var current = index
        while current < text.endIndex {
            let character = text[current]
            if !character.isWhitespace {
                return character
            }
            current = text.index(after: current)
        }
        return nil
    }

    private enum TokenBehavior {
        case opening
        case closing
        case inline
    }

    private func behavior(
        for character: Character,
        opening: CharacterSet,
        closing: CharacterSet,
        inline: CharacterSet,
        placeholders: [Character: TokenBehavior]
    ) -> TokenBehavior? {
        if let placeholderBehavior = placeholders[character] {
            return placeholderBehavior
        }
        guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else {
            return nil
        }
        if opening.contains(scalar) { return .opening }
        if closing.contains(scalar) { return .closing }
        if inline.contains(scalar) { return .inline }
        return nil
    }
}
