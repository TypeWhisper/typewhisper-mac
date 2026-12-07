import XCTest
import TypeWhisperPluginSDK
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import Qwen3Plugin

final class Qwen3PluginTests: XCTestCase {
    func testChunkTranscriberProcessesEveryChunkWithAnIndependentTokenBudget() throws {
        let chunks = Array(0..<24)
        var generatedChunks: [Int] = []

        let result = try QwenChunkTranscriber.transcribe(
            primaryChunks: chunks,
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { _ in
                XCTFail("Fallback should not run for complete primary chunks")
                return []
            },
            generatePrimary: { chunk in
                generatedChunks.append(chunk)
                return QwenChunkGeneration(
                    text: "chunk-\(chunk)",
                    language: "Chinese",
                    generatedTokenCount: 100
                )
            },
            generateFallback: { _ in
                XCTFail("Fallback should not run for complete primary chunks")
                return QwenChunkGeneration(text: "", language: nil, generatedTokenCount: 0)
            }
        )

        // The cumulative 2,400 generated tokens exceed the old shared 2,048-token cap.
        XCTAssertEqual(generatedChunks, chunks)
        XCTAssertEqual(result.text, chunks.map { "chunk-\($0)" }.joined(separator: " "))
        XCTAssertEqual(result.language, "Chinese")
    }

    func testChunkTranscriberRetriesCappedPrimaryChunkWithSmallerFallbackChunks() throws {
        let result = try QwenChunkTranscriber.transcribe(
            primaryChunks: [1],
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { _ in [10, 11] },
            generatePrimary: { _ in
                QwenChunkGeneration(
                    text: "partial primary",
                    language: "Chinese",
                    generatedTokenCount: 2_048
                )
            },
            generateFallback: { chunk in
                QwenChunkGeneration(
                    text: "fallback-\(chunk)",
                    language: "Chinese",
                    generatedTokenCount: 100
                )
            }
        )

        XCTAssertEqual(result.text, "fallback-10 fallback-11")
        XCTAssertEqual(result.language, "Chinese")
    }

    func testChunkTranscriberReportsIncompleteWhenFallbackAlsoHitsTokenLimit() {
        XCTAssertThrowsError(
            try QwenChunkTranscriber.transcribe(
                primaryChunks: [1],
                primaryTokenLimit: 2_048,
                fallbackTokenLimit: 1_536,
                makeFallbackChunks: { _ in [10] },
                generatePrimary: { _ in
                    QwenChunkGeneration(
                        text: "partial primary",
                        language: "Chinese",
                        generatedTokenCount: 2_048
                    )
                },
                generateFallback: { _ in
                    QwenChunkGeneration(
                        text: "partial fallback",
                        language: "Chinese",
                        generatedTokenCount: 1_536
                    )
                }
            )
        ) { error in
            XCTAssertEqual(error as? QwenChunkTranscriptionError, .incomplete)
        }
    }

    func testChunkTranscriberReportsIncompleteWhenLoopedPrimaryFallbackHitsTokenLimit() {
        let loopedPrimary = Array(repeating: "loop", count: 16).joined(separator: " ")
        XCTAssertTrue(QwenTranscriptGuard.isLikelyLooped(loopedPrimary))

        XCTAssertThrowsError(
            try QwenChunkTranscriber.transcribe(
                primaryChunks: [1],
                primaryTokenLimit: 2_048,
                fallbackTokenLimit: 1_536,
                makeFallbackChunks: { _ in [10] },
                generatePrimary: { _ in
                    QwenChunkGeneration(
                        text: loopedPrimary,
                        language: "Chinese",
                        generatedTokenCount: 100
                    )
                },
                generateFallback: { _ in
                    QwenChunkGeneration(
                        text: "partial fallback",
                        language: "Chinese",
                        generatedTokenCount: 1_536
                    )
                }
            )
        ) { error in
            XCTAssertEqual(error as? QwenChunkTranscriptionError, .incomplete)
        }
    }

