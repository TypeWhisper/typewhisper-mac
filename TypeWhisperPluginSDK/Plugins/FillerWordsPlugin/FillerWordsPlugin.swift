import Foundation
import NaturalLanguage
import SwiftUI
import TypeWhisperPluginSDK

@objc(FillerWordsPlugin)
final class FillerWordsPlugin: NSObject, PostProcessorPlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.filler-words"
    static let pluginName = "Filler Words"

    let processorName = "Filler Words"
    let priority = 250

    private var settingsStore: FillerWordsSettingsStore?

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        settingsStore = FillerWordsSettingsStore(host: host)
    }

    func deactivate() {
        settingsStore = nil
    }

    var settingsView: AnyView? {
        guard let settingsStore else { return nil }
        return AnyView(FillerWordsSettingsView(store: settingsStore))
    }

    @MainActor
    func process(text: String, context: PostProcessingContext) async throws -> String {
        let result = Self.removeFillerWords(
            from: text,
            words: settingsStore?.words ?? Self.defaultFillerWords,
            language: context.language
        )
        guard settingsStore?.collapseStutters ?? true else { return result }
        return Self.collapseStutters(in: result, language: context.language)
    }

    static func removeFillerWords(from text: String, language: String? = nil) -> String {
        removeFillerWords(from: text, words: defaultFillerWords, language: language)
    }

    static func removeFillerWords(from text: String, words: [String], language: String? = nil) -> String {
        guard !text.isEmpty else { return text }

        let normalizedWords = normalizedWords(from: words)
        guard !normalizedWords.isEmpty else { return text }

        // Language recognition only runs when a language-bound filler is in
        // the text; otherwise there is nothing for it to decide.
        var languageSpans: [LanguageSpan] = []
        if normalizedWords.contains(where: { languageBoundFillerWords[$0] != nil }),
           text.range(of: languageBoundFillerPattern, options: .regularExpression) != nil {
            languageSpans = Self.languageSpans(of: text, configuredLanguage: language)
        }

        var result = removeLatinFillerWords(
            from: text,
            words: normalizedWords,
            language: language,
            languageSpans: languageSpans
        )
        result = removeJapaneseFillerWords(from: result, words: normalizedWords)

        return result
    }

    /// Fillers that are real words in other languages, such as German "um"
    /// ("at") or "eh" ("anyway") and Portuguese "um" ("a"). They are only
    /// removed when the text is known to be in the mapped language.
    static let languageBoundFillerWords: [String: String] = [
        "ah": "en",
        "eh": "en",
        "um": "en"
    ]

    private static let languageBoundFillerPattern = #"(?i)(?<![\p{L}\p{N}_])(?:"# + languageBoundFillerWords.keys
        .map(NSRegularExpression.escapedPattern(for:))
        .joined(separator: "|") + #")(?![\p{L}\p{N}_])"#

    /// Recognized languages below this confidence count as unknown, which
    /// keeps every language-bound filler in the text.
    private static let minimumLanguageConfidence = 0.85

    private struct LanguageSpan {
        let range: NSRange
        let language: String?
    }

    /// The base language code of each sentence that contains a
    /// language-bound filler. A configured dictation language covers the
    /// whole text. Otherwise a sentence takes its own confident recognition
    /// or the whole text's; if both are known and disagree, its language is
    /// unknown. So a German sentence in an English transcript keeps its "um",
    /// and so does an English-looking sentence in a German one.
    private static func languageSpans(of text: String, configuredLanguage: String?) -> [LanguageSpan] {
        if let configuredLanguage = baseLanguageCode(configuredLanguage) {
            return [LanguageSpan(range: NSRange(location: 0, length: (text as NSString).length), language: configuredLanguage)]
        }

        let textLanguage = recognizedLanguage(of: text)
        var spans: [LanguageSpan] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = String(text[range])
            guard sentence.range(of: languageBoundFillerPattern, options: .regularExpression) != nil else { return true }
            let sentenceLanguage = recognizedLanguage(of: sentence)
            let language: String? = switch (sentenceLanguage, textLanguage) {
            case let (own?, overall?) where own != overall: nil
            default: sentenceLanguage ?? textLanguage
            }
            spans.append(LanguageSpan(range: NSRange(range, in: text), language: language))
            return true
        }
        return spans
    }

    /// The base language code of `text` if the recognizer is confident.
    static func recognizedLanguage(of text: String) -> String? {
        // The ambiguous fillers themselves would skew the recognizer
        // ("Um, can you…" reads as Portuguese), so they are masked first.
        let maskedText = text.replacingOccurrences(of: languageBoundFillerPattern, with: "", options: .regularExpression)

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(maskedText)
        guard let hypothesis = recognizer.languageHypotheses(withMaximum: 1).first,
              hypothesis.value >= minimumLanguageConfidence else {
            return nil
        }
        return baseLanguageCode(hypothesis.key.rawValue)
    }

    private static func baseLanguageCode(_ code: String?) -> String? {
        guard let base = code?.split(whereSeparator: { $0 == "-" || $0 == "_" }).first else { return nil }
        let normalized = base.trimmingCharacters(in: .whitespaces).lowercased()
        return normalized.isEmpty || normalized == "auto" ? nil : normalized
    }

    /// Shortens a word repeated three or more times in a row to a single
    /// occurrence ("I I I think" -> "I think", "I'm I'm I'm" -> "I'm"). Two
    /// repetitions and punctuated repeats ("no, no, no") are kept as
    /// deliberate emphasis, and number words ("five five five zero") because
    /// each of them counts.
    static func collapseStutters(in text: String, language: String? = nil) -> String {
        // Zero-width joiners belong to words in Persian and Indic scripts. An
        // apostrophe only extends a word between letters (`I'm`); around the
        // repeats it is a quote mark (`'well well well'`).
        // Digits count when the word has a letter ("COVID-19", not "1 1 1").
        let letter = #"[\p{L}\p{M}\p{N}\x{200C}\x{200D}]"#
        // Hyphens include the typographic U+2010 and non-breaking U+2011.
        let wordCharacter = #"[\p{L}\p{M}\p{N}_\x{200C}\x{200D}\x{2010}\x{2011}-]"#
        let joiner = #"['’\x{2010}\x{2011}-]"#
        let word = #"(?=[\p{L}\p{M}\p{N}\x{200C}\x{200D}'’\x{2010}\x{2011}-]*\p{L})"# + letter + "+(?:" + joiner + letter + "+)*"
        let pattern = #"(?<!"# + wordCharacter + #"|"# + wordCharacter + #"['’])"# + word
            + #"(?!"# + wordCharacter + #"|['’]"# + wordCharacter + #")"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }

        // Repeats are compared with simple lowercasing rather than the
        // regex's full case folding, which would equate "Maße" and "Masse".
        // The configured language picks the mapping (Turkish "Işık" -> "ışık").
        let locale = language.map(Locale.init(identifier:))
        let nsText = text as NSString
        let words = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)).map { match in
            // Greek final sigma: "ΛΟΓΟΣ" lowercases to "λογοσ", not "λογος".
            (range: match.range, key: nsText.substring(with: match.range).lowercased(with: locale).replacingOccurrences(of: "ς", with: "σ"))
        }
        func onlySpacesBetween(_ first: NSRange, _ second: NSRange) -> Bool {
            let gap = nsText.substring(with: NSRange(location: NSMaxRange(first), length: second.location - NSMaxRange(first)))
            return !gap.isEmpty && gap.allSatisfy { $0 == " " || $0 == "\t" }
        }

        var numberWords: Set<String>?
        var result = ""
        var resumeLocation = 0
        var index = 0
        while index < words.count {
            var last = index
            while last + 1 < words.count,
                  words[last + 1].key == words[index].key,
                  onlySpacesBetween(words[last].range, words[last + 1].range) {
                last += 1
            }
            if last - index >= 2 {
                let numbers = numberWords ?? Self.numberWords(language: language, text: text)
                numberWords = numbers
                if numbers.contains(words[index].key) {
                    index = last + 1
                    continue
                }
                result += nsText.substring(with: NSRange(location: resumeLocation, length: NSMaxRange(words[index].range) - resumeLocation))
                resumeLocation = NSMaxRange(words[last].range)
            }
            index = last + 1
        }
        return result + nsText.substring(from: resumeLocation)
    }

    /// The words for 0 to 100 as the system spells them, lowercased, and other forms people use for
    /// digits. A German article ("ein ein ein Termin") is none of them, because the number is "eins".
    private static func numberWords(language: String?, text: String) -> Set<String> {
        let language = baseLanguageCode(language) ?? recognizedLanguage(of: text)
        var words: Set = ["oh", "zwo"]
        // "o" is an article in Portuguese.
        if language == nil || language == "en" { words.insert("o") }
        // People say English numbers in other languages too. In a text whose
        // language is unknown, a number that stays is better than a lost digit.
        let languages = language.map { [$0, "en"] } ?? ["en", "de", "es", "fr", "it", "nl", "pt", "ru", "ja", "zh"]
        let formatter = NumberFormatter()
        formatter.numberStyle = .spellOut
        for language in languages {
            words.formUnion(otherNumberWords[language] ?? [])
            formatter.locale = Locale(identifier: language)
            for number in 0...100 {
                // German comes with soft hyphens: "ein\u{AD}und\u{AD}zwanzig".
                guard let word = formatter.string(from: number as NSNumber)?
                    .replacingOccurrences(of: "\u{AD}", with: "").lowercased() else { continue }
                words.insert(word)
                if language == "de" {
                    words.insert(["ä": "ae", "ö": "oe", "ü": "ue", "ß": "ss"].reduce(word) { word, letter in
                        word.replacingOccurrences(of: letter.key, with: letter.value)
                    })
                }
            }
        }
        return words
    }

    /// Number words the system does not write, by language: other genders, regional words, digits
    /// as people say them in phone numbers, and Japanese in kana.
    private static let otherNumberWords: [String: [String]] = [
        "es": ["una"],
        "fr": ["une", "septante", "huitante", "octante", "nonante"],
        "it": ["una"],
        "ja": [
            "零", "ゼロ", "れい", "レイ", "まる", "マル", "いち", "に", "さん", "し", "よん", "ご",
            "ろく", "しち", "なな", "はち", "く", "きゅう", "じゅう",
        ],
        "pt": ["uma", "duas", "meia", "dezasseis", "dezassete", "dezanove"],
        "ru": ["одна", "одно", "две", "нуль"],
        "zh": ["零", "两", "兩", "幺"],
    ]

    private static func removeLatinFillerWords(
        from text: String,
        words: [String],
        language: String?,
        languageSpans: [LanguageSpan]
    ) -> String {
        let latinWords = words.filter { !$0.containsJapaneseScript }
        guard !latinWords.isEmpty else { return text }

        let escapedWords = latinWords
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
        let pattern = #"(?i)(?<![\p{L}\p{N}_])[,.!?]?[ \t]*("# + escapedWords + #")(?![\p{L}\p{N}_])[ \t]*[,.!?]?"#

        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }

        // A language-bound filler only goes in a sentence of its language.
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)).filter { match in
            let wordRange = match.range(at: 1)
            guard let fillerLanguage = languageBoundFillerWords[nsText.substring(with: wordRange).lowercased()] else {
                return true
            }
            let span = languageSpans.first { NSLocationInRange(wordRange.location, $0.range) }
            return span?.language == fillerLanguage
        }
        guard !matches.isEmpty else { return text }

        // A capitalized filler that opened a sentence hands its capital to
        // the next word, so "Um, so I think" becomes "So I think".
        // A filler attached to an opening bracket or quote leaves the next
        // word attached to it; padding such as `« Euh, bonjour »` stays.
        // The configured language picks the case mapping (Turkish i -> İ).
        let locale = language.map(Locale.init(identifier:))
        var stripped = ""
        var resumeLocation = 0
        var capitalOwed = false
        var joinsOpeningDelimiter = false
        func appendKept(_ segment: String) {
            let segment = joinsOpeningDelimiter
                ? String(segment.drop { $0 == " " || $0 == "\t" })
                : segment
            if !segment.isEmpty { joinsOpeningDelimiter = false }
            appendRestoringCapital(segment, to: &stripped, capitalOwed: &capitalOwed, locale: locale)
        }
        for match in matches {
            appendKept(nsText.substring(with: NSRange(location: resumeLocation, length: match.range.location - resumeLocation)))
            let filler = nsText.substring(with: match.range)
            // Attached means nothing, not even leading punctuation, was
            // matched before the filler word itself.
            let fillerIsAttached = match.range(at: 1).location == match.range.location
            if filler.first(where: \.isLetter)?.isUppercase == true,
               opensSentence(stripped, fillerIsAttached: fillerIsAttached) {
                capitalOwed = true
            }
            if joinsOpeningDelimiter {
                // An earlier filler already left the next word to join the
                // delimiter: `“Um, uh, hello”` -> `“Hello”`.
            } else if fillerIsAttached, endsWithOpeningDelimiter(stripped, fillerIsAttached: true) {
                joinsOpeningDelimiter = true
            } else {
                stripped += " "
            }
            resumeLocation = NSMaxRange(match.range)
        }
        appendKept(nsText.substring(from: resumeLocation))

        return normalizeWhitespaceAfterRemoval(stripped, preservingPrefixFrom: text)
    }

    /// An opening bracket or quote (`He said “Um, yes”`) and a new line start
    /// a sentence, as does a Markdown list marker from the app formatter
    /// (`- Um`); closing quotes and brackets are skipped to find the end of
    /// the previous one (`(Okay.) Um`).
    private static func opensSentence(_ text: String, fillerIsAttached: Bool) -> Bool {
        let tail = htmlUnescapedQuotes(in: text.suffix(256))
        if endsWithOpeningDelimiter(tail, fillerIsAttached: fillerIsAttached) { return true }
        if tail.range(of: #"(?:^|\n)[ \t]*[-*+][ \t]*$"#, options: .regularExpression) != nil { return true }
        for character in tail.reversed() {
            if character.isNewline { return true }
            if character.isWhitespace || character.isQuoteOrBracket { continue }
            return character.endsSentence
        }
        return true
    }

    /// Whether `text` ends with an opening bracket or quote. Quote marks
    /// open in some locales and close in others (`»ja«`, `«oui»`), so their
    /// position decides. After whitespace or another opening delimiter
    /// (`(“`) they open; right after a letter (`„ja“ äh nein`) or other
    /// punctuation (`“wait,”Um`) they close. After a dash or colon they open
    /// only when the removed filler was attached: `:“Um` opens, `—” Um`
    /// closes.
    /// An opening HTML tag from the app formatter (`<p>`, `<li>`) opens too.
    private static func endsWithOpeningDelimiter(_ text: String, fillerIsAttached: Bool) -> Bool {
        let text = htmlUnescapedQuotes(in: text.suffix(256))
        guard let last = text.unicodeScalars.last else { return false }
        if last == ">" {
            return text.range(of: #"<[A-Za-z][A-Za-z0-9]*(?:\s[^<>]*)?>$"#, options: .regularExpression) != nil
        }
        if last == "¿" || last == "¡" { return true }
        switch last.properties.generalCategory {
        case .openPunctuation:
            return true
        case .initialPunctuation, .finalPunctuation:
            break
        default:
            guard last == "\"" || last == "'" else { return false }
        }
        // A final quote mark after whitespace is a padded closing guillemet
        // (`« oui » Euh`) unless the filler hangs on it (`Gut. »Äh`).
        let opensAfterSpace = last.properties.generalCategory != .finalPunctuation || fillerIsAttached
        guard let beforeQuote = text.unicodeScalars.dropLast().last else { return opensAfterSpace }
        if CharacterSet.whitespacesAndNewlines.contains(beforeQuote) { return opensAfterSpace }
        switch beforeQuote.properties.generalCategory {
        case .openPunctuation, .initialPunctuation:
            return true
        case .dashPunctuation:
            // `—“Um` opens, but a final quote mark closes: `“wait—”Um`.
            return fillerIsAttached && last.properties.generalCategory != .finalPunctuation
        default:
            if beforeQuote == ">" {
                // Right after an opening HTML tag: `<p>&quot;Uh`.
                return endsWithOpeningDelimiter(String(text.dropLast()), fillerIsAttached: false)
            }
            // Only a colon opens a quote this way; after other punctuation
            // it closes even when the filler hangs on it: `“wait,”Um`.
            return fillerIsAttached && beforeQuote == ":"
        }
    }

    /// The HTML formatter escapes straight double quotes before this plugin
    /// runs, so `&quot;` counts as a quote mark.
    private static let htmlQuote = "&quot;"

    private static func htmlUnescapedQuotes(in text: Substring) -> String {
        text.replacingOccurrences(of: htmlQuote, with: "\"")
    }

    private static func appendRestoringCapital(
        _ segment: String,
        to text: inout String,
        capitalOwed: inout Bool,
        locale: Locale?
    ) {
        guard capitalOwed, let tokenStart = segment.firstIndex(where: { !$0.isWhitespace }) else {
            text += segment
            return
        }
        capitalOwed = false

        // Only an ordinary word takes the capital, optionally after opening
        // quotes or brackets and their padding (`« hello »`). Mixed-case
        // spellings ("iPhone", "eBay"), URLs, handles and other identifiers
        // stay as they are.
        var index = tokenStart
        var skippedDelimiter = false
        while index < segment.endIndex {
            if segment[index...].hasPrefix(htmlQuote) {
                index = segment.index(index, offsetBy: htmlQuote.count)
                skippedDelimiter = true
            } else if segment[index].isQuoteOrBracket {
                index = segment.index(after: index)
                skippedDelimiter = true
            } else if skippedDelimiter, segment[index] == " " || segment[index] == "\t" {
                index = segment.index(after: index)
            } else {
                break
            }
        }
        guard index < segment.endIndex, segment[index].isLetter else {
            text += segment
            return
        }
        // A dash other than a hyphen ends the word: `hello—how`.
        let token = segment[index...].prefix { character in
            !character.isWhitespace && character != "<"
                && !(character.unicodeScalars.first?.properties.generalCategory == .dashPunctuation
                    && !"-‐‑".contains(character))
        }
        let word = token.prefix { $0.isLetter || "'’-‐‑".contains($0) }
        let trailing = htmlUnescapedQuotes(in: token[word.endIndex...])
        guard !word.dropFirst().contains(where: \.isUppercase),
              trailing.allSatisfy({ $0.endsSentence || ",;:".contains($0) || $0.isQuoteOrBracket }) else {
            text += segment
            return
        }
        // Dutch capitalizes the digraph ij as a unit: ijs -> IJs.
        let capitalLength = locale?.language.languageCode == "nl" && word.lowercased().hasPrefix("ij") ? 2 : 1
        let capitalEnd = segment.index(index, offsetBy: capitalLength)
        text += segment[..<index]
        text += String(segment[index..<capitalEnd]).uppercased(with: locale)
        text += segment[capitalEnd...]
    }

    private static func removeJapaneseFillerWords(from text: String, words: [String]) -> String {
        let japaneseWords = words.filter(\.containsJapaneseScript)
        guard !japaneseWords.isEmpty else { return text }

        let escapedWords = japaneseWords
            .map { word in
                let escaped = NSRegularExpression.escapedPattern(for: word)
                if word == "まあ" || word == "まぁ" {
                    return escaped + #"(?!ま[あぁ])"#
                }
                return escaped
            }
            .joined(separator: "|")
        let boundary = #"(^|[\s、。,.!?！？])"#
        let trailingSeparator = #"(?:[ \t]*[、,][ \t]*|[ \t]+)?"#
        let pattern = boundary + #"[ \t]*(?:"# + escapedWords + #")"# + trailingSeparator

        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }

        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let stripped = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
        guard stripped != text else { return text }

        return normalizeWhitespaceAfterRemoval(stripped, preservingPrefixFrom: text)
    }

    static let defaultFillerWords: [String] = [
        "ah",
        "ahh",
        "eh",
        "ehm",
        "hm",
        "hmm",
        "uh",
        "uhh",
        "um",
        "umm",
        "äh",
        "ähm",
        "えっと",
        "えーっと",
        "ええと",
        "えーと",
        "えと",
        "なんか",
        "まぁ",
        "まあ",
        "あのー",
        "あのぉ",
        "そのー",
        "そのぉ",
        "うーん",
        "うーむ"
    ]

    static func normalizedWords(from text: String) -> [String] {
        normalizedWords(from: text.split { separator in
            separator.isNewline || separator == "," || separator == ";"
        }.map(String.init))
    }

    private static func normalizedWords(from words: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []

        for word in words {
            let cleaned = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
            normalized.append(cleaned)
        }

        return normalized.sorted { $0.count > $1.count || ($0.count == $1.count && $0 < $1) }
    }

    private static func normalizeWhitespaceAfterRemoval(_ text: String, preservingPrefixFrom original: String) -> String {
        var result = text.replacingOccurrences(
            of: #"(?<=[^\s]) {2,}(?=[^\s])"#,
            with: " ",
            options: .regularExpression
        )

        result = result.replacingOccurrences(
            of: #"(?m)^ +"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #" +$"#,
            with: "",
            options: .regularExpression
        )

        if original.first?.isWhitespace == true, result.first == " " {
            return result
        }

        return result.trimmingCharacters(in: .whitespaces)
    }
}

