import XCTest
@testable import TypeWhisper

final class NumberWordNormalizerTests: XCTestCase {
    /// The list is shared with the Windows and Linux apps, which keep a copy of it. `expected` applies when every number is
    /// converted, `expectedFromTen` with the default setting when it differs.
    private struct SharedCase: Decodable {
        let languages: [String]
        let text: String
        let expected: String
        let expectedFromTen: String?

        var valueFromTen: String { expectedFromTen ?? expected }
    }

    func testSharedCasesConvertNumbersAndKeepOrdinaryWords() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/NumberWords/number-words.json")
        let cases = try JSONDecoder().decode([SharedCase].self, from: Data(contentsOf: url))
        XCTAssertGreaterThan(cases.count, 250)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: #function))
        defer { defaults.removePersistentDomain(forName: #function) }
        for (minimumValue, expectation) in [(0, \SharedCase.expected), (10, \SharedCase.valueFromTen)] {
            defaults.set(minimumValue, forKey: UserDefaultsKeys.transcriptionNumberNormalizationMinimumValue)
            for sharedCase in cases {
                let result = sharedCase.languages.count == 1
                    ? NumberWordNormalizer.normalize(
                        text: sharedCase.text,
                        language: sharedCase.languages[0],
                        minimumValue: minimumValue
                    )
                    : TranscriptionNormalizationService.normalizeText(
                        sharedCase.text,
                        languages: sharedCase.languages,
                        defaults: defaults
                    )
                XCTAssertEqual(
                    result,
                    sharedCase[keyPath: expectation],
                    "\(sharedCase.languages), from \(minimumValue): \(sharedCase.text)"
                )
            }
        }
    }

    /// Every number up to 3000, written out by the system, must still convert.
    func testSpelledOutNumbersConvertInEveryLatinLanguage() throws {
        // On their own these are pronouns, articles or adjectives, or the Polish parser leaves them to English.
        let kept = ["en": [1], "de": [1], "fr": [1, 9], "es": [1], "nl": [1], "pl": [0, 1]]
        for (language, keptValues) in kept {
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: language)
            formatter.numberStyle = .spellOut
            for value in Array(0...3_000) + [12_345, 200_000, 1_002_003] where !keptValues.contains(value) {
                let words = try XCTUnwrap(formatter.string(from: NSNumber(value: value)))
                    .replacingOccurrences(of: "\u{AD}", with: "")
                XCTAssertEqual(NumberWordNormalizer.normalize(text: words, language: language), "\(value)", words)
            }
        }
    }

