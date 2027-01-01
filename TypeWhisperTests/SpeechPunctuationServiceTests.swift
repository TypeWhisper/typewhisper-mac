import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

final class SpeechPunctuationServiceTests: XCTestCase {
    private var originalNumberNormalizationMinimumValue: Any?

    override func setUp() {
        super.setUp()
        originalNumberNormalizationMinimumValue = UserDefaults.standard.object(forKey: UserDefaultsKeys.transcriptionNumberNormalizationMinimumValue)
        UserDefaults.standard.set(10, forKey: UserDefaultsKeys.transcriptionNumberNormalizationMinimumValue)
    }

    override func tearDown() {
        if let originalNumberNormalizationMinimumValue {
            UserDefaults.standard.set(originalNumberNormalizationMinimumValue, forKey: UserDefaultsKeys.transcriptionNumberNormalizationMinimumValue)
        } else {
            UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.transcriptionNumberNormalizationMinimumValue)
        }
        super.tearDown()
    }

    @MainActor
    func testRepeatedNormalizationKeepsLanguageRulesAndAliasesSeparate() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())
        for _ in 0..<3 {
            XCTAssertEqual(service.normalize(text: "ciao virgola mondo", language: "it-IT"), "ciao, mondo")
            XCTAssertEqual(service.normalize(text: "メモ 鍵かっこ開く 重要 鍵かっこ閉じる", language: "ja_JP"), "メモ「重要」")
            XCTAssertEqual(service.normalize(text: "ciao virgola mondo", language: "it"), "ciao, mondo")
            XCTAssertEqual(service.normalize(text: "unchanged", language: "unknown"), "unchanged")
        }
    }

    @MainActor
    func testLongWhitespaceRunsPreserveMixedScriptSpacing() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())
        let spaces = String(repeating: " \t\n", count: 1000)
        XCTAssertEqual(service.normalize(text: "ciao\(spaces)mondo", language: "it"), "ciao\n\nmondo")
        XCTAssertEqual(service.normalize(text: "ciao\(spaces)mondo", language: "it", mode: .selectiveFallback), "ciao\(spaces)mondo")
        XCTAssertEqual(service.normalize(text: "メモ（\(spaces)重要\(spaces)）", language: "ja"), "メモ（重要）")
        XCTAssertEqual(service.normalize(text: "確認？\(spaces)next", language: "ja"), "確認？\n\nnext")
    }

    /// Homer 1 and some other engines write paragraphs and lists themselves. A spoken mark, or a
    /// word such as "period" that only looks like one, must not join them into one line.
    @MainActor
    func testSpokenPunctuationKeepsTheLineBreaksOfTheEngine() {
        let service = SpeechPunctuationService(
            rulesLoader: PunctuationRulesLoader(bundle: Bundle(for: SpeechPunctuationService.self))
        )
        let modes: [PunctuationApplicationMode] = [.selectiveFallback, .fullFallback]
        for mode in modes {
            XCTAssertEqual(
                service.normalize(
                    text: "Sales went up exclamation mark\n\nTo do:\n- Call Paul.  \n- Send the (short) notes.",
                    language: "en",
                    mode: mode
                ),
                "Sales went up!\n\nTo do:\n- Call Paul.\n- Send the (short) notes."
            )
            // A mark attaches to the word before it, also across a line break.
            XCTAssertEqual(
                service.normalize(text: "How are you\nquestion mark\n\nopen quote Fine close quote", language: "en", mode: mode),
                "How are you?\n\n\"Fine\""
            )
        }
    }

    @MainActor
    func testBundledEnglishRulesAcceptUSAndUKTerms() {
        let service = SpeechPunctuationService(
            rulesLoader: PunctuationRulesLoader(bundle: Bundle(for: SpeechPunctuationService.self))
        )
        XCTAssertEqual(service.normalize(text: "warning exclamation point", language: "en"), "warning!")
        XCTAssertEqual(service.normalize(text: "warning exclamation mark", language: "en"), "warning!")
        XCTAssertEqual(service.normalize(text: "done period", language: "en"), "done.")
        XCTAssertEqual(service.normalize(text: "done full stop", language: "en"), "done.")
        XCTAssertEqual(
            service.normalize(text: "see open square bracket note close square bracket", language: "en"),
            "see [note]"
        )
        XCTAssertEqual(service.normalize(text: "see open bracket note close bracket", language: "en"), "see (note)")
    }

    @MainActor
    func testBundledEnglishRulesAttachSpokenQuotesAndHashOnlyWhereDictated() {
        let service = SpeechPunctuationService(
            rulesLoader: PunctuationRulesLoader(bundle: Bundle(for: SpeechPunctuationService.self))
        )
        XCTAssertEqual(
            service.normalize(text: "she said open quote hello there close quote period", language: "en"),
            "she said \"hello there\"."
        )
        XCTAssertEqual(
            service.normalize(text: "follow hashtag swift and hash sign ios", language: "en"),
            "follow #swift and #ios"
        )
        XCTAssertEqual(service.normalize(text: "follow #hashtag", language: "en"), "follow #hashtag")
        XCTAssertEqual(service.normalize(text: "follow @hashtag", language: "en"), "follow @hashtag")
        XCTAssertEqual(
            service.normalize(text: "C# is \"fine\" open quotes ok end quote", language: "en"),
            "C# is \"fine\" \"ok\""
        )
    }

    @MainActor
    private func assertFrench(
        _ cases: [(spoken: String, expected: String)],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let service = SpeechPunctuationService(
            rulesLoader: PunctuationRulesLoader(bundle: Bundle(for: SpeechPunctuationService.self))
        )
        for (spoken, expected) in cases {
            XCTAssertEqual(
                service.normalize(text: spoken, language: "fr", mode: .selectiveFallback),
                expected,
                spoken,
                file: file,
                line: line
            )
        }
    }

    @MainActor
    func testBundledVerificationScenariosMatchTheirRules() throws {
        let loader = PunctuationRulesLoader(bundle: Bundle(for: SpeechPunctuationService.self))
        let service = SpeechPunctuationService(rulesLoader: loader)
        for language in ["de", "en", "fr", "it", "ja"] {
            let ruleSet = try XCTUnwrap(loader.ruleSet(for: language), language)
            XCTAssertFalse(ruleSet.verificationScenarios.isEmpty, language)
            for scenario in ruleSet.verificationScenarios {
                XCTAssertEqual(service.normalize(text: scenario.spoken, language: language), scenario.expected)
            }
        }
    }

    @MainActor
    func testBundledFrenchRulesAcceptEngineSpellings() {
        assertFrench([
            ("Bonjour virgule merci", "Bonjour, merci"),
            ("tu viens point d'interrogation", "tu viens\u{A0}?"),
            ("tu viens Point d’interrogation", "tu viens\u{A0}?"),
            ("bravo point d’exclamation", "bravo\u{A0}!"),
            ("il pleut point virgule je reste", "il pleut\u{A0}; je reste"),
            ("il pleut point-virgule je reste", "il pleut\u{A0}; je reste"),
            ("titre deux-points exemple", "titre\u{A0}: exemple"),
            ("la liste deux points du pain", "la liste\u{A0}: du pain"),
            ("voir parenthèse ouvrante note parenthèse fermante", "voir (note)"),
            ("voir crochet ouvrant note crochet fermant", "voir [note]"),
            ("c'est terminé point final", "c'est terminé."),
        ])
    }

    /// Transcripts of Parakeet, Cohere Transcribe and Whisper for commands spoken by French voices.
    @MainActor
    func testFrenchCommandsReplaceTheMarksEnginesWriteAroundThem() {
        assertFrench([
            ("Bonjour virgule, je voulais savoir si tu viens demain point d'interrogation.",
             "Bonjour, je voulais savoir si tu viens demain\u{A0}?"),
            ("C'est une très bonne nouvelle, point d'exclamation, je suis content, point.",
             "C'est une très bonne nouvelle\u{A0}! je suis content."),
            ("C'est une très bonne nouvelle. Point d'exclamation, je suis content.",
             "C'est une très bonne nouvelle\u{A0}! je suis content."),
            ("Je suis arrivé, ouvrez la parenthèse en retard, fermez la parenthèse, point, à demain.",
             "Je suis arrivé (en retard). à demain."),
            ("Je suis arrivé ouvrir la parenthèse en retard fermer la parenthèse point à demain.",
             "Je suis arrivé (en retard). à demain."),
            ("Il a dit deux points, ouvrez les guillemets, bonjour, fermez les guillemets.",
             "Il a dit\u{A0}: «\u{A0}bonjour\u{A0}»."),
            ("Le taux est de 2,5 % virgule comme prévu.", "Le taux est de 2,5 %, comme prévu."),
            ("du pain, etc. virgule du lait", "du pain, etc., du lait"),
        ])
    }

    @MainActor
    func testFrenchOrdinaryWordsStayWords() {
        for text in [
            "C'est un point important de notre point de vue",
            "Point de vue",
            "Bonjour, point suivant",
            "au même point",
            "le rond-point est fermé",
            "c'est d’un point à l'autre",
            "le deuxième point",
            "exemple point com",
            "Il a marqué deux points hier soir",
            "Deux points importants",
            "vingt-deux points",
            "J'ai deux points à aborder",
            "il manque une virgule ici",
            "un nombre à virgule flottante",
            "c'est un point d'interrogation",
            "il a oublié le point-virgule",
            "il reste un très grand point-virgule ici",
            "un très gros point d'interrogation",
            "pour fermer la parenthèse",
            "des points et des virgules",
        ] {
            assertFrench([(text, text)])
        }
    }

    @MainActor
    func testFrenchDecimalNumbersKeepTheirSeparatorWord() {
        assertFrench([
            ("deux virgule cinq", "deux virgule cinq"),
            ("12 virgule 50 euros", "12 virgule 50 euros"),
            ("trois point six", "trois point six"),
            ("deux cents virgule cinq", "deux cents virgule cinq"),
            ("quatre-vingts point cinq", "quatre-vingts point cinq"),
            ("il reste trois virgule deux points de pourcentage", "il reste trois virgule deux points de pourcentage"),
            ("il reste trois point deux points de pourcentage", "il reste trois point deux points de pourcentage"),
            ("un très grand point-virgule virgule merci", "un très grand point-virgule, merci"),
            ("il en reste 3 virgule merci", "il en reste 3, merci"),
        ])
    }

    /// Every kept phrase stays hidden from the shorter rules and still counts as context.
    @MainActor
    func testFrenchKeepsManyPhrasesInALongText() {
        let spoken = "il reste trois virgule deux points de pourcentage et un point-virgule virgule merci point"
        let expected = "il reste trois virgule deux points de pourcentage et un point-virgule, merci."
        assertFrench([(
            Array(repeating: spoken, count: 30).joined(separator: " "),
            Array(repeating: expected, count: 30).joined(separator: " ")
        )])
    }

    @MainActor
    func testFrenchKeepsEngineSpacingBeforeMarks() {
        assertFrench([
            ("Bonjour virgule ça va ? Oui !", "Bonjour, ça va ? Oui !"),
            ("Bonjour virgule ça va\u{202F}?", "Bonjour, ça va\u{202F}?"),
            ("Bonjour virgule rendez-vous à 10:30", "Bonjour, rendez-vous à 10:30"),
            ("Bonjour virgule voir https://example.com", "Bonjour, voir https://example.com"),
            ("quoi point d'interrogation point d'exclamation", "quoi\u{A0}?!"),
        ])
    }

    @MainActor
    func testPipelineConvertsFrenchDecimalsBeforeSpokenPunctuation() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        defer { defaults.removePersistentDomain(forName: #function) }
        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(
                rulesLoader: PunctuationRulesLoader(bundle: Bundle(for: SpeechPunctuationService.self))
            ),
            punctuationStrategyResolver: PunctuationStrategyResolver(
                profileStore: DictationPunctuationProfileStore(defaults: defaults, storageKey: #function)
            )
        )

        for (spoken, normalizeNumbers, expected) in [
            ("le taux est de deux virgule cinq virgule comme prévu", true, "le taux est de 2,5, comme prévu"),
            ("le taux est de 2 virgule 5 virgule comme prévu", true, "le taux est de 2,5, comme prévu"),
            ("le taux est de deux virgule cinq virgule comme prévu", false,
             "le taux est de deux virgule cinq, comme prévu"),
        ] {
            let result = try await pipeline.process(
                text: spoken,
                context: PostProcessingContext(language: "fr"),
                dictationContext: DictationRuntimeContext(
                    engineId: "parakeet",
                    modelId: "parakeet-v3",
                    configuredLanguage: "fr",
                    detectedLanguage: nil
                ),
                normalizeNumbers: normalizeNumbers
            )
            XCTAssertEqual(result.text, expected)
        }
    }

    private func makeRulesLoader() -> PunctuationRulesLoader {
        PunctuationRulesLoader { languageCode in
            switch languageCode {
            case "it":
                return """
                {
                  "language": "it",
                  "rules": [
                    { "phrase": "punto interrogativo", "replacement": "?", "category": "punctuation" },
                    { "phrase": "punto esclamativo", "replacement": "!", "category": "punctuation" },
                    { "phrase": "aperta parentesi", "replacement": "(", "category": "brackets" },
                    { "phrase": "chiusa parentesi", "replacement": ")", "category": "brackets" },
                    { "phrase": "virgola", "replacement": ",", "category": "punctuation" }
                  ],
                  "verificationScenarios": []
                }
                """.data(using: .utf8)
            case "ja":
                return """
                {
                  "language": "ja",
                  "rules": [
                    { "phrase": "句点", "replacement": "。", "category": "punctuation" },
                    { "phrase": "読点", "replacement": "、", "category": "punctuation" },
                    { "phrase": "疑問符", "replacement": "？", "category": "punctuation" },
                    { "phrase": "コロン", "replacement": "：", "category": "punctuation" },
                    { "phrase": "セミコロン", "replacement": "；", "category": "punctuation" },
                    { "phrase": "かっこ開く", "replacement": "（", "category": "brackets" },
                    { "phrase": "かっこ閉じる", "replacement": "）", "category": "brackets" },
                    { "phrase": "鍵かっこ開く", "replacement": "「", "category": "quotes" },
                    { "phrase": "鍵かっこ閉じる", "replacement": "」", "category": "quotes" }
                  ],
                  "verificationScenarios": []
                }
                """.data(using: .utf8)
            default:
                return nil
            }
        }
    }

    @MainActor
    func testItalianParenthesesCommandsNormalizeToSymbols() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        let output = service.normalize(
            text: "ciao aperta parentesi mondo chiusa parentesi",
            language: "it"
        )

        XCTAssertEqual(output, "ciao (mondo)")
    }

    @MainActor
    func testItalianRegionalLanguageCodeUsesSameRules() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        let output = service.normalize(
            text: "ciao punto interrogativo",
            language: "it-IT"
        )

        XCTAssertEqual(output, "ciao?")
    }

    @MainActor
    func testUnsupportedOrMissingLanguageIsNoOp() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        XCTAssertEqual(service.normalize(text: "ciao aperta parentesi mondo", language: "en"), "ciao aperta parentesi mondo")
        XCTAssertEqual(service.normalize(text: "ciao aperta parentesi mondo", language: nil), "ciao aperta parentesi mondo")
    }

    @MainActor
    func testWordBoundariesPreventPartialMatches() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        let output = service.normalize(
            text: "virgolare virgola puntuale",
            language: "it"
        )

        XCTAssertEqual(output, "virgolare, puntuale")
    }

    @MainActor
    func testJapanesePunctuationCommandsRequireCommandBoundaries() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        XCTAssertEqual(
            service.normalize(text: "今日はいい天気です 句点", language: "ja"),
            "今日はいい天気です。"
        )
        XCTAssertEqual(
            service.normalize(text: "今日はいい天気です句点", language: "ja"),
            "今日はいい天気です句点"
        )
        XCTAssertEqual(
            service.normalize(text: "予約は明日ですか 疑問符", language: "ja"),
            "予約は明日ですか？"
        )
        XCTAssertEqual(
            service.normalize(text: "こんにちは 読点 よろしくお願いします", language: "ja-JP"),
            "こんにちは、よろしくお願いします"
        )
        XCTAssertEqual(
            service.normalize(text: "タイトル コロン 確認事項", language: "ja"),
            "タイトル：確認事項"
        )
        XCTAssertEqual(
            service.normalize(text: "メモ かっこ開く 重要 かっこ閉じる", language: "ja"),
            "メモ（重要）"
        )
    }

    @MainActor
    func testJapanesePunctuationCommandsRemoveRecognizerInsertedSpaces() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        XCTAssertEqual(
            service.normalize(text: "こんにちは 読点 よろしくお願いします", language: "ja"),
            "こんにちは、よろしくお願いします"
        )
        XCTAssertEqual(
            service.normalize(text: "こんにちは 読点   よろしくお願いします", language: "ja"),
            "こんにちは、よろしくお願いします"
        )
        XCTAssertEqual(
            service.normalize(text: "メモ かっこ開く 重要 かっこ閉じる", language: "ja"),
            "メモ（重要）"
        )
    }

    @MainActor
    func testJapanesePunctuationPreservesSpaceBeforeLatinText() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        XCTAssertEqual(
            service.normalize(text: "これは TypeWhisper 疑問符 next", language: "ja"),
            "これは TypeWhisper？ next"
        )
        XCTAssertEqual(
            service.normalize(text: "これは TypeWhisper 疑問符 2026", language: "ja"),
            "これは TypeWhisper？ 2026"
        )
        XCTAssertEqual(
            service.normalize(text: "これは TypeWhisper 疑問符 𠮷田さん", language: "ja"),
            "これは TypeWhisper？𠮷田さん"
        )
    }

    @MainActor
    func testJapanesePunctuationCommandsAvoidCommonWordSubstrings() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        XCTAssertEqual(
            service.normalize(text: "句点の使い方を説明します", language: "ja"),
            "句点の使い方を説明します"
        )
        XCTAssertEqual(
            service.normalize(text: "疑問符の説明を確認します", language: "ja"),
            "疑問符の説明を確認します"
        )
        XCTAssertEqual(
            service.normalize(text: "読点を入力する方法です", language: "ja"),
            "読点を入力する方法です"
        )
        XCTAssertEqual(
            service.normalize(text: "読点は文の区切りです", language: "ja"),
            "読点は文の区切りです"
        )
        XCTAssertEqual(
            service.normalize(text: "コロンの使い方を説明します", language: "ja"),
            "コロンの使い方を説明します"
        )
        XCTAssertEqual(
            service.normalize(text: "コロンを説明します", language: "ja"),
            "コロンを説明します"
        )
        XCTAssertEqual(
            service.normalize(text: "マイクロコロン", language: "ja"),
            "マイクロコロン"
        )
        XCTAssertEqual(
            service.normalize(text: "セミコロンを入力する方法です", language: "ja"),
            "セミコロンを入力する方法です"
        )
        XCTAssertEqual(
            service.normalize(text: "疑問符号の説明を確認します", language: "ja"),
            "疑問符号の説明を確認します"
        )
        XCTAssertEqual(
            service.normalize(text: "コロンビアの予定を確認します", language: "ja"),
            "コロンビアの予定を確認します"
        )
        XCTAssertEqual(
            service.normalize(text: "かっこ開く方法を説明します", language: "ja"),
            "かっこ開く方法を説明します"
        )
        XCTAssertEqual(
            service.normalize(text: "鍵かっこ閉じる方法を説明します", language: "ja"),
            "鍵かっこ閉じる方法を説明します"
        )
    }

    @MainActor
    func testJapaneseLongerBracketPhrasesTakePrecedence() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        XCTAssertEqual(
            service.normalize(text: "メモ 鍵かっこ開く 重要 鍵かっこ閉じる", language: "ja"),
            "メモ「重要」"
        )
        XCTAssertEqual(
            service.normalize(text: "メモ 鍵かっこ開く 重要 鍵かっこ閉じる", language: "ja-JP"),
            "メモ「重要」"
        )
    }

    @MainActor
    func testSpacingRulesHandleInlineAndClosingPunctuation() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        let output = service.normalize(
            text: "ciao virgola mondo punto esclamativo",
            language: "it"
        )

        XCTAssertEqual(output, "ciao, mondo!")
    }

    @MainActor
    func testSelectiveFallbackAvoidsDuplicatePunctuationWhenNativePunctuationIsAfterPhrase() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        let output = service.normalize(
            text: "come stai punto interrogativo?",
            language: "it",
            mode: .selectiveFallback
        )

        XCTAssertEqual(output, "come stai?")
    }

    @MainActor
    func testSelectiveFallbackAvoidsDuplicatePunctuationWhenNativePunctuationIsBeforePhrase() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        let output = service.normalize(
            text: "come stai? punto interrogativo",
            language: "it",
            mode: .selectiveFallback
        )

        XCTAssertEqual(output, "come stai?")
    }

    @MainActor
    func testSelectiveFallbackAvoidsDuplicateJapanesePunctuationWithASCIIEquivalents() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        XCTAssertEqual(
            service.normalize(
                text: "予約は明日ですか 疑問符?",
                language: "ja",
                mode: .selectiveFallback
            ),
            "予約は明日ですか?"
        )
        XCTAssertEqual(
            service.normalize(
                text: "予約は明日ですか? 疑問符",
                language: "ja",
                mode: .selectiveFallback
            ),
            "予約は明日ですか?"
        )
    }

    @MainActor
    func testSelectiveFallbackKeepsRepeatedExplicitPunctuationPhrases() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        let output = service.normalize(
            text: "punto interrogativo punto interrogativo",
            language: "it",
            mode: .selectiveFallback
        )

        XCTAssertEqual(output, "??")
    }

    @MainActor
    func testRemovesSpacesBeforeFullWidthPunctuationOnly() {
        let service = SpeechPunctuationService(rulesLoader: makeRulesLoader())

        XCTAssertEqual(service.removeSpacesBeforeFullWidthPunctuation(in: "明日は晴れますか ？"), "明日は晴れますか？")
        XCTAssertEqual(service.removeSpacesBeforeFullWidthPunctuation(in: "すごい\t！ 本当です　。"), "すごい！ 本当です。")
        XCTAssertEqual(service.removeSpacesBeforeFullWidthPunctuation(in: "メモ「重要 」"), "メモ「重要」")
        XCTAssertEqual(service.removeSpacesBeforeFullWidthPunctuation(in: "確認？ next ?"), "確認？ next ?")
        XCTAssertEqual(service.removeSpacesBeforeFullWidthPunctuation(in: "一行目\n？"), "一行目\n？")
    }

    @MainActor
    func testPipelineRemovesAppleSpeechSpaceBeforeJapaneseQuestionMark() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        defer { defaults.removePersistentDomain(forName: #function) }
        let profileStore = DictationPunctuationProfileStore(defaults: defaults, storageKey: #function)

        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: makeRulesLoader()),
            punctuationStrategyResolver: PunctuationStrategyResolver(profileStore: profileStore)
        )
        let dictationContext = DictationRuntimeContext(
            engineId: "speechAnalyzer",
            modelId: "ja_JP",
            configuredLanguage: "ja",
            detectedLanguage: "ja"
        )

        for override in [nil, PunctuationStrategy.nativeOnly] {
            profileStore.upsert(
                DictationPunctuationProfile(
                    engineId: "speechAnalyzer",
                    modelId: "ja_JP",
                    languageCode: "ja",
                    defaultStrategy: .automatic,
                    userOverride: override,
                    verificationState: .unknown,
                    lastVerifiedAt: nil
                )
            )

            let result = try await pipeline.process(
                text: "明日は晴れますか ？",
                context: PostProcessingContext(language: "ja"),
                dictationContext: dictationContext
            )

            XCTAssertEqual(result.text, "明日は晴れますか？", "strategy override: \(String(describing: override))")
            XCTAssertEqual(result.appliedSteps, ["Speech Punctuation"])
        }

        // Auto language detection can leave no language to resolve a strategy for.
        let unresolvedResult = try await pipeline.process(
            text: "明日は晴れますか ？",
            context: PostProcessingContext(language: nil),
            dictationContext: DictationRuntimeContext(
                engineId: "speechAnalyzer",
                modelId: "ja_JP",
                configuredLanguage: nil,
                detectedLanguage: nil
            )
        )
        XCTAssertEqual(unresolvedResult.text, "明日は晴れますか？")
    }

    @MainActor
    func testPipelineAppliesSpeechPunctuationBeforeDictionaryCorrections() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileStore = DictationPunctuationProfileStore(defaults: UserDefaults(suiteName: #function)!, storageKey: #function)
        let strategyResolver = PunctuationStrategyResolver(profileStore: profileStore)
        dictionaryService.addEntry(type: .correction, original: "(", replacement: "[", caseSensitive: true)
        dictionaryService.addEntry(type: .correction, original: ")", replacement: "]", caseSensitive: true)

        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: dictionaryService,
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: makeRulesLoader()),
            punctuationStrategyResolver: strategyResolver
        )

        let result = try await pipeline.process(
            text: "ciao aperta parentesi mondo chiusa parentesi",
            context: PostProcessingContext(language: "it"),
            dictationContext: DictationRuntimeContext(
                engineId: "parakeet",
                modelId: "parakeet-v3",
                configuredLanguage: "it",
                detectedLanguage: nil
            )
        )

        XCTAssertEqual(result.text, "ciao [mondo]")
        XCTAssertEqual(result.appliedSteps, ["Speech Punctuation", "Corrections"])
    }

    @MainActor
    func testPipelineAppliesDictionaryCorrectionsBeforeAndAfterLLMStep() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileStore = DictationPunctuationProfileStore(defaults: UserDefaults(suiteName: #function)!, storageKey: #function)
        let strategyResolver = PunctuationStrategyResolver(profileStore: profileStore)
        dictionaryService.addEntry(type: .correction, original: "dev and think", replacement: "DEVONthink")

        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: dictionaryService,
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: makeRulesLoader()),
            punctuationStrategyResolver: strategyResolver
        )

        var llmInput: String?
        let result = try await pipeline.process(
            text: "go into dev and think for me",
            context: PostProcessingContext(language: "en"),
            dictationContext: DictationRuntimeContext(
                engineId: "parakeet",
                modelId: "parakeet-v3",
                configuredLanguage: "en",
                detectedLanguage: nil
            ),
            llmHandler: { input in
                llmInput = input
                // The LLM re-punctuates and introduces a fresh misrecognition of its own.
                return input.replacingOccurrences(of: "DEVONthink for me", with: "DEVONthink, for me, in dev and think")
            },
            llmStepName: "Workflow"
        )

        XCTAssertEqual(llmInput, "go into DEVONthink for me")
        XCTAssertEqual(result.text, "go into DEVONthink, for me, in DEVONthink")
        XCTAssertEqual(result.appliedSteps, ["Corrections", "Workflow"])
    }

    @MainActor
    func testTextBeforeLLMStepIncludesPreLLMCorrectionsWithoutCountingUsage() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileStore = DictationPunctuationProfileStore(defaults: UserDefaults(suiteName: #function)!, storageKey: #function)
        let strategyResolver = PunctuationStrategyResolver(profileStore: profileStore)
        dictionaryService.addEntry(type: .correction, original: "dev and think", replacement: "DEVONthink")

        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: dictionaryService,
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: makeRulesLoader()),
            punctuationStrategyResolver: strategyResolver
        )
        let context = PostProcessingContext(language: "en")
        let dictationContext = DictationRuntimeContext(
            engineId: "parakeet",
            modelId: "parakeet-v3",
            configuredLanguage: "en",
            detectedLanguage: nil
        )

        // Segmented workflow processing prepares text during recording with this path;
        // it must match the final LLM input, or the prefix check at stop discards the work.
        let prepared = pipeline.textBeforeLLMStep(
            "go into dev and think for me",
            context: context,
            dictationContext: dictationContext,
            outputFormat: nil,
            normalizeNumbers: nil
        )
        XCTAssertEqual(dictionaryService.corrections.first?.usageCount, 0)

        var llmInput: String?
        _ = try await pipeline.process(
            text: "go into dev and think for me",
            context: context,
            dictationContext: dictationContext,
            llmHandler: { input in
                llmInput = input
                return input
            },
            llmStepName: "Workflow"
        )

        XCTAssertEqual(prepared, "go into DEVONthink for me")
        XCTAssertEqual(prepared, llmInput)
        XCTAssertEqual(dictionaryService.corrections.first?.usageCount, 1)
    }

    @MainActor
    private func makeCorrectionPipeline(
        original: String,
        replacement: String,
        isRegex: Bool = false,
        function: String = #function
    ) throws -> (pipeline: PostProcessingPipeline, dictionaryService: DictionaryService, cleanup: () -> Void) {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileStore = DictationPunctuationProfileStore(defaults: UserDefaults(suiteName: function)!, storageKey: function)
        dictionaryService.addEntry(type: .correction, original: original, replacement: replacement, isRegex: isRegex)

        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: dictionaryService,
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: makeRulesLoader()),
            punctuationStrategyResolver: PunctuationStrategyResolver(profileStore: profileStore)
        )
        return (pipeline, dictionaryService, { try? FileManager.default.removeItem(at: appSupportDirectory) })
    }

    @MainActor
    func testRegexCorrectionsRunOnlyInFinalPassIncludingSegmentPreparation() async throws {
        for (pattern, replacement, input, expected) in [
            ("github", "GitHub.com", "visit github", "visit GitHub.com"),
            (#"\bDr\b"#, "Dr.", "Dr Smith", "Dr. Smith"),
            ("$", ".", "hello", "hello.")
        ] {
            let setup = try makeCorrectionPipeline(original: pattern, replacement: replacement, isRegex: true)
            defer { setup.cleanup() }
            let context = PostProcessingContext(language: "en")
            let prepared = setup.pipeline.textBeforeLLMStep(
                input, context: context, dictationContext: nil, outputFormat: nil, normalizeNumbers: false
            )
            XCTAssertEqual(prepared, input, pattern)
            var llmInput: String?
            let result = try await setup.pipeline.process(
                text: input, context: context,
                llmHandler: { llmInput = $0; return $0 }, normalizeNumbers: false
            )
            XCTAssertEqual(llmInput, prepared, pattern)
            XCTAssertEqual(result.text, expected, pattern)
            XCTAssertEqual(setup.dictionaryService.corrections.first?.usageCount, 1)
            let direct = try await setup.pipeline.process(text: input, context: context, normalizeNumbers: false)
            XCTAssertEqual(direct.text, expected, pattern)
        }
    }

    @MainActor
    func testFinalRegexPassAlsoCorrectsMatchesIntroducedByLLM() async throws {
        let setup = try makeCorrectionPipeline(original: "github", replacement: "GitHub.com", isRegex: true)
        defer { setup.cleanup() }
        setup.dictionaryService.addEntry(type: .correction, original: "teh", replacement: "the")
        let result = try await setup.pipeline.process(
            text: "teh site", context: PostProcessingContext(language: "en"),
            llmHandler: { input in
                XCTAssertEqual(input, "the site")
                return input + " github"
            }, normalizeNumbers: false
        )
        XCTAssertEqual(result.text, "the site GitHub.com")
        XCTAssertTrue(setup.dictionaryService.corrections.allSatisfy { $0.usageCount == 1 })
    }

    @MainActor
    func testPipelineDoesNotReexpandCorrectionWhoseReplacementContainsItsOriginal() async throws {
        let setup = try makeCorrectionPipeline(original: "GitHub", replacement: "GitHub.com")
        defer { setup.cleanup() }
        let dictationContext = DictationRuntimeContext(
            engineId: "parakeet",
            modelId: "parakeet-v3",
            configuredLanguage: "en",
            detectedLanguage: nil
        )

        var llmInput: String?
        let withLLM = try await setup.pipeline.process(
            text: "Visit GitHub",
            context: PostProcessingContext(language: "en"),
            dictationContext: dictationContext,
            llmHandler: { input in
                llmInput = input
                return input
            },
            llmStepName: "Workflow"
        )
        let withoutLLM = try await setup.pipeline.process(
            text: "Visit GitHub",
            context: PostProcessingContext(language: "en"),
            dictationContext: dictationContext
        )

        XCTAssertEqual(llmInput, "Visit GitHub.com")
        XCTAssertEqual(withLLM.text, "Visit GitHub.com")
        XCTAssertEqual(withoutLLM.text, "Visit GitHub.com")
    }

    @MainActor
    func testPipelineCountsCorrectionUsageOncePerDictationAcrossBothPasses() async throws {
        let setup = try makeCorrectionPipeline(original: "dev and think", replacement: "DEVONthink")
        defer { setup.cleanup() }
        let dictationContext = DictationRuntimeContext(
            engineId: "parakeet",
            modelId: "parakeet-v3",
            configuredLanguage: "en",
            detectedLanguage: nil
        )

        // The LLM reintroduces the misrecognition, so both passes apply the correction.
        let reverted = try await setup.pipeline.process(
            text: "use dev and think",
            context: PostProcessingContext(language: "en"),
            dictationContext: dictationContext,
            llmHandler: { _ in "use dev and think" },
            llmStepName: "Workflow"
        )
        XCTAssertEqual(reverted.text, "use DEVONthink")
        XCTAssertEqual(setup.dictionaryService.corrections.first?.usageCount, 1)

        // The LLM keeps the corrected text, so only the pre-LLM pass applies; it still counts.
        let kept = try await setup.pipeline.process(
            text: "use dev and think",
            context: PostProcessingContext(language: "en"),
            dictationContext: dictationContext,
            llmHandler: { input in input },
            llmStepName: "Workflow"
        )
        XCTAssertEqual(kept.text, "use DEVONthink")
        XCTAssertEqual(setup.dictionaryService.corrections.first?.usageCount, 2)
    }

    @MainActor
    func testPipelineDoesNotReexpandCaseFoldEquivalentOriginal() async throws {
        // Case-insensitive matching finds `Strasse` inside `Straße.` although both have seven
        // characters, so the post-LLM pass must still treat the corrected text as corrected.
        let setup = try makeCorrectionPipeline(original: "Strasse", replacement: "Straße.")
        defer { setup.cleanup() }
        let dictationContext = DictationRuntimeContext(
            engineId: "parakeet",
            modelId: "parakeet-v3",
            configuredLanguage: "de",
            detectedLanguage: nil
        )

        var llmInput: String?
        let withLLM = try await setup.pipeline.process(
            text: "Die Strasse",
            context: PostProcessingContext(language: "de"),
            dictationContext: dictationContext,
            llmHandler: { input in
                llmInput = input
                return input
            },
            llmStepName: "Workflow"
        )
        let withoutLLM = try await setup.pipeline.process(
            text: "Die Strasse",
            context: PostProcessingContext(language: "de"),
            dictationContext: dictationContext
        )

        XCTAssertEqual(llmInput, "Die Straße.")
        XCTAssertEqual(withLLM.text, "Die Straße.")
        XCTAssertEqual(withoutLLM.text, "Die Straße.")
    }

    @MainActor
    func testPipelineDoesNotExpandRepeatedCharacterReplacementAcrossBothPasses() async throws {
        let setup = try makeCorrectionPipeline(original: "--", replacement: "---")
        defer { setup.cleanup() }

        let result = try await setup.pipeline.process(
            text: "a -- b -- c",
            context: PostProcessingContext(language: "en"),
            dictationContext: DictationRuntimeContext(
                engineId: "parakeet",
                modelId: "parakeet-v3",
                configuredLanguage: "en",
                detectedLanguage: nil
            ),
            llmHandler: { input in input },
            llmStepName: "Workflow"
        )

        XCTAssertEqual(result.text, "a --- b --- c")
    }

    @MainActor
    func testPreLLMCorrectionUsageIsNotCountedWhenRawFallbackIsInserted() async throws {
        let setup = try makeCorrectionPipeline(original: "dev and think", replacement: "DEVONthink")
        defer { setup.cleanup() }

        let result = try await setup.pipeline.process(
            text: "use dev and think",
            context: PostProcessingContext(language: "en"),
            dictationContext: DictationRuntimeContext(
                engineId: "parakeet",
                modelId: "parakeet-v3",
                configuredLanguage: "en",
                detectedLanguage: nil
            ),
            llmHandler: { _ in throw URLError(.badServerResponse) },
            llmStepName: "Workflow",
            llmFailureFallbackText: "use dev and think"
        )

        XCTAssertNotNil(result.fallback)
        XCTAssertEqual(result.text, "use dev and think")
        XCTAssertEqual(setup.dictionaryService.corrections.first?.usageCount, 0)
    }

    @MainActor
    func testPreLLMCorrectionUsageIsNotCountedWhenProcessingIsCancelled() async throws {
        let setup = try makeCorrectionPipeline(original: "dev and think", replacement: "DEVONthink")
        defer { setup.cleanup() }

        do {
            _ = try await setup.pipeline.process(
                text: "use dev and think",
                context: PostProcessingContext(language: "en"),
                dictationContext: DictationRuntimeContext(
                    engineId: "parakeet",
                    modelId: "parakeet-v3",
                    configuredLanguage: "en",
                    detectedLanguage: nil
                ),
                llmHandler: { _ in throw CancellationError() },
                llmStepName: "Workflow",
                llmFailureFallbackText: "use dev and think"
            )
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }

        XCTAssertEqual(setup.dictionaryService.corrections.first?.usageCount, 0)
    }

    @MainActor
    func testPipelineAppliesWhitespaceFillerCorrections() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileStore = DictationPunctuationProfileStore(defaults: UserDefaults(suiteName: #function)!, storageKey: #function)
        let strategyResolver = PunctuationStrategyResolver(profileStore: profileStore)
        dictionaryService.addEntry(type: .correction, original: "um", replacement: "")

        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: dictionaryService,
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: makeRulesLoader()),
            punctuationStrategyResolver: strategyResolver
        )

        let result = try await pipeline.process(
            text: "Um this still works",
            context: PostProcessingContext(language: "en"),
            dictationContext: DictationRuntimeContext(
                engineId: "parakeet",
                modelId: "parakeet-v3",
                configuredLanguage: "en",
                detectedLanguage: nil
            )
        )

        XCTAssertEqual(result.text, "this still works")
        XCTAssertEqual(result.appliedSteps, ["Corrections"])
    }

    @MainActor
    func testPipelineNormalizesNumbersBeforeLaterPostProcessing() async throws {
        let previousDefault = UserDefaults.standard.object(forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled)
        defer {
            if let previousDefault {
                UserDefaults.standard.set(previousDefault, forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled)
            }
        }

        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let pipeline = makePipeline(appSupportDirectory: appSupportDirectory)

        let result = try await pipeline.process(
            text: "twenty three",
            context: PostProcessingContext(language: "en"),
            dictationContext: DictationRuntimeContext(
                engineId: "mock",
                modelId: "tiny",
                configuredLanguage: "en",
                detectedLanguage: nil
            )
        )

        XCTAssertEqual(result.text, "23")
        XCTAssertEqual(result.appliedSteps, ["Number Normalization"])
    }

    @MainActor
    func testPipelineNumberNormalizationOverrideOffWinsOverGlobalOn() async throws {
        let previousDefault = UserDefaults.standard.object(forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled)
        UserDefaults.standard.set(true, forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled)
        defer {
            if let previousDefault {
                UserDefaults.standard.set(previousDefault, forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled)
            } else {
                UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled)
            }
        }

        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let pipeline = makePipeline(appSupportDirectory: appSupportDirectory)

        let result = try await pipeline.process(
            text: "twenty three",
            context: PostProcessingContext(language: "en"),
            dictationContext: DictationRuntimeContext(
                engineId: "mock",
                modelId: "tiny",
                configuredLanguage: "en",
                detectedLanguage: nil
            ),
            normalizeNumbers: false
        )

        XCTAssertEqual(result.text, "twenty three")
        XCTAssertFalse(result.appliedSteps.contains("Number Normalization"))
    }

    @MainActor
    func testPipelineReturnsRawFallbackWhenLLMProcessingFails() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let pipeline = makePipeline(appSupportDirectory: appSupportDirectory)
        let rawText = "twenty three"

        let result = try await pipeline.process(
            text: rawText,
            context: PostProcessingContext(language: "en"),
            dictationContext: DictationRuntimeContext(
                engineId: "mock",
                modelId: "tiny",
                configuredLanguage: "en",
                detectedLanguage: nil
            ),
            llmHandler: { intermediateText in
                XCTAssertEqual(intermediateText, "23")
                throw NSError(
                    domain: "PostProcessingPipelineTests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Provider unavailable"]
                )
            },
            llmStepName: "Workflow",
            normalizeNumbers: true,
            llmFailureFallbackText: rawText
        )

        XCTAssertEqual(result.text, rawText)
        XCTAssertEqual(result.appliedSteps, [])
        XCTAssertEqual(
            result.fallback,
            PostProcessingFallback(failedStep: "Workflow", reason: "Provider unavailable")
        )
    }

    @MainActor
    func testPipelineInsertsRawTranscriptWhenACustomWorkflowAnswersWithItsReasoning() async throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let pipeline = makePipeline(appSupportDirectory: directory)
        let rawText = "Could you bring the blue sail to the north pier before noon?"
        let reasoning = String(repeating: "I should review the glossary first. ", count: 75)
        let workflow = Workflow(
            name: "Edit prose", template: .custom, trigger: .manual(),
            behavior: WorkflowBehavior(settings: ["instruction": "You edit my dictated text."])
        )
        let service = WorkflowTextProcessingService(
            promptProcessor: { _, _, _, _, _ in reasoning },
            appleTranslator: nil
        )

        let result = try await pipeline.process(
            text: rawText,
            context: PostProcessingContext(language: "en"),
            llmHandler: { text in try await service.process(workflow: workflow, text: text) },
            llmStepName: "Workflow",
            normalizeNumbers: false,
            llmFailureFallbackText: rawText
        )

        XCTAssertEqual(result.text, rawText)
        XCTAssertEqual(
            result.fallback,
            PostProcessingFallback(
                failedStep: "Workflow",
                reason: WorkflowOutputCheck.Failure.tooLong.localizedDescription
            )
        )
    }

    @MainActor
    func testPipelineDoesNotTreatCancellationAsRawFallback() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let pipeline = makePipeline(appSupportDirectory: appSupportDirectory)

        do {
            _ = try await pipeline.process(
                text: "Keep this text",
                context: PostProcessingContext(language: "en"),
                llmHandler: { _ in throw CancellationError() },
                llmStepName: "Workflow",
                llmFailureFallbackText: "Keep this text"
            )
            XCTFail("Expected cancellation to propagate")
        } catch is CancellationError {
            // Expected: cancellation must not continue into text insertion.
        }
    }

    @MainActor
    func testPipelineDoesNotTreatCancelledURLErrorAsRawFallback() async throws {
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }

        let pipeline = makePipeline(appSupportDirectory: appSupportDirectory)

        do {
            _ = try await pipeline.process(
                text: "Keep this text",
                context: PostProcessingContext(language: "en"),
                llmHandler: { _ in throw URLError(.cancelled) },
                llmStepName: "Workflow",
                llmFailureFallbackText: "Keep this text"
            )
            XCTFail("Expected URL cancellation to propagate")
        } catch is CancellationError {
            // Expected: provider cancellation must not continue into text insertion.
        }
    }

    @MainActor
    private func makePipeline(appSupportDirectory: URL) -> PostProcessingPipeline {
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileStore = DictationPunctuationProfileStore(defaults: UserDefaults(suiteName: #function)!, storageKey: #function)
        return PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: makeRulesLoader()),
            punctuationStrategyResolver: PunctuationStrategyResolver(profileStore: profileStore)
        )
    }
}