private final class FillerWordsSettingsStore: ObservableObject, @unchecked Sendable {
    private static let wordsKey = "words"
    private static let collapseStuttersKey = "collapseStutters"
    private static let defaultsVersionKey = "wordsDefaultsVersion"
    private static let currentDefaultsVersion = 3
    private static let legacyDefaultFillerWords = [
        "ah",
        "ahh",
        "hm",
        "hmm",
        "uh",
        "uhh",
        "um",
        "umm"
    ]

    private let host: HostServices

    @Published var wordsText: String {
        didSet {
            host.setUserDefault(wordsText, forKey: Self.wordsKey)
        }
    }

    @Published var collapseStutters: Bool {
        didSet {
            host.setUserDefault(collapseStutters, forKey: Self.collapseStuttersKey)
        }
    }

    init(host: HostServices) {
        self.host = host
        collapseStutters = host.userDefault(forKey: Self.collapseStuttersKey) as? Bool ?? true

        if let storedWords = host.userDefault(forKey: Self.wordsKey) as? String {
            wordsText = Self.migratedWordsTextIfNeeded(storedWords, host: host)
        } else {
            wordsText = Self.defaultWordsText
            host.setUserDefault(wordsText, forKey: Self.wordsKey)
            host.setUserDefault(Self.currentDefaultsVersion, forKey: Self.defaultsVersionKey)
        }
    }

