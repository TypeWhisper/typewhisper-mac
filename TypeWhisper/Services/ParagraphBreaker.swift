import Foundation
import NaturalLanguage

/// Splits a long dictation into paragraphs, on this Mac and without a language model, for
/// engines that return one block of text.
///
/// **Signal.** A sentence that opens a new topic starts a paragraph: `The other thing is …`,
/// `As for the costs …`, `Finally, …`, `Das zweite Thema …`, `Außerdem …`, `Zum Schluss …`.
/// English and German only.
///
/// **Length.** Without such a sentence, a paragraph ends once it has 60 words, before the next
/// sentence that does not lean on the one before it (`But …`, `Das …`), at the latest after 90
/// words. This works in every language and keeps a text readable, but it knows nothing about
/// topics.
///
/// Every line is split on its own, so existing line breaks stay. Quotations, list items, numbered
/// points (`Second, …`, `Drittens …`) and short endings are not torn off. Sentences come from
/// `WorkflowTextSegmenter`, because Apple's tokenizer cuts `14. Dezember` in two.
///
/// The step leaves a dictation alone when the engine wrote line breaks itself, when a workflow's
/// language model lays out the text, and in chats, terminals and code editors, where a line
/// break sends a message or runs a command (`GreetingLineBreaker.applies`).
enum ParagraphBreaker {
    /// Off: about every second break by length does not fall between two topics.
    static let isEnabledByDefault = false

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: UserDefaultsKeys.automaticParagraphsEnabled) as? Bool ?? isEnabledByDefault
    }

    private static let wordsBeforeSignal = 12
    private static let wordsAfterSignal = 6
    private static let wordsBeforeLengthBreak = 60
    private static let maximumWords = 90
    private static let wordsAfterLengthBreak = 15
    /// `Zweites Thema, die Referenzen.` is the heading of what follows.
    private static let maximumHeadingWords = 6

    static func rewrite(_ text: String) -> String {
        var result = ""
        var lineStart = text.startIndex
        while lineStart < text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(where: \.isNewline) ?? text.endIndex
            result += breakingLine(text[lineStart..<lineEnd])
            let next = lineEnd < text.endIndex ? text.index(after: lineEnd) : lineEnd
            result += text[lineEnd..<next]
            lineStart = next
        }
        return result
    }

    private static func breakingLine(_ line: Substring) -> String {
        // A blank line inside a list item would end the list.
        guard !matches(listItem, String(line)) else { return String(line) }

        let sentences = WorkflowTextSegmenter.sentences(in: String(line))
        let words = sentences.map { wordCount($0.text) }
        var wordsLeft = words.reduce(0, +)
        guard sentences.count > 1, wordsLeft >= wordsBeforeSignal + wordsAfterSignal else { return String(line) }

        let phrases = phrases(for: String(line))
        var result = ""
        var paragraphWords = 0
        var openQuotations: [Character] = []
        var previousIsSignal = false
        for (index, sentence) in sentences.enumerated() {
            let isSignal = phrases?.startsTopic(sentence.text) ?? false
            if index > 0 {
                let previous = sentences[index - 1]
                trackQuotations(in: previous.text, open: &openQuotations)
                let followsHeading = previousIsSignal && words[index - 1] <= maximumHeadingWords
                let breaksAtSignal = isSignal
                    && paragraphWords >= wordsBeforeSignal && wordsLeft >= wordsAfterSignal
                let breaksByLength = paragraphWords >= wordsBeforeLengthBreak
                    && wordsLeft >= wordsAfterLengthBreak
                    && !followsHeading
                    && (paragraphWords >= maximumWords || !(phrases?.continues(sentence.text) ?? false))
                if openQuotations.isEmpty, !isNumberedPoint(sentence.text), breaksAtSignal || breaksByLength {
                    result += "\n\n"
                    paragraphWords = 0
                } else {
                    result += previous.separator
                }
            }
            result += sentence.text
            paragraphWords += words[index]
            wordsLeft -= words[index]
            previousIsSignal = isSignal
        }
        return result + (sentences.last?.separator ?? "")
    }

    /// Chinese and Japanese put no spaces between words; two characters count as one word there.
    private static func wordCount(_ text: String) -> Int {
        var words = 0
        var unspacedCharacters = 0
        var isInsideWord = false
        for character in text {
            if WorkflowTextSegmenter.usesUnspacedScript(character) {
                unspacedCharacters += 1
                isInsideWord = false
            } else if character.isWhitespace {
                isInsideWord = false
            } else if !isInsideWord {
                words += 1
                isInsideWord = true
            }
        }
        return words + (unspacedCharacters + 1) / 2
    }

    /// Adds the quotations and brackets that `text` opens to `open` and removes those it closes.
    private static func trackQuotations(in text: String, open: inout [Character]) {
        for character in text {
            let openings: [Character]
            switch character {
            case "„", "(", "[", "「", "『", "（":
                open.append(character)
                continue
            case ")": openings = ["("]
            case "]": openings = ["["]
            case "」": openings = ["「"]
            case "』": openings = ["『"]
            case "）": openings = ["（"]
            case "”": openings = ["“", "„"]
            // The rest can open or close: „German“ and “English”, «French» and »German«.
            case "“": openings = ["„", "“"]
            case "»": openings = ["«"]
            case "«": openings = ["»"]
            case "\"": openings = ["\"", "„"]
            default: continue
            }
            if let opening = open.lastIndex(where: openings.contains) {
                open.removeSubrange(opening...)
            } else if ["“", "»", "«", "\""].contains(character) {
                open.append(character)
            }
        }
    }

    // MARK: - Phrases

    private struct Phrases {
        /// Openings of a sentence that starts a new topic.
        let topics: NSRegularExpression
        /// Openings of a sentence that leans on the one before.
        let continuations: NSRegularExpression

        init(fillers: String, topics: [String], continuations: String) {
            self.topics = ParagraphBreaker.expression(
                #"^["„“']?(?:(?:\#(fillers))[,.]? )*(?:\#(topics.joined(separator: "|")))"#
            )
            self.continuations = ParagraphBreaker.expression(#"^(?:\#(continuations))\b"#)
        }

        func startsTopic(_ sentence: String) -> Bool {
            ParagraphBreaker.matches(topics, sentence)
        }

        func continues(_ sentence: String) -> Bool {
            ParagraphBreaker.matches(continuations, sentence)
        }
    }

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // The patterns are literals; the tests compile all of them.
        try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The dictation's language is often unknown (Parakeet) or a default, and a text long enough
    /// for paragraphs is long enough to tell.
    private static func phrases(for text: String) -> Phrases? {
        switch NLLanguageRecognizer.dominantLanguage(for: text) {
        case .english: english
        case .german: german
        default: nil
        }
    }

    private static func isNumberedPoint(_ sentence: String) -> Bool {
        matches(numberedPoint, sentence)
    }

    /// `- Bikes` and `2. The hall`, but not `14. Dezember`.
    private static let listItem = expression(
        #"^\s*(?:[-*•]|\d{1,2}[.)](?!\s+(?:januar|februar|märz|april|mai|juni|juli|august|september|oktober"#
            + #"|november|dezember)\b))\s"#
    )

    /// `2. The hall`, `Second, …` and `Und drittens …` belong to a list; `The second thing …` and
    /// `Second question …` open a topic.
    private static let numberedPoint = expression(
        #"^(?:(?:und|and|ähm?|um|uh|also)[,.]? )*(?:\d{1,2}[.)]|erstens|zweitens|drittens|viertens|fünftens"#
            + #"|first(?:ly)?|second(?:ly)?|third(?:ly)?|fourth(?:ly)?|fifth)(?=[ ,:])"#
            + #"(?! (?:thing|point|topic|item|question|issue|part|update|note))"#
    )

    private static let english = Phrases(
        fillers: "um|uh|so|well|and|okay|ok|now|oh|right",
        topics: [
            #"next(?: up| steps?| thing| topic| point)?\b(?! (?:week|month|year|monday|tuesday|wednesday|thursday|friday|saturday|sunday|spring|summer|autumn|fall|winter|time)\b)"#,
            #"then (?:the|there|there's|about|on|for)\b"#,
            #"finally\b"#, #"lastly\b"#, #"last (?:thing|point|but not least)\b"#,
            #"(?:the )?(?:first|second|third|fourth|other|another|next|last|final) (?:thing|point|topic|item|question|issue|part|update|note)\b"#,
            #"one (?:more|last|other|final) (?:thing|point|question|note)\b"#,
            #"separately\b"#, #"besides\b"#, #"in addition\b"#, #"additionally\b"#, #"furthermore\b"#, #"moreover\b"#,
            #"also,? (?=on|about|the|for|regarding|could|can|please|we|i)"#,
            #"as (?:for|to|regards)\b"#, #"regarding\b"#, #"concerning\b"#, #"with regards? to\b"#,
            #"when it comes to\b"#, #"turning to\b"#, #"moving on\b"#, #"speaking of\b"#,
            #"on (?:the|a|another) [\w' -]{2,25}(?:side|front|note|topic)\b"#,
            #"on (?:staffing|money|costs?|pricing|budget|timing|scheduling)\b"#,
            #"by the way\b"#, #"btw\b"#, #"apart from that\b"#, #"other than that\b"#, #"in other news\b"#,
            #"to (?:sum up|summarize|conclude|wrap up)\b"#, #"in (?:conclusion|summary)\b"#, "overall,",
            #"long story short\b"#, #"bottom line\b"#,
            #"what (?:else|about)\b"#, #"my question\b"#, #"question for you\b"#,
            #"the (?:problem|issue|question|other|main) (?:is|with)\b"#, #"quick (?:question|update|note)\b"#,
        ],
        continuations: "and|but|or|because|so|it|it's|its|this|that|that's|these|those|they|they're|he|she|his|her|their"
            + "|which|also|too|then|therefore|thus|however|instead|otherwise|for example|yes|no|exactly|right|there|such"
            + "|both|either|neither"
    )

    private static let german = Phrases(
        fillers: "ähm?|öhm?|hm|und|so|also|okay|ok|ach ja|ach|ja|jetzt|nun",
        topics: [
            #"(?:dann|danach|als nächstes|anschließend) (?:noch|die|der|das|zu|zum|zur|wegen|wäre|gibt|gibt's|haben|hätten|kommt|kommen|unser|unsere|ist da|würde|wollte|müssen|brauchen)\b"#,
            #"als nächstes\b"#, #"(?:als )?nächste[rs]? (?:thema|punkt|frage|schritte?)\b"#,
            #"(?:das |ein )?(?:erste|zweite|dritte|vierte|letzte|andere|weitere|neue)[rs]? (?:thema|punkt|frage|sache|anliegen)\b"#,
            #"(?:noch )?(?:eine|ein) (?:andere|weitere|letzte|zweite)[rs]?\b"#, #"noch (?:eine|ein|eins|was|etwas)\b"#,
            #"zu guter letzt\b"#, #"zum (?:schluss|abschluss|ersten|zweiten|dritten|thema)\b"#,
            #"abschließend\b"#, #"zuletzt\b"#, #"letztens\b"#,
            #"außerdem\b"#, #"darüber hinaus\b"#, #"des weiteren\b"#, #"zusätzlich\b"#, #"ferner\b"#,
            #"nebenbei\b"#, #"übrigens\b"#, #"apropos\b"#, #"ansonsten\b"#, #"sonst noch\b"#, #"abgesehen davon\b"#,
            #"was (?:die|den|das|der|uns|mir) [\w -]{2,50}(?:angeht|betrifft|fehlt)\b"#,
            #"bezüglich\b"#, #"hinsichtlich\b"#, #"in bezug auf\b"#,
            #"organisatorisch\b"#, #"kurz (?:noch|gesagt|zu)\b"#, #"zusammenfassend\b"#, #"fazit\b"#,
            #"unterm strich\b"#, #"im großen und ganzen\b"#, #"kommen wir\b"#,
            #"meine frage\b"#, #"die frage ist\b"#, #"das problem ist\b"#,
        ],
        continuations: "und|aber|oder|denn|weil|also|das|dies|diese[rsmn]?|es|er|sie|ihr|sein|dort|dazu|davon|dafür|damit"
            + "|dabei|daher|deshalb|deswegen|darum|trotzdem|jedoch|allerdings|dann|danach|sonst|zum beispiel|ja|nein|genau"
            + "|so|dadurch|darin|darauf|darüber|solche|beide|die (?:ist|sind|war|hat|haben|wird|werden|wollen)"
    )
}
