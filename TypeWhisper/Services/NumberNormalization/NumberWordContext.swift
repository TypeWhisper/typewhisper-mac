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
    /// Whether `beforePrevious` ends a number, as in "one hundred and two hundred" but not in "a hundred and twenty".
    var beforePreviousIsNumber = false
    /// Whether `beforePrevious` ends a clock time, as in "at one thirty or two fifteen".
    var beforePreviousIsClockTime = false
    /// Whether "from" and an hour stand in front, as in "from nine to five thirty".
    var endsRangeFromHour = false
    /// The month in front, as in "June nineteen eighty four".
    var month: String?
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

    // MARK: - Beside digits

    /// Whether a word counts hundreds, thousands or more, as "tausend" in "17 tausend".
    static func isScale(_ word: String, value: Int?) -> Bool {
        if scales.contains(word) { return true }
        guard var value, value >= 100 else { return false }
        while value % 10 == 0 { value /= 10 }
        return value == 1
    }

    /// Whether a number behind this word belongs to the digits in front of it, as in "3 hundred fifty" and "3 virgule
    /// cinq".
    static func continuesDigits(_ word: String) -> Bool {
        scales.contains(word) || ["point", "komma", "virgule", "coma", "punto", "przecinek"].contains(word)
    }

    private static let scales: Set<String> = [
        "hundred", "thousand", "million", "billion", "trillion",
        "hundert", "tausend", "millionen", "milliarde", "milliarden", "billionen",
        "cent", "cents", "mille", "millions", "milliard", "milliards", "billions",
        "cien", "ciento", "cientos", "mil", "millon", "millones", "billon", "billones",
        "honderd", "duizend", "miljoen", "miljard", "biljoen",
        "sto", "tysiąc", "tysiące", "tysięcy", "milion", "miliony", "milionów", "miliard", "miliardy", "miliardów",
    ]

    // MARK: - Clock times and years

    /// The "oh" in "eleven oh five" and "nineteen oh five".
    static func isSpokenZero(_ word: String) -> Bool {
        word == "oh" || word == "o"
    }

    /// - Parameter hasSpokenZero: Whether "oh" stands in front of the minute, as in "eleven oh five".
    static func isHourAndMinute(
        _ hour: Int,
        _ minute: Int,
        hasSpokenZero: Bool,
        _ around: NumberWordSurroundings,
        valueOf: (String) -> Int?
    ) -> Bool {
        guard (1...12).contains(hour), (hasSpokenZero ? 1...9 : 10...59).contains(minute) else { return false }
        if isBeforeHalfOfDay(around) { return true }
        let numberAfterNext = around.afterNext.flatMap(valueOf)
        switch around.next {
        case "by":
            // "at two ten by twelve inches"
            return numberAfterNext == nil
        case "for":
            // "at seven thirty for eight people", but not "at two fifty for two bottles" or "at two fifty for a coffee"
            if minute == 30, let numberAfterNext { return numberAfterNext > 1 }
            return [15, 30, 45].contains(minute)
                && around.afterNext.map(["breakfast", "brunch", "lunch", "dinner"].contains) == true
        default:
            return standsAlone(around)
        }
    }

    /// "at one thirty", "five fifteen pm", but not "at two fifty a share" or "priced at five fifty".
    static func isClockTime(_ around: NumberWordSurroundings) -> Bool {
        if isBeforeHalfOfDay(around) { return true }
        guard let previous = around.previous, !isAmount(around) else { return false }
        if around.endsRangeFromHour { return true }
        // "at one thirty or two fifteen", "from nine thirty until eleven fifteen"
        if around.beforePreviousIsClockTime, ["and", "or", "to", "until", "till"].contains(previous) { return true }
        if ["at", "by", "until", "till"].contains(previous) { return !around.beforePreviousIsNumber }
        // "we arrived around nine twenty", but not "he weighs around two thirty"
        return previous == "around" && around.beforePrevious.map(verbsBeforeClockTime.contains) == true
    }

    /// "from one thirty to …"
    static func startsClockRange(_ around: NumberWordSurroundings) -> Bool {
        around.previous == "from" && !isAmount(around)
            && around.next.map(["to", "until", "till"].contains) == true
    }

    private static let verbsBeforeClockTime: Set<String> = [
        "arrive", "arrives", "arrived", "arriving", "meet", "meets", "met", "wake", "woke",
    ]

    /// "in nineteen eighty four", "June twenty twenty six", but not "in twenty twenty minute sessions".
    /// - Parameter hasSpokenZero: Whether "oh" stands in front of the year, as in "nineteen oh five".
    static func isYear(
        century: Int,
        year: Int,
        hasSpokenZero: Bool,
        _ around: NumberWordSurroundings,
        valueOf: (String) -> Int?
    ) -> Bool {
        guard (17...20).contains(century), (hasSpokenZero ? 1...9 : 10...99).contains(year),
              standsAlone(around) || around.next.map(["for", "during", "under"].contains) == true,
              isBeforeYear(year, around) else { return false }
        // "in twenty thirty or forty minutes"
        return around.next.map(["and", "or", "to", "by", "for"].contains) != true
            || around.afterNext.flatMap(valueOf) == nil
    }

    private static func isBeforeYear(_ year: Int, _ around: NumberWordSurroundings) -> Bool {
        if around.month != nil { return true }
        switch around.previous {
        case "in", "since", "year":
            return true
        case "of":
            // "the summer of nineteen sixty nine", "the end of twenty twenty six"
            return around.beforePrevious.map(wordsBeforeOfYear.contains) == true
        case "by":
            // "by twenty thirty" is also an amount or a time, "by nineteen eighty four" is not.
            return year >= 60 && !isAmount(around) && !around.beforePreviousIsNumber
        default:
            return false
        }
    }

    private static let wordsBeforeOfYear: Set<String> = [
        "spring", "summer", "autumn", "winter", "beginning", "start", "middle", "end",
        "january", "february", "april", "june", "july", "august", "september", "october", "november", "december",
    ]

    /// Whether nothing is counted: the sentence ends or goes on with a word that no number stands in front of.
    static func standsAlone(_ around: NumberWordSurroundings) -> Bool {
        around.next.map(wordsAfterClockTimeOrYear.contains) ?? true
    }

    static func isBeforeHalfOfDay(_ around: NumberWordSurroundings) -> Bool {
        around.next.map(["am", "pm"].contains) == true
    }

    /// "sold at two fifty", "up by one fifty", "prices from two fifty"
    private static func isAmount(_ around: NumberWordSurroundings) -> Bool {
        around.beforePrevious.map(precedesAmount) == true
    }

    static func precedesAmount(_ word: String) -> Bool {
        wordsBeforeAmount.contains(word)
    }

    private static let wordsBeforeAmount: Set<String> = [
        "price", "prices", "priced", "cost", "costs", "sell", "sells", "sold", "selling", "buy", "bought", "buying",
        "trade", "trades", "traded", "trading", "valued", "listed", "look", "looks", "looking", "looked", "fares", "fees", "rates",
        "up", "down", "off", "over", "under", "increase", "increased", "increases", "rise", "rises", "rose", "grew",
        "fell", "falls", "drop", "dropped", "drops", "raise", "raised", "reduced", "lowered", "went", "goes",
        "jumped", "range", "ranges", "ranging", "anywhere", "multiplied", "divided", "weight", "weighed", "capped",
    ]

    private static let wordsAfterClockTimeOrYear: Set<String> = [
        "and", "or", "but", "to", "until", "till", "on", "in", "at", "by", "with", "without", "because", "so", "if", "when",
        "while", "where", "which", "who", "that", "then", "before", "after", "since", "as", "instead", "please",
        "i", "we", "you", "he", "she", "it", "they", "there", "the", "this", "my", "our", "your", "his", "her", "their",
        "is", "was", "are", "were", "will", "would", "can", "could", "should", "had", "has", "have", "not", "just",
        "today", "tomorrow", "tonight", "yesterday", "every", "sharp",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]

    /// "acht Uhr dreißig" is a time in front of these words and at the end, "acht Uhr dreißig Leute" is not.
    static func followsGermanClockTime(_ word: String, written text: String) -> Bool {
        if wordsAfterGermanClockTime.contains(word) { return true }
        // "klingelt", "gibt", "fällt": a counted noun is capitalized, and an adjective in front of it does not end in t.
        return word.hasSuffix("t") && text.first?.isLowercase == true && !wordsInCountsEndingInT.contains(word)
    }

    /// Units and the adverbs of "dreißig gut gelaunte Gäste".
    private static let wordsInCountsEndingInT: Set<String> = [
        "prozent", "watt", "kilowatt", "megawatt", "gigawatt", "volt", "kilovolt", "cent", "punkt", "blatt",
        "bit", "kilobit", "megabit", "gigabit",
        "gut", "leicht", "schlecht", "schlicht", "echt", "recht", "fast", "meist", "weit", "direkt", "absolut",
        "komplett", "hochst", "ausserst", "bekannt", "insgesamt", "privat", "selbst",
    ]

    private static let wordsAfterGermanClockTime: Set<String> = [
        "und", "oder", "aber", "bis", "am", "an", "ab", "auf", "in", "im", "bei", "beim", "mit", "zu", "zum", "zur",
        "vor", "nach", "von", "vom", "los", "statt", "da", "dann", "wenn", "weil", "dass", "sondern", "als",
        "ich", "du", "er", "sie", "es", "wir", "ihr", "man", "der", "die", "das", "den", "dem",
        "fur", "gegen", "ohne", "durch", "um", "wegen", "trotz", "seit", "wahrend", "bevor", "nachdem", "sobald", "falls",
        "ob", "obwohl", "denn", "doch", "also", "damit", "hier", "dort", "schon", "wieder", "immer", "wo", "was", "wer",
        "ein", "eine", "einen", "einem", "einer", "kein", "keine", "keinen", "jeden", "jede", "jedes",
        "mein", "meine", "meinen", "dein", "deine", "deinen", "seine", "seinen", "unser", "unsere", "unseren",
        "mich", "mir", "dich", "dir", "uns", "euch", "sich", "ihn", "ihm", "ihnen", "alle", "alles",
        "wurde", "wurden", "hatte", "hatten", "konnte", "konnten", "wollte", "wollten", "sollte", "sollten",
        "musste", "mussten", "darf", "durfen", "will", "wollen", "gab", "ging", "gingen", "gehen", "kam", "kamen",
        "kommen", "fing", "fangen", "begann", "beginnen", "fuhr", "fuhren", "fahren", "starten", "startete", "endete",
        "fiel", "klingelte", "stand", "stehen", "rief", "traf", "trafen",
        "ist", "war", "sind", "waren", "wird", "werden", "hat", "habe", "haben", "kann", "konnen", "muss", "mussen",
        "soll", "sollen", "geht", "kommt", "beginnt", "startet", "fahrt", "treffen", "sein", "nicht", "noch",
        "heute", "morgen", "ubermorgen", "gestern", "morgens", "vormittags", "mittags", "nachmittags", "abends",
        "nachts", "fruh", "montags", "dienstags", "mittwochs", "donnerstags", "freitags", "samstags", "sonntags",
    ]

    /// "May" and "March" are also verbs, so only the capitalized form counts.
    static func isMonth(_ word: String, written text: String) -> Bool {
        englishMonths.contains(word) && (!["may", "march"].contains(word) || text.first?.isUppercase == true)
    }

    /// A word of a day, such as "first" or both words of "twenty-first".
    static func isDayOfMonth(_ word: String) -> Bool {
        daysOfMonth.contains(word)
    }

    private static let daysOfMonth: Set<String> = [
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh",
        "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth",
        "twentieth", "thirtieth", "twenty", "thirty",
    ]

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
            if around.previous == "and", !around.beforePreviousIsNumber, let scale = around.beforePrevious,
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