    func testNumbersOnSeparateLinesStaySeparate() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "eleven\ntwelve", language: "en"), "11\n12")
    }

    func testClockTimesFollowTheThresholdOfTheirWordsAndYearsAlwaysConvert() {
        for (text, expected) in [
            ("at one thirty", "at one thirty"),
            ("at eleven oh five", "at eleven oh five"),
            ("in nineteen eighty four", "in 1984"),
            ("in nineteen oh five", "in 1905"),
        ] {
            XCTAssertEqual(NumberWordNormalizer.normalize(text: text, language: "en", minimumValue: 100), expected)
        }
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "um acht Uhr dreißig", language: "de", minimumValue: 100),
            "um acht Uhr dreißig"
        )
    }

    func testClockTimesEndAtALineBreak() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "at one\nthirty", language: "en"), "at one\n30")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "um acht Uhr\ndreißig", language: "de"), "um 8 Uhr\n30")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "at eleven\noh five", language: "en"), "at 11\noh 5")
    }

    func testMinimumTenPreservesSmallNumbersAndConvertsWholeExpressions() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "I was talking to one of my clients about four hundred ninety seven files", language: "en", minimumValue: 10),
            "I was talking to one of my clients about 497 files"
        )
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "Zero, Three, nine, ten, eleven", language: "en", minimumValue: 10),
            "Zero, Three, nine, 10, 11"
        )
    }

    func testMinimumHundredPreservesEntireExpressionAndOriginalSeparators() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "Twenty-Three, ninety\nnine, one hundred, one hundred and one", language: "en", minimumValue: 100),
            "Twenty-Three, ninety\nnine, 100, 101"
        )
    }

    func testThresholdAppliesToMagnitudeAndOrdinals() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "minus nine, minus ten, negative one hundred", language: "en", minimumValue: 10),
            "minus nine, -10, -100"
        )
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "fourth, ninth, tenth, twenty-first", language: "en", minimumValue: 10),
            "fourth, ninth, 10th, 21st"
        )
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "twenty-first, one hundred first", language: "en", minimumValue: 100),
            "twenty-first, 101st"
        )
    }

    func testThresholdPreservesDigitSequencesAndTheirLeadingZeros() {
        for (spoken, expected) in [
            ("zero zero zero one", "0001"),
            ("zero zero zero zero", "0000"),
            ("four oh oh two", "4002"),
            ("one two three", "one two three")
        ] {
            XCTAssertEqual(NumberWordNormalizer.normalize(text: spoken, language: "en", minimumValue: 100), expected)
        }
    }

    func testThresholdKeepsDecimalsNormalizedAcrossLanguages() {
        for (language, spoken, expected) in [
            ("en", "minus two point five", "-2.5"),
            ("de", "minus zwei komma fünf", "-2,5"),
            ("fr", "deux virgule cinq", "2,5"),
            ("fr", "3 point 14", "3.14"),
            ("fr", "3 virgule 14", "3,14"),
            ("es", "dos coma cinco", "2,5"),
            ("nl", "twee komma vijf", "2,5"),
            ("zh", "二点五", "2.5"),
            ("ja", "二点五", "2.5")
        ] {
            XCTAssertEqual(NumberWordNormalizer.normalize(text: spoken, language: language, minimumValue: 100), expected, language)
        }
    }

    func testThresholdAcrossSupportedLanguages() {
        for (language, spoken, expected) in [
            ("de", "drei, neun, zehn, siebenundneunzig", "drei, neun, 10, 97"),
            ("fr", "trois, neuf, dix", "trois, neuf, 10"),
            ("es", "tres, nueve, diez", "tres, nueve, 10"),
            ("nl", "drie, negen, tien", "drie, negen, 10"),
            ("zh", "三，九，十", "三，九，10"),
            ("ja", "三、九、十", "三、九、10")
        ] {
            XCTAssertEqual(NumberWordNormalizer.normalize(text: spoken, language: language, minimumValue: 10), expected, language)
        }
    }

    func testAlwaysConvertsSmallNumbersAndThresholdLeavesExistingDigitsAlone() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "zero, three, minus nine", language: "en", minimumValue: 0), "0, 3, -9")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1 of my clients, 3rd, -2.5, 0001", language: "en", minimumValue: 100), "1 of my clients, 3rd, -2.5, 0001")
    }

    func testEnglishSimpleNumbersNormalizeToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "I have two questions", language: "en"), "I have 2 questions")
    }

    func testGermanSimpleNumbersNormalizeToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "ich habe zwei Fragen", language: "de"), "ich habe 2 Fragen")
    }

    func testEnglishCompoundNumberNormalizesToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty three files", language: "en"), "23 files")
    }

    func testGermanCompoundNumberNormalizesToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "dreiundzwanzig Dateien", language: "de"), "23 Dateien")
    }

    func testEnglishScaleNumberNormalizesToDigits() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "one thousand two hundred thirty four", language: "en"),
            "1234"
        )
    }

    func testGermanScaleNumberNormalizesToDigits() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "eintausendzweihundertvierunddreißig", language: "de"),
            "1234"
        )
    }

    func testGermanMillionenWithoutNumberWordStaysAWord() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "erreichte 200 Millionen Euro", language: "de"),
            "erreichte 200 Millionen Euro"
        )
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "Millionen Menschen", language: "de"), "Millionen Menschen")
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "zweihundert Millionen Euro", language: "de"),
            "200000000 Euro"
        )
    }

    func testEnglishNegativeDecimalNormalizesToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "minus two point five", language: "en"), "-2.5")
    }

    func testEnglishAndSeparatorDoesNotMergeIndependentNumbers() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "two and three", language: "en"), "2 and 3")
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "between two and three minutes", language: "en"),
            "between 2 and 3 minutes"
        )
    }

    func testEnglishHundredAndScaleAndStillNormalize() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "one hundred and twenty three", language: "en"),
            "123"
        )
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "one thousand and five", language: "en"),
            "1005"
        )
    }

    func testEnglishCompoundOrdinalNormalizesToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty eighth", language: "en"), "28th")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "thirty first", language: "en"), "31st")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "forty second", language: "en"), "42nd")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty third", language: "en"), "23rd")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty-third", language: "en"), "23rd")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "one hundred first", language: "en"), "101st")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "one hundred twenty first", language: "en"), "121st")
    }

    func testEnglishStandaloneOrdinalNormalizesToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "eighth", language: "en"), "8th")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twelfth", language: "en"), "12th")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twentieth", language: "en"), "20th")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "thirtieth", language: "en"), "30th")
    }

    func testEnglishOrdinalSuffixSelection() {
        // st/nd/rd come from compounds; the th-exception (11–13) from teen ordinals.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty first", language: "en"), "21st")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty second", language: "en"), "22nd")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty third", language: "en"), "23rd")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "fourth", language: "en"), "4th")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "eleventh", language: "en"), "11th")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twelfth", language: "en"), "12th")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "thirteenth", language: "en"), "13th")
    }

    func testEnglishBareFirstSecondThirdAreLeftUnchanged() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "first", language: "en"), "first")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "second", language: "en"), "second")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "third", language: "en"), "third")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "first, let's start", language: "en"), "first, let's start")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "wait a second", language: "en"), "wait a second")
    }

    func testEnglishOrdinalWithinSentenceNormalizesToDigits() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "the thirty first of May", language: "en"),
            "the 31st of May"
        )
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "every twenty fourth hour", language: "en"),
            "every 24th hour"
        )
    }

    func testEnglishOrdinalDigitOutputIsIdempotent() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "28th", language: "en"), "28th")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "the 31st of May", language: "en"), "the 31st of May")
    }

    func testEnglishDigitSequenceJoinsBareSingleDigits() {
        // A run of four or more bare single digits is read as one sequence
        // (phone numbers, PINs, codes, digit-by-digit years) instead of the
        // spaced individual digits the cardinal path would emit.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "one nine eight four", language: "en"), "1984")
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "my pin is one two three four", language: "en"),
            "my pin is 1234"
        )
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "call five five five one two one two now", language: "en"),
            "call 5551212 now"
        )
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "one two three four dogs", language: "en"), "1234 dogs")
    }

    func testEnglishDigitSequenceReadsOhAsZeroWhenFlanked() {
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "five five five oh one two three", language: "en"),
            "5550123"
        )
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "four oh oh two", language: "en"), "4002")
        // A leading zero is preserved because the run is emitted as written.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "zero one two three", language: "en"), "0123")
    }

    func testEnglishShortDigitRunsStaySplit() {
        // Below the four-digit threshold, dictated counting must not collapse.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "one two three", language: "en"), "1 2 3")
        // "oh" is only zero when flanked by digits inside a qualifying run;
        // a short run that is no clock time keeps all its words.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "four oh two", language: "en"), "four oh two")
    }

    func testEnglishDigitSequenceDoesNotDisturbCardinalsOrOrdinals() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "one hundred", language: "en"), "100")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "two thousand", language: "en"), "2000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty third", language: "en"), "23rd")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "two point five", language: "en"), "2.5")
    }

    func testEnglishDigitSequenceOutputIsIdempotent() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1984", language: "en"), "1984")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "5550123", language: "en"), "5550123")
    }

    func testGermanNegativeDecimalNormalizesToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "minus zwei komma fünf", language: "de"), "-2,5")
    }

    func testFrenchNumbersNormalizeToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "J'ai deux questions", language: "fr"), "J'ai 2 questions")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "vingt trois fichiers", language: "fr"), "23 fichiers")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "mille deux cent trente quatre", language: "fr"), "1234")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "moins deux virgule cinq", language: "fr"), "-2,5")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "trois point six", language: "fr"), "3.6")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "moins trois point six", language: "fr"), "-3.6")
    }

    func testFrenchDigitPointDecimalsNormalizeToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "3 point 6", language: "fr"), "3.6")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "2 point 75", language: "fr"), "2.75")
        XCTAssertEqual(
            NumberWordNormalizer.normalize(text: "la valeur est 3 point 6 aujourd'hui", language: "fr"),
            "la valeur est 3.6 aujourd'hui"
        )
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "3 Point 6", language: "fr"), "3.6")
    }

    func testFrenchPointIsPreservedOutsideDigitDecimals() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "point final", language: "fr"), "point final")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "au point du jour", language: "fr"), "au point du jour")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "3 point final", language: "fr"), "3 point final")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "3 point 6", language: "en"), "3 point 6")
    }

    func testFrenchArticleOneIsPreservedOutsideClearNumberConstructs() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "j'ai un problème", language: "fr"), "j'ai un problème")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "un million de lignes", language: "fr"), "1000000 de lignes")
    }

    func testSpanishNumbersNormalizeToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "tengo dos preguntas", language: "es"), "tengo 2 preguntas")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "veintitrés archivos", language: "es"), "23 archivos")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "veinte y tres archivos", language: "es"), "23 archivos")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "mil doscientos treinta y cuatro", language: "es"), "1234")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "menos dos coma cinco", language: "es"), "-2,5")
    }

    func testSpanishArticleOneIsPreservedOutsideClearNumberConstructs() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "tengo un problema", language: "es"), "tengo un problema")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "un millón de filas", language: "es"), "1000000 de filas")
    }

    func testDutchNumbersNormalizeToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "ik heb twee vragen", language: "nl"), "ik heb 2 vragen")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "drieëntwintig bestanden", language: "nl"), "23 bestanden")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twee en twintig bestanden", language: "nl"), "22 bestanden")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "duizend tweehonderd vierendertig", language: "nl"), "1234")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "driehonderdvijfendertig", language: "nl"), "335")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "min twee komma vijf", language: "nl"), "-2,5")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "minus een komma vijf", language: "nl"), "-1,5")
    }

    func testDutchArticleOneIsPreservedOutsideClearNumberConstructs() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "ik heb een probleem", language: "nl"), "ik heb een probleem")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "een miljoen regels", language: "nl"), "1000000 regels")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "een komma vijf seconden", language: "nl"), "1,5 seconden")
    }

    func testPolishNumbersNormalizeToDigits() {
        for (spoken, expected) in [
            ("mam dziesięć plików", "mam 10 plików"),
            ("dwadzieścia trzy", "23"),
            ("sto dwadzieścia", "120"),
            ("tysiąc", "1000"),
            ("dwa tysiące pięćset", "2500"),
            ("Dziewiętnaście, dwieście, milion", "19, 200, 1000000"),
            ("dwa przecinek pięć", "2,5"),
            ("dwa przecinek dwadzieścia pięć", "2,25"),
            ("trzy przecinek czternaście", "3,14"),
            ("zero przecinek zero pięć", "0,05"),
            ("zero przecinek zero dwadzieścia pięć", "0,025"),
            ("minus jeden przecinek pięć", "-1,5")
        ] {
            XCTAssertEqual(NumberWordNormalizer.normalize(text: spoken, language: "pl"), expected, spoken)
        }
    }

    func testPolishKeepsDeclinedFormsLoneOneOrZeroAndPluralScales() {
        for text in [
            "dla dziesięciu osób",
            "jeden z nich",
            "tysiące ludzi",
            "piec jest gorący",
            "zero błędów"
        ] {
            XCTAssertEqual(NumberWordNormalizer.normalize(text: text, language: "pl"), text)
        }
    }

    func testChineseHanNumbersNormalizeToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "我有二十三个文件", language: "zh"), "我有23个文件")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一千二百三十四", language: "zh"), "1234")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "负二点五", language: "zh"), "-2.5")
    }

    func testChineseMixedASCIIDigitsAndLargeUnitsNormalize() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "10万", language: "zh"), "100000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "100万", language: "zh"), "1000000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1億", language: "zh"), "100000000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1万2千", language: "zh"), "12000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "十萬", language: "zh"), "100000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "負二點五", language: "zh"), "-2.5")
    }

    func testChineseSpokenTailNumbersNormalize() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一萬五", language: "zh"), "15000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "兩萬三", language: "zh"), "23000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "千二", language: "zh"), "1200")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一百二", language: "zh"), "120")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一百零二", language: "zh"), "102")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一千零二", language: "zh"), "1002")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一千二百三十四", language: "zh"), "1234")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一萬五千", language: "zh"), "15000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一萬零五", language: "zh"), "10005")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一萬零二", language: "zh"), "10002")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1万5", language: "zh"), "15000")
    }

    func testChineseSpokenTailDoesNotScaleMultiDigitTails() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1万05", language: "zh"), "10005")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1万005", language: "zh"), "10005")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1万2345", language: "zh"), "12345")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1万23", language: "zh"), "10023")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "2千345", language: "zh"), "2345")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "10万5", language: "zh"), "105000")
    }

    func testChineseHanNumberOverflowIsPreserved() {
        let oversized = "万9223372036854775807"
        XCTAssertEqual(NumberWordNormalizer.normalize(text: oversized, language: "zh"), oversized)
        let overflowingUnit = "9223372036854775807万"
        XCTAssertEqual(NumberWordNormalizer.normalize(text: overflowingUnit, language: "zh"), overflowingUnit)
        let overflowingLargeUnit = "922337203685477580億"
        XCTAssertEqual(NumberWordNormalizer.normalize(text: overflowingLargeUnit, language: "zh"), overflowingLargeUnit)
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "10万", language: "zh"), "100000")
    }

    func testChineseAscendingLargeUnitsComposeMultiplicatively() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1万亿", language: "zh"), "1000000000000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一万亿", language: "zh"), "1000000000000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "万亿", language: "zh"), "1000000000000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一万二千亿", language: "zh"), "1200000000000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一千二百万亿", language: "zh"), "1200000000000000")
        // Descending large units stay additive.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1亿2万", language: "zh"), "100020000")
    }

    func testChineseLexicalWordsStayIntactBeforeASCIIDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "万一5个人都来了", language: "zh"), "万一5个人都来了")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "萬一5個人都來了", language: "zh"), "萬一5個人都來了")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "萬能5", language: "zh"), "萬能5")
        // Mixed numerals that do not form lexical words keep merging.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1万5", language: "zh"), "15000")
        // Numerals after a protected lexical word still merge and normalize.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "万一5个人，10万", language: "zh"), "万一5个人，100000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "萬一5個人，10萬", language: "zh"), "萬一5個人，100000")
    }

    func testChineseCountLabelSuffixesStillNormalize() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "总数一百", language: "zh"), "总数100")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "總數一百", language: "zh"), "總數100")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "人数三千", language: "zh"), "人数3000")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "訂單數兩千", language: "zh"), "訂單數2000")
        // Genuine approximations of bare units stay unchanged.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "數百", language: "zh"), "數百")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "數千", language: "zh"), "數千")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "幾千", language: "zh"), "幾千")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "上百", language: "zh"), "上百")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "成千上萬", language: "zh"), "成千上萬")
        // 上 and 成 only approximate with 百, 千 and 万; before 十 they end
        // ordinary words and the number still normalizes.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "完成十项任务", language: "zh"), "完成10项任务")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "分成十组", language: "zh"), "分成10组")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "楼上十个人", language: "zh"), "楼上10个人")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "加上十块", language: "zh"), "加上10块")
    }

    func testChineseDecimalsBeforeLargeUnitsStayUnchanged() {
        // The Han parser cannot represent fractional unit scaling, so leave
        // the decimal text unchanged instead of producing a wrong value.
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.5万元", language: "zh"), "1.5万元")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.五万元", language: "zh"), "1.五万元")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.五万", language: "zh"), "1.五万")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.二五萬億", language: "zh"), "1.二五萬億")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.2千円", language: "ja"), "1.2千円")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "2.3亿", language: "zh"), "2.3亿")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "2.三亿", language: "zh"), "2.三亿")
    }

    func testHanNumberedListPrefixDoesNotBlockUnitFirstNumerals() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.十个人", language: "zh"), "1.10个人")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.十個人", language: "zh"), "1.10個人")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "2.百名參與者", language: "zh"), "2.100名參與者")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.十人", language: "ja"), "1.10人")
    }

    func testHanNumberedListPrefixDoesNotBlockDigitFirstNumerals() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.二十個人", language: "zh"), "1.20個人")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "2.兩百名參與者", language: "zh"), "2.200名參與者")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "3.一萬二千人", language: "zh"), "3.12000人")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.二十人", language: "ja"), "1.20人")
    }

    func testHanDecimalAfterPeriodDoesNotCreateAnExtraDecimalPoint() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.二點五公尺", language: "zh"), "1.二點五公尺")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1.十点五公尺", language: "zh"), "1.十点五公尺")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "1. 二點五公尺", language: "zh"), "1. 2.5公尺")
    }

    func testChineseUnitCharactersInsideWordsArePreserved() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "萬能", language: "zh"), "萬能")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "万能", language: "zh"), "万能")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "幾千", language: "zh"), "幾千")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "几千", language: "zh"), "几千")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "數千", language: "zh"), "數千")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "幾千萬", language: "zh"), "幾千萬")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "數百", language: "zh"), "數百")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "成千上萬", language: "zh"), "成千上萬")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "百姓", language: "zh"), "百姓")
    }

    func testChineseNumberNormalizationOutputIsIdempotent() {
        for text in [
            "10万", "100万", "1億", "1万2千",
            "一萬五", "兩萬三", "千二", "一萬零五",
            "萬能", "幾千", "幾千萬", "成千上萬",
        ] {
            let once = NumberWordNormalizer.normalize(text: text, language: "zh")
            XCTAssertEqual(
                NumberWordNormalizer.normalize(text: once, language: "zh"),
                once,
                text
            )
        }
    }

    func testJapaneseHanNumbersNormalizeToDigits() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "二十三個のファイル", language: "ja"), "23個のファイル")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "千二百三十四", language: "ja"), "1234")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "千二", language: "ja"), "1002")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "負二点五", language: "ja"), "-2.5")
    }

    func testJapaneseSingleKanjiInWordsIsPreserved() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "一緒に行く", language: "ja"), "一緒に行く")
    }

    func testUnsupportedLanguageIsNoOp() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "twenty three", language: "it"), "twenty three")
    }

    func testAlreadyDigitTextIsNoOp() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "I have 23 files", language: "en"), "I have 23 files")
    }

    func testGermanArticleOneIsPreservedOutsideClearNumberConstructs() {
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "ich habe ein Problem", language: "de"), "ich habe ein Problem")
        XCTAssertEqual(NumberWordNormalizer.normalize(text: "ein hundert Euro", language: "de"), "100 Euro")
    }

    func testGermanNormalizeWordFoldsCaseUmlautsSharpSAndLigatures() {
        for (word, expected) in [
            ("ZWANZIG", "zwanzig"),
            ("Zwölf", "zwolf"),
            ("FÜNF", "funf"),
            ("fu\u{308}nf", "funf"),
            ("Dreißig", "dreissig"),
            ("DREIẞIG", "dreissig"),
            ("DREISSIG", "dreissig"),
            ("İ", "i"),
            ("ı", "ı"),
            ("ﬁ", "fi")
        ] {
            XCTAssertEqual(GermanNumberWordParser.normalizeWord(word), expected, word)
        }
    }

    func testEnglishNormalizeWordFoldsCaseDiacriticsAndLigatures() {
        for (word, expected) in [
            ("TWENTY", "twenty"),
            ("Twenty", "twenty"),
            ("naïve", "naive"),
            ("İ", "i"),
            ("ı", "ı"),
            ("ﬁ", "fi"),
            ("ﬀ", "ff")
        ] {
            XCTAssertEqual(EnglishNumberWordParser.normalizeWord(word), expected, word)
        }
    }

    func testUppercaseAndNonASCIINumberWordsNormalize() {
        for (language, spoken, expected) in [
            ("de", "ZWÖLF Stühle", "12 Stühle"),
            ("de", "Dreißig Tage und DREISSIG Nächte", "30 Tage und 30 Nächte"),
            ("de", "fünfundzwanzig Äpfel", "25 Äpfel"),
            ("de", "fu\u{308}nf Euro", "5 Euro"),
            ("de", "Einhundert\r\nDateien", "100\r\nDateien"),
            ("de", "İch habe zwei Fragen", "İch habe 2 Fragen"),
            ("en", "TWENTY FIVE chairs", "25 chairs"),
            ("en", "ﬁve hundred", "500"),
            ("en", "naïve twenty one", "naïve 21")
        ] {
            XCTAssertEqual(NumberWordNormalizer.normalize(text: spoken, language: language), expected, spoken)
        }
    }
}
