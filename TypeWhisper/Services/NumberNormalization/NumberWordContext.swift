/// The words around a number expression, lowercased and without diacritics. A word is nil when punctuation
/// or the end of the text comes first.
struct NumberWordSurroundings {
    var beforePrevious: String?
    var previous: String?
    var next: String?
    var afterNext: String?
    /// The words directly behind a comma, as in "eins, zwei, drei".
    var previousAcrossComma: String?
    var nextAcrossComma: String?
    /// Written with one capital letter although the sentence did not start with it, as in "die Elf".
    var isCapitalizedInsideSentence = false
}

/// Decides from the sentence whether a number word counts something or is an ordinary word.
///
/// A spelled-out number is always correct, a digit in place of "no one" is not. So where the sentence
/// leaves room for doubt, the word stays. The Windows app uses the same rules, and both apps test them with
/// the same list of cases (`number-words.json`).
enum NumberWordContext {
    // MARK: - One

    /// Words for 1 that are pronouns or idioms as often as numbers.
    static func isOne(_ word: String, language: String) -> Bool {
        switch language {
        case "en": word == "one"
        case "de": word == "eins"
        case "es": word == "uno"
        case "pl": word == "jeden"
        default: false
        }
    }

    /// Articles that only read as 1 in the middle of a run of digits, such as a phone number.
    static func isArticleOne(_ word: String, language: String) -> Bool {
        switch language {
        case "fr": word == "un"
        case "nl": word == "een"
        default: false
        }
    }

    /// "no one", "this one", "the last one": the word stands for a person or thing.
    static func isPronounOne(after previous: String?, language: String) -> Bool {
        guard language == "en", let previous else { return false }
        return wordsBeforePronounOne.contains(previous)
    }

    private static let wordsBeforePronounOne: Set<String> = [
        "no", "any", "every", "each", "some", "which", "whichever", "what", "another", "other",
        "this", "that", "these", "those", "the", "a", "an", "my", "your", "his", "her", "its", "our", "their",
        "last", "next", "only", "first", "second", "third", "same", "right", "wrong", "new", "old",
        "big", "small", "good", "bad", "best", "better", "loved", "not", "or",
    ]

    /// Whether a lone "one" or "eins" is clearly a number.
    static func countsOne(_ around: NumberWordSurroundings, language: String, valueOf: (String) -> Int?) -> Bool {
        guard ["en", "de"].contains(language), !isPronounOne(after: around.previous, language: language) else {
            return false
        }
        func isOtherNumber(_ word: String?) -> Bool {
            guard let value = word.flatMap(valueOf) else { return false }
            return value != 1
        }

        // "one, two, three" and "three, two, one"
        if let next = around.nextAcrossComma.flatMap(valueOf), next == 2 { return true }
        if let previous = around.previousAcrossComma.flatMap(valueOf), [0, 2].contains(previous) { return true }

        if language == "de" {
            if let previous = around.previous, germanLabels.contains(previous) { return true }
            // "eins bis zehn", "zwei zu eins", but not "eins zu eins" and "eins oder zwei".
            let links: Set<String> = ["bis", "zu", "und", "plus", "minus", "mal"]
            return (around.next.map(links.contains) == true && isOtherNumber(around.afterNext))
                || (around.previous.map(links.contains) == true && isOtherNumber(around.beforePrevious))
        }

        if let next = around.next, englishUnits.contains(next) { return true }
        // "one am", but not "I for one am" or "which one am I"
        if around.next == "am" { return around.previous != "for" && around.afterNext != "i" }
        if let previous = around.previous, englishLabels.contains(previous) {
            // "the version one would expect"
            return around.next.map(verbsAfterPronounOne.contains) != true
        }
        let operators: Set<String> = ["plus", "minus", "times"]
        if around.next.map(operators.contains) == true, isOtherNumber(around.afterNext) { return true }
        if around.previous.map(operators.contains) == true, isOtherNumber(around.beforePrevious) { return true }
        // "ten to one"
        if around.previous == "to", around.next == nil, isOtherNumber(around.beforePrevious) { return true }
        guard isOtherNumber(around.afterNext) else { return false }
        if around.previous == "between" { return around.next == "and" }
        return (around.next == "to" || around.next == "through")
            && (around.previous.map(wordsBeforeRange.contains) ?? true)
    }

