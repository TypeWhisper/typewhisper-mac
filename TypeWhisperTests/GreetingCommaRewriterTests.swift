import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

final class GreetingCommaRewriterTests: XCTestCase {
    func testRemovesCommaBetweenGreetingAndName() {
        let rewriter = GreetingCommaRewriter(names: [])

        let cases: [(transcript: String, expected: String)] = [
            ("Hi, Pratik", "Hi Pratik"),
            ("Hello, Pratik.", "Hello Pratik."),
            ("Hello, Anna,", "Hello Anna,"),
            ("Hi, Pratik, thanks for the update.", "Hi Pratik, thanks for the update."),
            ("Hey, Pratik! Quick question.", "Hey Pratik! Quick question."),
            ("Hey, Pratik 👋", "Hey Pratik 👋"),
            ("Dear, Mr. Smith,", "Dear Mr. Smith,"),
            ("Hi, Dr. Smith.", "Hi Dr. Smith."),
            ("Hello, J. R. Smith!", "Hello J. R. Smith!"),
            ("Hi, J.-P. Smith!", "Hi J.-P. Smith!"),
            ("Hallo, Dr. med. Müller,", "Hallo Dr. med. Müller,"),
            (
                "Hi, Bartholomew Maximilian Constantinopoulos Schwarzenegger-Wellington,",
                "Hi Bartholomew Maximilian Constantinopoulos Schwarzenegger-Wellington,"
            ),
            ("Good morning, Anna-Lena.", "Good morning Anna-Lena."),
            ("Hi, everyone, the build is green.", "Hi everyone, the build is green."),
            ("Hallo, Anna", "Hallo Anna"),
            ("Hallo, Frau Müller, wie geht es Ihnen?", "Hallo Frau Müller, wie geht es Ihnen?"),
            ("Guten Morgen, zusammen!", "Guten Morgen zusammen!"),
            ("Moin, Jens.", "Moin Jens."),
            // Every line that starts with a greeting counts.
            ("Hi, Pratik,\n\nthe draft is attached.", "Hi Pratik,\n\nthe draft is attached."),
            ("Notes from today.\nHi, Anna, see below.", "Notes from today.\nHi Anna, see below."),
        ]

        for (transcript, expected) in cases {
            XCTAssertEqual(rewriter.rewrite(transcript), expected, transcript)
        }
    }

    func testKeepsCommaWhenNoAddressFollowsTheGreeting() {
        let rewriter = GreetingCommaRewriter(names: [])

        let unchanged = [
            "Hi, how are you?",
            "Hello, it's me.",
            "Hi, I wanted to ask about the invoice.",
            "Hi, I'm Marco.",
            "Hi, It's Marco.",
            "Hi, It’s Marco.",
            // The period of a title does not end the address.
            "Hi, Dr. Smith is on leave.",
            "Hello, Mr. Jones called earlier.",
            "Hi, J.-P. Smith is on leave.",
            "Hallo, Dr. Med. Müller ist krank.",
            "Hi, Node.js is down.",
            "Hi, Don't.",
            // A capitalized word that the sentence continues after is no address.
            "Hi, Claude is down again.",
            "Hallo, Kaffee ist fertig.",
            "Hallo, wie geht's?",
            "Hallo, Danke!",
            // Greetings inside a line.
            "I said hi, Pratik.",
            "Thanks. Hi, Pratik.",
            // A greeting line on its own.
            "Hi,\nAnna",
            "Hi Pratik,",
            "Hola, Juan.",
        ]

        for transcript in unchanged {
            XCTAssertEqual(rewriter.rewrite(transcript), transcript)
        }
    }

    func testDictionaryTermsCountAsNames() {
        let rewriter = GreetingCommaRewriter(names: ["deVries", "van der Berg", "Pratik", "Shah"])

        XCTAssertEqual(rewriter.rewrite("Hi, deVries,"), "Hi deVries,")
        XCTAssertEqual(rewriter.rewrite("Hallo, van der Berg."), "Hallo van der Berg.")
        // Contacts import first and last names as separate terms.
        XCTAssertEqual(rewriter.rewrite("Hi, pratik shah, welcome."), "Hi pratik shah, welcome.")
        XCTAssertEqual(GreetingCommaRewriter(names: []).rewrite("Hi, deVries,"), "Hi, deVries,")

        // A period inside a term does not end it.
        let withTitle = GreetingCommaRewriter(names: ["Dr. med. Müller"])
        XCTAssertEqual(withTitle.rewrite("Hallo, Dr. med. Müller,"), "Hallo Dr. med. Müller,")
        XCTAssertEqual(withTitle.rewrite("Hallo, Dr. med. Müller ist krank."), "Hallo, Dr. med. Müller ist krank.")
        // Words before a period where a term goes on are no address on their own.
        let capitalizedTitle = GreetingCommaRewriter(names: ["Dr. Med. Müller"])
        XCTAssertEqual(capitalizedTitle.rewrite("Hallo, Dr. Med. Müller ist krank."), "Hallo, Dr. Med. Müller ist krank.")
        XCTAssertEqual(capitalizedTitle.rewrite("Hallo, Dr. Med. Müller!"), "Hallo Dr. Med. Müller!")
        // Only a term that follows in full keeps its periods from ending the address.
        let firstNameWithPeriod = GreetingCommaRewriter(names: ["Max. Mustermann"])
        XCTAssertEqual(firstNameWithPeriod.rewrite("Hi, Max. Can you help?"), "Hi Max. Can you help?")
        XCTAssertEqual(firstNameWithPeriod.rewrite("Hi, Max. Mustermann,"), "Hi Max. Mustermann,")
        XCTAssertEqual(firstNameWithPeriod.rewrite("Hi, Max. Mustermann is out."), "Hi, Max. Mustermann is out.")
        XCTAssertEqual(firstNameWithPeriod.rewrite("Hi, Max.  Mustermann,"), "Hi Max.  Mustermann,")
        XCTAssertEqual(firstNameWithPeriod.rewrite("Hi, Max.  Mustermann is out."), "Hi, Max.  Mustermann is out.")
        // Other punctuation inside a term does not end it either.
        let punctuatedName = GreetingCommaRewriter(names: ["p!nk"])
        XCTAssertEqual(punctuatedName.rewrite("Hi, p!nk!"), "Hi p!nk!")
        XCTAssertEqual(punctuatedName.rewrite("Hi, P!nk is unavailable."), "Hi, P!nk is unavailable.")
        // Nor at its end.
        let exclaimedName = GreetingCommaRewriter(names: ["alex!"])
        XCTAssertEqual(exclaimedName.rewrite("Hi, alex!"), "Hi alex!")
        XCTAssertEqual(exclaimedName.rewrite("Hi, alex!,"), "Hi alex!,")
        XCTAssertEqual(exclaimedName.rewrite("Hi, alex! is unavailable."), "Hi, alex! is unavailable.")
    }