    func testChunkTranscriberRetriesChunkCutShortAfterItsFirstWordAndDropsTrailingAh() throws {
        // #2127: a 35 s French dictation came back as "j'aimerais Ah.", the first word of the
        // 30 s chunk plus a hesitation sound for the 5 s rest.
        var fallbackChunks: [Int] = []

        let result = try QwenChunkTranscriber.transcribe(
            primaryChunks: [1, 2],
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { chunk in [chunk * 10, chunk * 10 + 1] },
            speechSeconds: { chunk in chunk == 1 ? 24 : 1.5 },
            generatePrimary: { chunk in
                QwenChunkGeneration(
                    text: chunk == 1 ? "j'aimerais" : "Ah.",
                    language: "French",
                    generatedTokenCount: 4
                )
            },
            generateFallback: { chunk in
                fallbackChunks.append(chunk)
                return QwenChunkGeneration(
                    text: "j'aimerais que la partie \(chunk) soit transcrite en entier.",
                    language: "French",
                    generatedTokenCount: 20
                )
            }
        )

        XCTAssertEqual(fallbackChunks, [10, 11])
        XCTAssertEqual(
            result.text,
            "j'aimerais que la partie 10 soit transcrite en entier. j'aimerais que la partie 11 soit transcrite en entier."
        )
    }

    func testChunkTranscriberKeepsShortTranscriptWithoutMuchSpeechOrABetterRetry() throws {
        var fallbackCount = 0
        let mostlySilent = try QwenChunkTranscriber.transcribe(
            primaryChunks: [1],
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { _ in [10] },
            speechSeconds: { _ in 3 },
            generatePrimary: { _ in QwenChunkGeneration(text: "Oui.", language: "French", generatedTokenCount: 2) },
            generateFallback: { _ in
                fallbackCount += 1
                return QwenChunkGeneration(text: "", language: nil, generatedTokenCount: 0)
            }
        )
        XCTAssertEqual(mostlySilent.text, "Oui.")
        XCTAssertEqual(fallbackCount, 0)

        let noBetterRetry = try QwenChunkTranscriber.transcribe(
            primaryChunks: [1],
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { _ in [10] },
            speechSeconds: { _ in 20 },
            generatePrimary: { _ in QwenChunkGeneration(text: "Bonjour.", language: "French", generatedTokenCount: 3) },
            generateFallback: { _ in QwenChunkGeneration(text: "Bonjour à toi.", language: "French", generatedTokenCount: 5) }
        )
        XCTAssertEqual(noBetterRetry.text, "Bonjour.")
    }

    func testChunkTranscriberReportsTheLanguageOfTheChunkThatEndsTheText() throws {
        // Only the last chunk's language decides which hesitation sounds can end the text.
        let result = try QwenChunkTranscriber.transcribe(
            primaryChunks: [1, 2],
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { _ in [] },
            generatePrimary: { chunk in
                chunk == 1
                    ? QwenChunkGeneration(text: "Let me check.", language: "English", generatedTokenCount: 4)
                    : QwenChunkGeneration(text: "Quantos arquivos faltam? Um.", language: "Portuguese", generatedTokenCount: 8)
            },
            generateFallback: { _ in QwenChunkGeneration(text: "", language: nil, generatedTokenCount: 0) }
        )

        XCTAssertEqual(result.language, "English,Portuguese")
        XCTAssertEqual(result.finalLanguage, "Portuguese")
        XCTAssertEqual(result.text, "Let me check. Quantos arquivos faltam? Um.")
    }

    func testChunkTranscriberTakesTheLanguageOfALoopedFallbackItKeeps() throws {
        // Both runs loop; the less repetitive Portuguese fallback wins, so its language must too.
        let englishLoop = Array(repeating: "check", count: 16).joined(separator: " ")
        let portugueseLoop = "Quantos arquivos faltam? " + Array(repeating: "um dois", count: 8).joined(separator: " ")
        XCTAssertTrue(QwenTranscriptGuard.isLikelyLooped(englishLoop))
        XCTAssertTrue(QwenTranscriptGuard.isLikelyLooped(portugueseLoop))

        let result = try QwenChunkTranscriber.transcribe(
            primaryChunks: [1],
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { _ in [10] },
            generatePrimary: { _ in
                QwenChunkGeneration(text: englishLoop, language: "English", generatedTokenCount: 20)
            },
            generateFallback: { _ in
                QwenChunkGeneration(text: portugueseLoop, language: "Portuguese", generatedTokenCount: 20)
            }
        )

        XCTAssertEqual(result.text, portugueseLoop)
        XCTAssertEqual(result.language, "Portuguese")
        XCTAssertEqual(result.finalLanguage, "Portuguese")
    }