    private static let englishLabels: Set<String> = [
        "chapter", "page", "number", "step", "part", "section", "volume", "phase", "episode", "season", "level",
        "version", "question", "option", "item", "figure", "table", "slide", "lesson", "round", "line", "room",
        "gate", "grade", "stage", "unit", "exercise", "paragraph", "article", "appendix", "act", "scene",
        "channel", "track", "type",
    ]

    private static let verbsAfterPronounOne: Set<String> = [
        "can", "cannot", "could", "should", "would", "will", "may", "might", "must", "needs", "wants", "gets",
        "expects", "uses", "sees",
    ]

    private static let englishUnits: Set<String> = [
        "percent", "dollar", "euro", "cent", "billion", "trillion", "degree",
        "kilometer", "kilometre", "meter", "metre", "centimeter", "centimetre", "millimeter", "millimetre",
        "kilogram", "gram", "liter", "litre", "megabyte", "gigabyte", "terabyte",
        // "one o'clock", "one pm"
        "o", "pm",
    ]

    private static let wordsBeforeRange: Set<String> = ["from", "of", "about", "around", "in", "within", "takes", "take"]

    private static let germanLabels: Set<String> = [
        "kapitel", "seite", "nummer", "schritt", "teil", "version", "abschnitt", "punkt", "stufe", "phase",
        "folge", "staffel", "band", "option", "frage", "tabelle", "abbildung", "folie", "lektion", "runde",
        "zeile", "raum", "zimmer", "gleis", "level", "typ", "klasse", "aufgabe", "ubung", "paragraph", "artikel",
        "anhang", "akt", "szene", "kanal", "formel", "platz", "liga", "tor", "ziffer",
    ]

    /// "at one point five people left", where "one point" is no decimal. "at one point five percent" is one.
    static func keepsDecimal(_ value: String, _ around: NumberWordSurroundings, language: String) -> Bool {
        guard language == "en", value.hasPrefix("1."), around.previous == "at", let next = around.next else {
            return false
        }
        return !englishUnits.contains(next) && !["million", "times", "x"].contains(next)
    }

    // MARK: - Numbers side by side

    /// "at one thirty", "five fifteen pm": hour and minutes.
    static func isClockTime(hour: Int, minute: Int, _ around: NumberWordSurroundings, language: String) -> Bool {
        guard language == "en", (1...12).contains(hour), (10...59).contains(minute) else { return false }
        return around.previous.map(["at", "by", "until", "till", "around"].contains) == true
            || around.next.map(["am", "pm"].contains) == true
    }

    // MARK: - Ordinals

    static func keepsOrdinal(lastWord: String, isSingleWord: Bool, _ around: NumberWordSurroundings) -> Bool {
        let followsArticle = around.previous == "a" || around.previous == "an"
        // "a tenth of the price"
        if isSingleWord { return followsArticle }
        // "a thirty second timer" is 30 seconds, "her thirty-second birthday" the 32nd.
        guard lastWord == "second" else { return false }
        if let next = around.next, wordsAfterOrdinalSecond.contains(next) { return false }
        if let previous = around.previous, englishMonths.contains(previous) { return false }
        return around.next != nil || followsArticle
    }

    private static let wordsAfterOrdinalSecond: Set<String> = [
        "of", "birthday", "anniversary", "century", "floor", "street", "avenue", "president", "amendment",
        "place", "edition", "annual", "congress", "chapter", "element", "row", "day", "week", "psalm",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december",
    ]

    private static let englishMonths: Set<String> = [
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december",
    ]

    // MARK: - Idioms