    var words: [String] {
        FillerWordsPlugin.normalizedWords(from: wordsText)
    }

    var wordCount: Int {
        words.count
    }

    func resetToDefaults() {
        wordsText = Self.defaultWordsText
    }

    private static var defaultWordsText: String {
        FillerWordsPlugin.defaultFillerWords.joined(separator: "\n")
    }

    private static var legacyDefaultWordsText: String {
        legacyDefaultFillerWords.joined(separator: "\n")
    }

    private static func migratedWordsTextIfNeeded(_ storedWords: String, host: HostServices) -> String {
        let storedVersion = host.userDefault(forKey: defaultsVersionKey) as? Int ?? 1
        guard storedVersion < currentDefaultsVersion else { return storedWords }

        let storedNormalized = Set(FillerWordsPlugin.normalizedWords(from: storedWords))
        let legacyNormalized = Set(FillerWordsPlugin.normalizedWords(from: legacyDefaultWordsText))
        guard storedNormalized.isSuperset(of: legacyNormalized) else {
            host.setUserDefault(currentDefaultsVersion, forKey: defaultsVersionKey)
            return storedWords
        }

        let migratedWords: String
        if storedNormalized == legacyNormalized {
            migratedWords = defaultWordsText
        } else {
            let missingDefaults = FillerWordsPlugin.defaultFillerWords.filter { word in
                !storedNormalized.contains(word.lowercased())
            }
            migratedWords = storedWords + "\n" + missingDefaults.joined(separator: "\n")
        }

        host.setUserDefault(migratedWords, forKey: wordsKey)
        host.setUserDefault(currentDefaultsVersion, forKey: defaultsVersionKey)
        return migratedWords
    }
}