    func testDroppedHesitationChunkDoesNotLendItsLanguageToTheFallbackText() throws {
        // The capped second chunk falls back to an English "Ah." or empty piece, which adds no
        // text, and a Portuguese "Um." (one). The outer filter must not treat that "um" as English.
        for droppedText in ["Ah.", ""] {
            let result = try QwenChunkTranscriber.transcribe(
                primaryChunks: [1, 2],
                primaryTokenLimit: 2_048,
                fallbackTokenLimit: 1_536,
                makeFallbackChunks: { _ in [20, 21] },
                generatePrimary: { chunk in
                    chunk == 1
                        ? QwenChunkGeneration(text: "Quantos arquivos faltam?", language: "Portuguese", generatedTokenCount: 6)
                        : QwenChunkGeneration(text: "um um um", language: "Portuguese", generatedTokenCount: 2_048)
                },
                generateFallback: { chunk in
                    chunk == 20
                        ? QwenChunkGeneration(text: droppedText, language: "English", generatedTokenCount: 2)
                        : QwenChunkGeneration(text: "Um.", language: "Portuguese", generatedTokenCount: 2)
                }
            )

            XCTAssertEqual(result.text, "Quantos arquivos faltam? Um.", droppedText)
            XCTAssertEqual(result.language, "Portuguese", droppedText)
            XCTAssertEqual(result.finalLanguage, "Portuguese", droppedText)
        }
    }

    func testSpeechActivityCountsOnlyFramesAboveTheNoiseFloor() {
        let sampleRate = 16_000
        var samples: [Float] = []
        for index in 0..<(7 * sampleRate) {
            let noise: Float = index % 2 == 0 ? 0.001 : -0.001
            let isSpeech = index >= 2 * sampleRate && index < 5 * sampleRate
            let tone = isSpeech ? 0.1 * Float(sin(Double(index) * 2 * Double.pi * 220 / Double(sampleRate))) : 0
            samples.append(noise + tone)
        }

        XCTAssertEqual(QwenSpeechActivity.speechSeconds(in: samples, sampleRate: sampleRate), 3, accuracy: 0.05)
        XCTAssertEqual(
            QwenSpeechActivity.speechSeconds(in: [Float](repeating: 0, count: 5 * sampleRate), sampleRate: sampleRate),
            0
        )
    }

    func testSpeechActivityFindsSpeechOverSteadyNoise() {
        // Steady noise at 0.02 RMS with 6 s of speech at 0.05 RMS on top, about 8 dB above it.
        let sampleRate = 16_000
        var samples: [Float] = []
        for index in 0..<(10 * sampleRate) {
            let noise: Float = index % 2 == 0 ? 0.02 : -0.02
            let isSpeech = index >= 2 * sampleRate && index < 8 * sampleRate
            let tone = isSpeech ? 0.0707 * Float(sin(Double(index) * 2 * Double.pi * 220 / Double(sampleRate))) : 0
            samples.append(noise + tone)
        }

        XCTAssertEqual(QwenSpeechActivity.speechSeconds(in: samples, sampleRate: sampleRate), 6, accuracy: 0.05)
    }

