import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

final class SpokenEmailAddressRewriterTests: XCTestCase {
    func testWritesDictatedFormsOfAStoredAddress() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["anna@examplelabs.com"])

        let cases: [(spoken: String, expected: String)] = [
            ("My email is Anna at Example Labs dot com.", "My email is anna@examplelabs.com."),
            ("anna at examplelabs dot com", "anna@examplelabs.com"),
            ("ANNA AT EXAMPLE-LABS DOT COM", "anna@examplelabs.com"),
            ("Anna at examplelabs.com, thanks", "anna@examplelabs.com, thanks"),
            // Engines that hear the dot as a sentence period.
            ("Anna at Example Labs. Com.", "anna@examplelabs.com."),
            ("Anna@Example Labs dot com", "anna@examplelabs.com"),
            ("Write to Anna at Example Labs dot com or call.", "Write to anna@examplelabs.com or call."),
            ("Reach me at Anna at Example Labs dot com", "Reach me at anna@examplelabs.com"),
            ("My address. Anna at Example Labs dot com", "My address. anna@examplelabs.com"),
        ]
        for (spoken, expected) in cases {
            XCTAssertEqual(rewriter.rewrite(spoken), expected, spoken)
        }
    }

    func testLocalPartSeparatorsMayBeSpokenOrLeftOut() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["anna.lee@example.com", "lee@example.com"])

        XCTAssertEqual(rewriter.rewrite("anna dot lee at example dot com"), "anna.lee@example.com")
        XCTAssertEqual(rewriter.rewrite("Anna Lee at example dot com"), "anna.lee@example.com")
        XCTAssertEqual(rewriter.rewrite("Lee at example dot com"), "lee@example.com")

        let tagged = SpokenEmailAddressRewriter(addresses: ["anna+work@example.com"])
        for spoken in ["anna plus work at example dot com", "Anna+Work at example dot com", "Anna work at example dot com"] {
            XCTAssertEqual(tagged.rewrite(spoken), "anna+work@example.com", spoken)
        }
    }

    func testWritesGermanDictation() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["max@firma-beispiel.de"])

        XCTAssertEqual(rewriter.rewrite("Schreib an max ät Firma Beispiel Punkt de"), "Schreib an max@firma-beispiel.de")
        XCTAssertEqual(rewriter.rewrite("Max at Firma Bindestrich Beispiel Punkt DE Punkt"), "max@firma-beispiel.de Punkt")
        // A dictated `Punkt` that ends the sentence is no continuation of the address.
        XCTAssertEqual(
            rewriter.rewrite("Max ät Firma Beispiel Punkt de Punkt Danke."),
            "max@firma-beispiel.de Punkt Danke."
        )
        XCTAssertEqual(
            rewriter.rewrite("max ät firma beispiel punkt de punkt es geht weiter"),
            "max@firma-beispiel.de punkt es geht weiter"
        )
        // A longer domain is.
        for text in ["max ät Firma Beispiel Punkt de Punkt at", "max ät firma beispiel punkt de punkt co punkt uk"] {
            XCTAssertEqual(rewriter.rewrite(text), text)
        }
    }

    func testKeepsAddressesTheEngineAlreadyWrote() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["anna@examplelabs.com"])

        for text in ["Anna@ExampleLabs.com", "Mail anna@examplelabs.com.", "ANNA@EXAMPLELABS.COM"] {
            XCTAssertEqual(rewriter.rewrite(text), text)
        }
        let once = rewriter.rewrite("Anna at Example Labs dot com")
        XCTAssertEqual(rewriter.rewrite(once), once)

        // A written address with another domain may be a different recipient.
        let separated = SpokenEmailAddressRewriter(addresses: ["anna.lee@example.com", "anna@example-labs.com"])
        XCTAssertEqual(separated.rewrite("Send to anna@examplelabs.com"), "Send to anna@examplelabs.com")
        // So is one that a word before it would complete to the stored address.
        let prefixed = SpokenEmailAddressRewriter(addresses: ["emailanna@example.com"])
        for text in ["Email anna@example.com", "Email anna@example.com and emailanna at example dot com"] {
            XCTAssertEqual(
                prefixed.rewrite(text),
                text.replacingOccurrences(of: "emailanna at example dot com", with: "emailanna@example.com")
            )
        }
    }

    func testLeavesSentencesThatDoNotSpellTheWholeAddress() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["anna@examplelabs.com"])

        for text in [
            "We met Anna at Example Labs.",
            "Look at Example Labs dot com.",
            "Anna is at Example Labs dot com today.",
            "Joanna at Example Labs dot com",
            "anna at examplelabs dot company",
            "anna at examplelabs dot com dot au",
            "anna at examplelabs.com.au",
            "anna at examplelabs dot co",
            "anna at examplelabs dot com punkt au",
            "anna at examplelabs dot com dash labs dot org",
            "anna at examplelabs dot com . au",
            "anna at examplelabs dot com punkt travel",
            "bob . anna at examplelabs dot com",
            // The tail of a longer spoken local part belongs to a different address.
            "bob dot anna at examplelabs dot com",
            "bob plus anna at examplelabs dot com",
            "bob underscore anna at examplelabs dot com",
        ] {
            XCTAssertEqual(rewriter.rewrite(text), text)
        }
    }

    func testSegmentsSeeTheirNeighbours() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["anna@examplelabs.com"])

        let continued = ["Mail Anna at Example Labs dot com", "dot au please"]
        XCTAssertEqual(rewriter.rewrite(segments: continued), continued)
        let continuedFurther = ["Mail Anna at Example Labs dot com", "dot", "au please"]
        XCTAssertEqual(rewriter.rewrite(segments: continuedFurther), continuedFurther)
        let preceded = ["Mail bob dot", "anna at examplelabs dot com"]
        XCTAssertEqual(rewriter.rewrite(segments: preceded), preceded)
        XCTAssertEqual(
            rewriter.rewrite(segments: ["Mail Anna at Example Labs dot com.", "Thanks"]),
            ["Mail anna@examplelabs.com.", "Thanks"]
        )
        XCTAssertEqual(
            rewriter.rewrite(segments: ["Hi", "", "anna at examplelabs dot com and Anna at Example Labs dot com", "Bye"]),
            ["Hi", "", "anna@examplelabs.com and anna@examplelabs.com", "Bye"]
        )
    }

    func testWritesAddressWhoseLocalPartSoundsAlike() {
        let rewriter = SpokenEmailAddressRewriter(
            addresses: ["anneliese.vandenberg@example.com", "kathrin.meyerhoff@beispiel.de"]
        )

        let cases: [(spoken: String, expected: String)] = [
            ("My email is annalisevandenberg at example dot com.", "My email is anneliese.vandenberg@example.com."),
            ("my email is Annalise van den Berg at example.com", "my email is anneliese.vandenberg@example.com"),
            ("Reach me at annalise dot vandenberg at example dot com", "Reach me at anneliese.vandenberg@example.com"),
            ("Meine Adresse ist Katrin Meierhof ät beispiel Punkt de.", "Meine Adresse ist kathrin.meyerhoff@beispiel.de."),
        ]
        for (spoken, expected) in cases {
            XCTAssertEqual(rewriter.rewrite(spoken), expected, spoken)
        }
        // The local part has to lie in the segment of the domain.
        let split = ["Mail Annalise", "Vandenberg at example dot com"]
        XCTAssertEqual(rewriter.rewrite(segments: split), split)

        // An address the engine wrote follows the same rule.
        XCTAssertEqual(
            rewriter.rewrite("Send it to annalisevandenberg@example.com and anna_lise.vanden-berg@example.com."),
            "Send it to anneliese.vandenberg@example.com and anneliese.vandenberg@example.com."
        )
        XCTAssertEqual(
            rewriter.rewrite(segments: ["Hi", "Send it to annalisevandenberg@example.com", "Bye"]),
            ["Hi", "Send it to anneliese.vandenberg@example.com", "Bye"]
        )
        XCTAssertEqual(
            rewriter.rewrite("Mail (annalisevandenberg@example.com) or mailto:annalisevandenberg@example.com"),
            "Mail (anneliese.vandenberg@example.com) or mailto:anneliese.vandenberg@example.com"
        )
        XCTAssertEqual(
            rewriter.rewrite("annalisevandenberg@example.com,annalisevandenberg@example.com"),
            "anneliese.vandenberg@example.com,anneliese.vandenberg@example.com"
        )
    }

    func testKeepsTextWhenNoStoredLocalPartSoundsAlike() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["anneliese.vandenberg@example.com", "anna@example.com"])

        for text in [
            "Meet Sam at example.com headquarters.",
            "Write to Marcus at example dot com.",
            "Write to Annabel Vandenberg at example dot com.",
            "Anneliese at example dot com sent the slides.",
            "Annalise Vandenberg at example dot org",
            "Annalise Vandenberg at example dot com dot au",
            "Send it to annalisevandenberg@example.org",
            "Send it to annalisevandenberg@example.com dot au",
            "Send it to bob dot annalisevandenberg@example.com",
            "Send it to o'annalisevandenberg@example.com",
            "first@example.org,dot annalisevandenberg@example.com",
            "Send it to Anneliese.Vandenberg@Example.com",
            "bob dot annalise vandenberg at example dot com",
            "bob _annalise vandenberg at example dot com",
            "Annalise,Vandenberg at example dot com",
            // Too short to go by sound.
            "Anne at example dot com",
        ] {
            XCTAssertEqual(rewriter.rewrite(text), text, text)
        }
        for segments in [
            ["Send it to annalisevandenberg@example.com", "dot au"],
            ["Send it to annalisevandenberg@example.com", "\ndot au"],
            ["Send it to annalisevandenberg@example.com", "dot\nau"],
            ["Schick es an annalisevandenberg@example.com Punkt", "de"],
            ["Send it to bob dot", "annalisevandenberg@example.com"],
        ] {
            XCTAssertEqual(rewriter.rewrite(segments: segments), segments)
        }
    }

    func testKeepsTextWhenTwoStoredAddressesSoundAlike() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["mario.ferretti@example.com", "maria.ferretti@example.com"])

        for text in ["Marie Feretti at example dot com", "marie.feretti@example.com"] {
            XCTAssertEqual(rewriter.rewrite(text), text)
        }
        XCTAssertEqual(rewriter.rewrite("Maria Ferretti at example dot com"), "maria.ferretti@example.com")

        // A stored address too short to go by sound still counts as a second match.
        let short = SpokenEmailAddressRewriter(addresses: ["steeve@example.com", "steve@example.com"])
        XCTAssertEqual(short.rewrite("Stieve at example dot com"), "Stieve at example dot com")
        XCTAssertEqual(short.rewrite("Send it to stieve@example.com"), "Send it to stieve@example.com")
    }

    func testIgnoresTermsThatAreNotAddresses() {
        let rewriter = SpokenEmailAddressRewriter(addresses: ["Example Labs", "anna@", "@example.com", "anna@example"])

        XCTAssertEqual(rewriter.rewrite("Anna at Example dot com"), "Anna at Example dot com")
    }

    @MainActor
    func testPipelineWritesDictionaryAddressBeforeLLMStep() async throws {
        let appSupportDirectory = try makeAppSupportDirectory()
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }
        let previousPluginManager = PluginManager.shared
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        defer { PluginManager.shared = previousPluginManager }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        dictionaryService.addEntry(type: .term, original: "anna@examplelabs.com")
        let pipeline = makePipeline(dictionaryService: dictionaryService, defaultsName: #function)

        var llmInput: String?
        let result = try await pipeline.process(
            text: "Please write to Anna at Example Labs dot com.",
            context: PostProcessingContext(language: "en"),
            llmHandler: { text in
                llmInput = text
                return text
            }
        )

        XCTAssertEqual(llmInput, "Please write to anna@examplelabs.com.")
        XCTAssertEqual(result.text, "Please write to anna@examplelabs.com.")
        XCTAssertEqual(result.appliedSteps, ["Email Addresses"])
    }

    @MainActor
    func testPipelineWritesGermanAddressBeforeSpokenPunctuation() async throws {
        let appSupportDirectory = try makeAppSupportDirectory()
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }
        let previousPluginManager = PluginManager.shared
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        defer { PluginManager.shared = previousPluginManager }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        // A plain correction's target counts as a known address as well.
        dictionaryService.addEntry(type: .correction, original: "Max at Firma", replacement: "max@firma.de")
        let pipeline = makePipeline(dictionaryService: dictionaryService, defaultsName: #function)

        let result = try await pipeline.process(
            text: "Schreib an max ät firma punkt de punkt",
            context: PostProcessingContext(language: "de"),
            dictationContext: DictationRuntimeContext(
                engineId: "parakeet",
                modelId: "parakeet-v3",
                configuredLanguage: "de",
                detectedLanguage: nil
            )
        )

        XCTAssertEqual(result.text, "Schreib an max@firma.de.")
        XCTAssertEqual(result.appliedSteps, ["Email Addresses", "Speech Punctuation"])
    }

    @MainActor
    func testPipelineKeepsSpokenPunctuationOutOfWrittenAddresses() async throws {
        let appSupportDirectory = try makeAppSupportDirectory()
        defer { try? FileManager.default.removeItem(at: appSupportDirectory) }
        let previousPluginManager = PluginManager.shared
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        defer { PluginManager.shared = previousPluginManager }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        dictionaryService.addEntry(type: .term, original: "anna@my-hashtag.com")
        let pipeline = makePipeline(dictionaryService: dictionaryService, defaultsName: #function)

        let cases: [(spoken: String, expected: String)] = [
            ("Mail Anna at My Hashtag dot com period", "Mail anna@my-hashtag.com."),
            // Written by the engine already.
            ("Mail anna@my-hashtag.com period", "Mail anna@my-hashtag.com."),
            // Commands outside the address still apply.
            ("hashtag launch with anna@my-hashtag.com", "#launch with anna@my-hashtag.com"),
        ]
        for (spoken, expected) in cases {
            let result = try await pipeline.process(
                text: spoken,
                context: PostProcessingContext(language: "en"),
                dictationContext: DictationRuntimeContext(
                    engineId: "parakeet",
                    modelId: "parakeet-v3",
                    configuredLanguage: "en",
                    detectedLanguage: nil
                )
            )
            XCTAssertEqual(result.text, expected, spoken)
        }
    }

    private func makeAppSupportDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @MainActor
    private func makePipeline(dictionaryService: DictionaryService, defaultsName: String) -> PostProcessingPipeline {
        let rulesLoader = PunctuationRulesLoader { languageCode in
            switch languageCode {
            case "de":
                return """
                {
                  "language": "de",
                  "rules": [
                    { "phrase": "punkt", "replacement": ".", "category": "punctuation" }
                  ],
                  "verificationScenarios": []
                }
                """.data(using: .utf8)
            case "en":
                return """
                {
                  "language": "en",
                  "rules": [
                    { "phrase": "hashtag", "replacement": "#", "category": "structural", "spacing": "opening" },
                    { "phrase": "period", "replacement": ".", "category": "punctuation" }
                  ],
                  "verificationScenarios": []
                }
                """.data(using: .utf8)
            default:
                return nil
            }
        }
        let profileStore = DictationPunctuationProfileStore(
            defaults: UserDefaults(suiteName: defaultsName)!,
            storageKey: defaultsName
        )
        return PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: dictionaryService,
            appFormatterService: nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: rulesLoader),
            punctuationStrategyResolver: PunctuationStrategyResolver(profileStore: profileStore)
        )
    }
}