    @MainActor
    func testPipelineRemovesCommaBeforeLLMStepAndLeavesLLMOutputAlone() async throws {
        try await withGreetingCommaSetting(true) { pipeline in
            var llmInput: String?
            let result = try await pipeline.process(
                text: "Hi, Pratik, can you review the draft?",
                context: PostProcessingContext(language: "en"),
                llmHandler: { text in
                    llmInput = text
                    return "Hello, Anna,\n\nthanks for the draft."
                }
            )

            XCTAssertEqual(llmInput, "Hi Pratik, can you review the draft?")
            XCTAssertEqual(result.text, "Hello, Anna,\n\nthanks for the draft.")
            XCTAssertEqual(result.appliedSteps, ["Greeting Comma", "Prompt"])
        }
    }

    @MainActor
    func testPipelineKeepsDictatedCommaAndHonorsSetting() async throws {
        try await withGreetingCommaSetting(true) { pipeline in
            // A comma spoken as a word is meant, so it is written after the greeting step.
            let spoken = try await pipeline.process(
                text: "Hi comma Pratik",
                context: PostProcessingContext(language: "en"),
                dictationContext: DictationRuntimeContext(
                    engineId: "parakeet",
                    modelId: "parakeet-v3",
                    configuredLanguage: "en",
                    detectedLanguage: nil
                )
            )
            XCTAssertEqual(spoken.text, "Hi, Pratik")
        }

        try await withGreetingCommaSetting(false) { pipeline in
            let result = try await pipeline.process(
                text: "Hi, Pratik.",
                context: PostProcessingContext(language: "en")
            )
            XCTAssertEqual(result.text, "Hi, Pratik.")
            XCTAssertEqual(result.appliedSteps, [])
        }
    }

    @MainActor
    private func withGreetingCommaSetting(
        _ enabled: Bool,
        _ body: (PostProcessingPipeline) async throws -> Void
    ) async throws {
        let defaults = UserDefaults.standard
        let previousValue = defaults.object(forKey: UserDefaultsKeys.greetingCommaRemovalEnabled)
        let previousLineBreaksValue = defaults.object(forKey: UserDefaultsKeys.greetingLineBreaksEnabled)
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        let previousPluginManager = PluginManager.shared
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileDefaultsName = "GreetingCommaRewriterTests-\(UUID().uuidString)"
        defer {
            defaults.set(previousValue, forKey: UserDefaultsKeys.greetingCommaRemovalEnabled)
            defaults.set(previousLineBreaksValue, forKey: UserDefaultsKeys.greetingLineBreaksEnabled)
            PluginManager.shared = previousPluginManager
            UserDefaults().removePersistentDomain(forName: profileDefaultsName)
            try? FileManager.default.removeItem(at: appSupportDirectory)
        }
        defaults.set(enabled, forKey: UserDefaultsKeys.greetingCommaRemovalEnabled)
        // `GreetingLineBreakerTests` covers the line step after this one.
        defaults.set(false, forKey: UserDefaultsKeys.greetingLineBreaksEnabled)

        let rulesLoader = PunctuationRulesLoader { languageCode in
            guard languageCode == "en" else { return nil }
            return """
            {
              "language": "en",
              "rules": [
                { "phrase": "comma", "replacement": ",", "category": "punctuation" }
              ],
              "verificationScenarios": []
            }
            """.data(using: .utf8)
        }
        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: rulesLoader),
            punctuationStrategyResolver: PunctuationStrategyResolver(
                profileStore: DictationPunctuationProfileStore(
                    defaults: UserDefaults(suiteName: profileDefaultsName)!,
                    storageKey: profileDefaultsName
                )
            )
        )
        try await body(pipeline)
    }
}