    func testTrailingHesitationSentenceIsRemovedInAnyLanguage() {
        let cases: [(text: String, language: String, expected: String)] = [
            ("Je vais envoyer le fichier. Ah.", "French", "Je vais envoyer le fichier."),
            ("C'est parti ! Euh !", "French", "C'est parti !"),
            ("I will send it. Hmm", "English", "I will send it."),
            ("I will send it. Um.", "English", "I will send it."),
            ("Ah.", "French", "Ah."),
            ("Ah. Hmm.", "English", "Ah. Hmm."),
            ("C'est fini. Ah bon.", "French", "C'est fini. Ah bon."),
            ("Il a dit ah.", "French", "Il a dit ah."),
            // Portuguese "um" means one, so it is an answer there and a hesitation only in English.
            ("Quantos arquivos faltam? Um.", "Portuguese", "Quantos arquivos faltam? Um."),
            ("Um. Ah.", "Portuguese", "Um."),
        ]
        for (text, language, expected) in cases {
            XCTAssertEqual(
                QwenTranscriptGuard.removingTrailingHesitation(
                    from: text,
                    chunkLanguageName: language,
                    finalLanguageName: language
                ),
                expected,
                text
            )
        }
        XCTAssertEqual(
            QwenTranscriptGuard.chunkIndicesWithoutArtifacts(
                ["Quantos arquivos faltam?", "Um."],
                languages: ["Portuguese", "Portuguese"]
            ),
            [0, 1]
        )
    }

    func testRetriedChunkEndingInAnotherLanguageKeepsItsLastAnswer() throws {
        // The capped chunk's retry holds an English piece and a Portuguese piece ending in
        // "Um. Ah." Only "Ah." goes; "Um." (one) is Portuguese, not an English hesitation.
        let result = try QwenChunkTranscriber.transcribe(
            primaryChunks: [1],
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { _ in [10, 11] },
            generatePrimary: { _ in
                QwenChunkGeneration(text: "partial", language: "English", generatedTokenCount: 2_048)
            },
            generateFallback: { chunk in
                chunk == 10
                    ? QwenChunkGeneration(text: "Let me check.", language: "English", generatedTokenCount: 4)
                    : QwenChunkGeneration(text: "Quantos arquivos faltam? Um. Ah.", language: "Portuguese", generatedTokenCount: 9)
            }
        )

        XCTAssertEqual(result.text, "Let me check. Quantos arquivos faltam? Um.")
        XCTAssertEqual(result.finalLanguage, "Portuguese")
    }

    func testChunkTranscriberKeepsHesitationOnlyChunksInDifferentLanguages() throws {
        let result = try QwenChunkTranscriber.transcribe(
            primaryChunks: [1, 2],
            primaryTokenLimit: 2_048,
            fallbackTokenLimit: 1_536,
            makeFallbackChunks: { _ in [] },
            generatePrimary: { chunk in
                chunk == 1
                    ? QwenChunkGeneration(text: "Uh.", language: "English", generatedTokenCount: 2)
                    : QwenChunkGeneration(text: "Euh.", language: "French", generatedTokenCount: 2)
            },
            generateFallback: { _ in QwenChunkGeneration(text: "", language: nil, generatedTokenCount: 0) }
        )

        XCTAssertEqual(result.text, "Uh. Euh.")
    }

    func testShortLastPieceStaysInThePreviousChunk() {
        // 34.65 s of speech and the 0.3 s of silence TypeWhisper appends: the splitter cut
        // inside that silence and left 0.25 s on its own, which Qwen3 transcribed as "Ah." (#2127).
        XCTAssertEqual(
            QwenChunkLayout.chunkStarts(splitterStarts: [0, 555_200], totalSamples: 559_200, sampleRate: 16_000),
            [0]
        )
        XCTAssertEqual(
            QwenChunkLayout.chunkStarts(splitterStarts: [0, 480_000], totalSamples: 640_000, sampleRate: 16_000),
            [0, 480_000]
        )
    }

    func testAutoDetectDoesNotForceEnglish() {
        XCTAssertNil(Qwen3Plugin.resolveLanguageName(nil))
        XCTAssertNil(Qwen3Plugin.resolveLanguageName(""))
        XCTAssertNil(Qwen3Plugin.resolveLanguageName("   "))
    }

    func testFrenchLanguageResolvesToQwenLanguageName() {
        XCTAssertEqual(Qwen3Plugin.resolveLanguageName("fr"), "French")
        XCTAssertEqual(Qwen3Plugin.languageCode(forQwenLanguageName: "French"), "fr")
    }