    /// Whether a number other than 1 stays spelled out in this sentence.
    static func keepsCardinal(
        _ value: Int,
        word: String?,
        _ around: NumberWordSurroundings,
        language: String,
        valueOf: (String) -> Int?
    ) -> Bool {
        // "one or two", "ein oder zwei"
        if value == 2, let link = around.previous, let one = around.beforePrevious,
           alternatives[language]?.links.contains(link) == true,
           alternatives[language]?.ones.contains(one) == true {
            return true
        }

        switch language {
        case "en":
            // "two thirds", "the nineteen eighties", "the two of us"
            if let next = around.next, englishFractionsAndDecades.contains(next) { return true }
            // "a hundred and twenty" has no digit form here, so its end must not get one either.
            if around.previous == "and", let scale = around.beforePrevious,
               ["hundred", "thousand", "million"].contains(scale) {
                return true
            }
            return around.previous == "the" && around.next == "of"
                && around.afterNext.map(["us", "you", "them"].contains) == true
        case "de":
            // "die Elf", "mehrere Hundert", "die Million"
            if around.isCapitalizedInsideSentence, !(around.previous.map(germanLabels.contains) ?? false) {
                return true
            }
            switch word {
            case "tausend": return around.next == "dank"
            case "null": return around.next.map(["ahnung", "bock", "problemo"].contains) == true
            case "acht":
                // "gib acht", "hab acht auf dich", but not "gib acht Euro"
                return around.previous.map(["gib", "gebt", "gab", "geben", "hab", "habt"].contains) == true
                    && around.next.map(["auf", "dass"].contains) != false
            default: return false
            }
        case "fr":
            // "les deux" also means "both", "neuf" also means "new", "mille mercis"
            if word == "deux" { return around.previous == "les" }
            if word == "mille" { return around.next.map(["mercis", "excuses"].contains) == true }
            if word == "neuf" {
                let isListed = [around.previousAcrossComma, around.nextAcrossComma]
                    .contains { $0.flatMap(valueOf) != nil }
                return !isListed && around.next.map(frenchWordsAfterNew.contains) != false
            }
            return false
        case "es":
            // "los dos" also means "both", "a las dos" is a time
            if word == "dos" {
                return around.previous == "los" || (around.previous == "las" && around.beforePrevious != "a")
            }
            return word == "mil" && around.next == "gracias"
        case "nl":
            if word == "duizend" { return around.next == "dank" }
            return word == "acht"
                && around.previous.map(["geef", "geeft", "geven", "sla", "slaat"].contains) == true
                && around.next.map(["op", "dat"].contains) != false
        case "pl":
            // The birthday song.
            return word == "sto" && around.next == "lat"
        default:
            return false
        }
    }

    private static let alternatives: [String: (ones: Set<String>, links: Set<String>)] = [
        "en": (["one"], ["or"]),
        "de": (["ein", "eine", "einen", "einem", "einer", "eins"], ["oder"]),
        "fr": (["un", "une"], ["ou"]),
        "es": (["un", "uno", "una"], ["o"]),
        "nl": (["een"], ["of"]),
        "pl": (["jeden", "jedna", "jedno", "jedną"], ["lub", "albo", "czy"]),
    ]

    private static let englishFractionsAndDecades: Set<String> = [
        "thirds", "quarters", "fourths", "fifths", "sixths", "sevenths", "eighths", "ninths", "tenths",
        "hundredths", "thousandths",
        "twenties", "thirties", "forties", "fifties", "sixties", "seventies", "eighties", "nineties",
    ]

    private static let frenchWordsAfterNew: Set<String> = [
        "et", "ou", "de", "a", "pour", "est", "qui", "que", "dans", "avec", "mais", "sur", "en", "chez", "au",
        "par", "sans",
    ]

    // MARK: - Other languages

    /// Ordinary words of a language that a parser of another language reads as a number, such as English "once"
    /// (Spanish 11) and Polish "ten" ("this"). They matter when a text is tried in several languages.
    static let ordinaryWordsByLanguage: [String: Set<String>] = [
        "en": ["once", "elf", "cent", "mille", "mil", "million", "seize", "sept", "null", "dos", "tres"],
        "de": ["cent", "mille", "once", "mil", "dos"],
        "fr": ["once", "mil", "dos", "tres", "très", "nul", "elf"],
        "es": ["ten", "once"],
        "nl": ["ten", "onze", "cent", "mille", "null"],
        "pl": ["ten", "one", "elf", "cent", "mil"],
    ]
}