private extension Character {
    /// Sentence-ending punctuation in any script (`.`, `。`, `؟`, `।`, `！`).
    var endsSentence: Bool {
        self == "…" || unicodeScalars.contains { $0.properties.isSentenceTerminal }
    }

    var isQuoteOrBracket: Bool {
        unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .initialPunctuation, .finalPunctuation, .openPunctuation, .closePunctuation:
                return true
            default:
                return scalar == "\"" || scalar == "'" || scalar == "¿" || scalar == "¡"
            }
        }
    }
}

private extension String {
    var containsJapaneseScript: Bool {
        unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF:
                return true
            default:
                return false
            }
        }
    }
}

private struct FillerWordsSettingsView: View {
    @ObservedObject var store: FillerWordsSettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Filler words")
                .font(.headline)

            Text("One word per line. Commas and semicolons are also accepted.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("“um”, “ah” and “eh” are only removed from English text because they are real words in other languages.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $store.wordsText)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 150)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(.separator, lineWidth: 1)
                )
                .accessibilityLabel(Text("Filler words"))

            HStack {
                Text("\(store.wordCount) words")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("Reset Defaults") {
                    store.resetToDefaults()
                }
            }

            Toggle("Collapse stuttered words", isOn: $store.collapseStutters)

            Text("Shortens a word repeated three or more times in a row, like “I I I”, to a single word.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(minWidth: 360, minHeight: 260)
    }
}