    func testUnsupportedLanguageDoesNotFallbackToEnglish() {
        XCTAssertNil(Qwen3Plugin.resolveLanguageName("uk"))
        XCTAssertNil(Qwen3Plugin.languageCode(forQwenLanguageName: "French,English"))
    }

    func testSupportedLanguagesMatchQwenASRLanguageSetWithTagalogAlias() {
        XCTAssertEqual(
            Qwen3Plugin.qwenSupportedLanguageCodes,
            [
                "zh", "en", "yue", "ar", "de", "fr", "es", "pt", "id", "it",
                "ko", "ru", "th", "vi", "ja", "tr", "hi", "ms", "nl", "sv",
                "da", "fi", "pl", "cs", "fil", "tl", "fa", "el", "ro", "hu",
                "mk",
            ]
        )
        XCTAssertEqual(Qwen3Plugin.resolveLanguageName("fil"), "Filipino")
        XCTAssertEqual(Qwen3Plugin.resolveLanguageName("tl"), "Filipino")
    }

    func testContextFormatterIncludesExplicitPromptContext() {
        let context = Qwen3Plugin.contextBiasString(from: " Use TypeWhisper and MLX spelling. ")

        XCTAssertTrue(context.contains(Qwen3ContextBiasFormatter.baseInstruction))
        XCTAssertTrue(context.contains("Use TypeWhisper and MLX spelling."))
    }

    func testContextFormatterIncludesBaseInstructionWithoutDictionaryTerms() {
        XCTAssertEqual(
            Qwen3Plugin.contextBiasString(from: nil),
            Qwen3ContextBiasFormatter.baseInstruction
        )
    }

    func testRumbleVocabularyGetsItsControlTokensAndQwen3GetsNone() {
        let rumbleTokens: Set<String> = ["<digits>", "<nofiller>", "<verbatim>", "<|im_end|>"]
        XCTAssertEqual(
            Qwen3Plugin.controlTokenPrefix(hasToken: rumbleTokens.contains),
            "<digits><nofiller><verbatim>"
        )
        XCTAssertEqual(Qwen3Plugin.controlTokenPrefix(hasToken: { $0 == "<|im_end|>" }), "")
    }

    func testDictionaryTermsAreNotAdvertisedForQwen3Prompting() {
        XCTAssertEqual(Qwen3Plugin().dictionaryTermsSupport, .unsupported)
    }

    func testFrenchTrailingOuiArtifactIsRemovedOnlyAfterSentencePunctuation() {
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(
                from: "Je vais envoyer le fichier. oui",
                languageName: "French"
            ),
            "Je vais envoyer le fichier."
        )
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(
                from: "Je vais envoyer le fichier. Oui.",
                languageName: "French"
            ),
            "Je vais envoyer le fichier."
        )
    }

    func testFrenchTrailingOuiArtifactIsRemovedAfterLongBarePhrase() {
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(
                from: "Je vais envoyer le fichier oui",
                languageName: "French"
            ),
            "Je vais envoyer le fichier"
        )
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(
                from: "Je vais envoyer le fichier, oui.",
                languageName: "French"
            ),
            "Je vais envoyer le fichier"
        )
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(
                from: "Je vais envoyer le fichier Oui!",
                languageName: "French"
            ),
            "Je vais envoyer le fichier"
        )
    }

    func testFrenchTrailingOuiGuardPreservesRealOuiUsages() {
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(from: "Oui.", languageName: "French"),
            "Oui."
        )
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(from: "Je pense que oui.", languageName: "French"),
            "Je pense que oui."
        )
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(from: "Je suis certain que oui.", languageName: "French"),
            "Je suis certain que oui."
        )
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(from: "Je confirme oui.", languageName: "French"),
            "Je confirme oui."
        )
        XCTAssertEqual(
            QwenTranscriptGuard.removingLikelyTrailingArtifact(from: "I will send it. oui", languageName: "English"),
            "I will send it. oui"
        )
    }

    func testModelCatalogIncludesRefreshedMLXVariants() {
        XCTAssertEqual(
            Qwen3Plugin.availableModels.map(\.id),
            [
                "qwen3-asr-0.6b-4bit",
                "qwen3-asr-0.6b-5bit",
                "qwen3-asr-0.6b-6bit",
                "qwen3-asr-0.6b-8bit",
                "qwen3-asr-0.6b-bf16",
                "qwen3-asr-1.7b-4bit",
                "qwen3-asr-1.7b-5bit",
                "qwen3-asr-1.7b-6bit",
                "qwen3-asr-1.7b-8bit",
                "qwen3-asr-1.7b-bf16",
                "rumble-2-flash-8bit",
            ]
        )
    }

    func testModelCatalogIncludesRecommendationGuidance() {
        let modelsById = Dictionary(
            uniqueKeysWithValues: Qwen3Plugin.availableModels.map { ($0.id, $0) }
        )

        XCTAssertEqual(modelsById["qwen3-asr-0.6b-6bit"]?.recommendation, .lowMemory)
        XCTAssertEqual(modelsById["qwen3-asr-1.7b-6bit"]?.recommendation, .balanced)
        XCTAssertEqual(modelsById["qwen3-asr-1.7b-8bit"]?.recommendation, .highQuality)
        XCTAssertTrue(Qwen3Plugin.availableModels.allSatisfy { !$0.usageHint.isEmpty })
        XCTAssertEqual(
            Qwen3Plugin.availableModels.filter { $0.recommendation != nil }.map(\.id),
            [
                "qwen3-asr-0.6b-6bit",
                "qwen3-asr-1.7b-6bit",
                "qwen3-asr-1.7b-8bit",
            ]
        )
    }

    func testRestoreCandidatesUseDownloadedSelectedModelWithoutLoadedModel() throws {
        let model = try XCTUnwrap(Qwen3Plugin.availableModels.first { $0.id == "qwen3-asr-1.7b-8bit" })
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": model.id],
            shouldRestoreLoadedModelsPassively: false
        )
        let plugin = Qwen3Plugin()

        plugin.activate(host: host)
        try makeDownloadedModelDirectory(model, host: host)

        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertEqual(plugin.selectedModelId, model.id)
        XCTAssertEqual(plugin.downloadedModels.map(\.id), [model.id])
        XCTAssertEqual(plugin.restoreCandidateModelIds(allowDownloads: false), [model.id])
    }

    func testDownloadedModelSelectionIsRestoreableWithoutDownloadingFallbacks() throws {
        let model = try XCTUnwrap(Qwen3Plugin.availableModels.first { $0.id == "qwen3-asr-1.7b-8bit" })
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = Qwen3Plugin()

        plugin.activate(host: host)
        try makeDownloadedModelDirectory(model, host: host)

        XCTAssertTrue(plugin.shouldRestoreDownloadedSelection(model.id, previousLoadedModelId: nil))
        XCTAssertFalse(plugin.shouldRestoreDownloadedSelection(model.id, previousLoadedModelId: model.id))
        XCTAssertEqual(plugin.restoreCandidateModelIds(preferredModelId: model.id, allowDownloads: false), [model.id])
    }

    func testRestoreCandidatesFallBackToSoleDownloadedModelWithoutSelection() throws {
        let model = try XCTUnwrap(Qwen3Plugin.availableModels.first { $0.id == "qwen3-asr-1.7b-8bit" })
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = Qwen3Plugin()

        plugin.activate(host: host)
        try makeDownloadedModelDirectory(model, host: host)

        XCTAssertNil(plugin.selectedModelId)
        XCTAssertEqual(plugin.downloadedModels.map(\.id), [model.id])
        XCTAssertEqual(plugin.restoreCandidateModelIds(allowDownloads: false), [model.id])
    }

    func testUndownloadedModelSelectionDoesNotRestoreOrDownload() throws {
        let model = try XCTUnwrap(Qwen3Plugin.availableModels.first { $0.id == "qwen3-asr-1.7b-8bit" })
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = Qwen3Plugin()

        plugin.activate(host: host)
        plugin.selectModel(model.id)

        XCTAssertEqual(plugin.selectedModelId, model.id)
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, model.id)
        XCTAssertFalse(plugin.shouldRestoreDownloadedSelection(model.id, previousLoadedModelId: nil))
        XCTAssertTrue(plugin.restoreCandidateModelIds(preferredModelId: model.id, allowDownloads: false).isEmpty)
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
    }

    func testRestoreCandidatesDoNotDefaultToUndownloadedModel() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = Qwen3Plugin()

        plugin.activate(host: host)

        XCTAssertNil(plugin.selectedModelId)
        XCTAssertTrue(plugin.downloadedModels.isEmpty)
        XCTAssertTrue(plugin.restoreCandidateModelIds(allowDownloads: false).isEmpty)
    }

    func testColdUnloadAndDeactivationDoNotTouchMLX() throws {
        let previousUsage = Qwen3Plugin.runtimeUsage.withLock { $0 }
        Qwen3Plugin.runtimeUsage.withLock { $0 = false }
        defer { Qwen3Plugin.runtimeUsage.withLock { $0 = previousUsage } }
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = Qwen3Plugin()

        plugin.activate(host: host)
        plugin.unloadModel()
        plugin.triggerAutoUnload()
        plugin.deactivate()

        XCTAssertNil(plugin.runtimeCacheClearTask, "Cleanup must not initialize Metal before any model load")
        XCTAssertFalse(Qwen3Plugin.runtimeUsage.withLock { $0 })
    }

    func testDeleteDownloadedModelRemovesCacheAndClearsSelection() async throws {
        let model = try XCTUnwrap(Qwen3Plugin.availableModels.first)
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": model.id],
            shouldRestoreLoadedModelsPassively: false
        )
        let plugin = Qwen3Plugin()

        plugin.activate(host: host)
        host.setUserDefault(model.id, forKey: "loadedModel")

        let modelDirectory = try makeDownloadedModelDirectory(model, host: host)
        let canonicalDirectory = try makeCanonicalModelDirectory(model, host: host)
        let cacheRoot = canonicalDirectory.deletingLastPathComponent().deletingLastPathComponent()
        let cacheName = "models--" + model.repoId.replacingOccurrences(of: "/", with: "--")
        let metadataDirectory = host.pluginDataDirectory
            .appendingPathComponent("models/.metadata/\(cacheName)", isDirectory: true)
        let lockDirectory = host.pluginDataDirectory
            .appendingPathComponent("models/.locks/\(cacheName)", isDirectory: true)
        try write("metadata", to: metadataDirectory.appendingPathComponent("entry"))
        try write("lock", to: lockDirectory.appendingPathComponent("entry.lock"))

        XCTAssertEqual(plugin.downloadedModels.map(\.id), [model.id])

        try await plugin.deleteDownloadedModel(model.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheRoot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: metadataDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockDirectory.path))
        XCTAssertNil(plugin.selectedModelId)
        XCTAssertNil(host.userDefault(forKey: "selectedModel"))
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
    }

    func testCanonicalSnapshotIsRecognizedAndActivationRemovesEquivalentLegacyCopy() throws {
        let model = try XCTUnwrap(Qwen3Plugin.availableModels.first)
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let legacyDirectory = try makeDownloadedModelDirectory(model, host: host)
        _ = try makeCanonicalModelDirectory(model, host: host, tokenizerFormat: .vocabAndMerges)

        let plugin = Qwen3Plugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.downloadedModels.map(\.id), [model.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDirectory.path))
    }

    func testRefusedModelDownloadReportsHostReasonBeforeAnyRequest() async throws {
        let reason = "Your organization does not allow model downloads."
        let model = try XCTUnwrap(Qwen3Plugin.availableModels.first)
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false, modelDownloadRefusal: reason)
        let sessions = recordHTTPRequests()
        let plugin = Qwen3Plugin()
        plugin.activate(host: host)

        plugin.triggerRestoreModel(forModel: model.id as NSString)
        await plugin.explicitModelLoadTask?.value

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.currentSettingsActivity, PluginSettingsActivity(message: reason, isError: true))
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertEqual(sessions.sessions.flatMap(\.requestedPaths), [])
        let modelsDirectory = host.pluginDataDirectory.appendingPathComponent("models")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: modelsDirectory.path), [])
    }

    @MainActor
    func testRefusedHuggingFaceImportThrowsHostReasonBeforeDownloading() async throws {
        let reason = "Your organization does not allow model downloads."
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false, modelDownloadRefusal: reason)
        let plugin = Qwen3Plugin()
        plugin.activate(host: host)
        let candidate = try await Self.remoteImportCandidate(modelType: "qwen3_asr")

        do {
            _ = try await plugin.importModel(candidate, token: nil)
            XCTFail("Imported a Hugging Face model although downloads are refused")
        } catch {
            XCTAssertEqual(error as? PluginModelDownloadRefusedError, PluginModelDownloadRefusedError(reason: reason))
        }
        XCTAssertNil(plugin.currentSettingsActivity)
        let importDirectory = host.pluginDataDirectory.appendingPathComponent("custom-models")
        XCTAssertFalse(FileManager.default.fileExists(atPath: importDirectory.path), "Import must not stage files")
    }

    /// A regressed guard would reach the Hugging Face size lookup first. Failing
    /// it with a cancellation stops the load before HubClient opens a connection.
    private func recordHTTPRequests() -> PluginHTTPClientSessionStore {
        let sessions = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in sessions.makeSession(outcomes: [.failure(CancellationError())]) }
        addTeardownBlock { PluginHTTPClientTestHarness.reset() }
        return sessions
    }

    /// Lists no repository files, so a regressed guard fails in the store without a request.
    private static func remoteImportCandidate(modelType: String) async throws -> PluginModelImportCandidate {
        try await PluginModelImportCandidate.inspect(.huggingFace("owner/model")) { request in
            let url = try XCTUnwrap(request.url)
            let data = url.path.hasPrefix("/api/")
                ? Data("{\"sha\":\"\(String(repeating: "a", count: 40))\",\"siblings\":[]}".utf8)
                : Data("{\"model_type\":\"\(modelType)\"}".utf8)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @discardableResult
    private func makeDownloadedModelDirectory(
        _ model: Qwen3ModelDef,
        host: PluginTestHostServices
    ) throws -> URL {
        let modelDirectory = host.pluginDataDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("mlx-audio", isDirectory: true)
            .appendingPathComponent(model.repoId.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        try write("{}", to: modelDirectory.appendingPathComponent("config.json"))
        try write("{}", to: modelDirectory.appendingPathComponent("vocab.json"))
        try write("#version: 0.2\na b", to: modelDirectory.appendingPathComponent("merges.txt"))
        try write("weights", to: modelDirectory.appendingPathComponent("model.safetensors"))
        return modelDirectory
    }

    private enum TokenizerFormat {
        case tokenizerJSON
        case vocabAndMerges
    }

    @discardableResult
    private func makeCanonicalModelDirectory(
        _ model: Qwen3ModelDef,
        host: PluginTestHostServices,
        tokenizerFormat: TokenizerFormat = .tokenizerJSON
    ) throws -> URL {
        let commit = String(repeating: "a", count: 40)
        let cacheName = "models--" + model.repoId.replacingOccurrences(of: "/", with: "--")
        let repository = host.pluginDataDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(cacheName, isDirectory: true)
        let snapshot = repository.appendingPathComponent("snapshots/\(commit)", isDirectory: true)
        try write(commit + "\n", to: repository.appendingPathComponent("refs/main"))
        try write("{}", to: snapshot.appendingPathComponent("config.json"))
        try write("weights", to: snapshot.appendingPathComponent("model.safetensors"))
        switch tokenizerFormat {
        case .tokenizerJSON:
            try write("{}", to: snapshot.appendingPathComponent("tokenizer.json"))
        case .vocabAndMerges:
            try write("{}", to: snapshot.appendingPathComponent("vocab.json"))
            try write("#version: 0.2\na b", to: snapshot.appendingPathComponent("merges.txt"))
        }
        return snapshot
    }

    private func write(_ contents: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }
}
