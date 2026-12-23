import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

final class ParagraphBreakerTests: XCTestCase {
    /// `¶` marks the paragraph breaks the rule should set in the text without them.
    private func assertParagraphs(_ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        let dictated = expected.replacingOccurrences(of: " ¶ ", with: " ")
        XCTAssertEqual(
            ParagraphBreaker.rewrite(dictated).replacingOccurrences(of: "\n\n", with: " ¶ "),
            expected,
            file: file,
            line: line
        )
    }

    /// 12 words without a topic opening.
    private let filler = "The team counted all boxes in the back room again this morning."

    func testBreaksBeforeSentencesThatOpenATopic() {
        assertParagraphs(
            "The delivery arrived today, but two of the twelve bikes were damaged on the way. "
                + "I sent photos to the supplier. ¶ "
                + "As for the workshop, we are fully booked until December 18. That means we have to move some appointments. ¶ "
                + "Um, and finally, I would like to run a sale on Saturday."
        )
        assertParagraphs(
            "Die Lieferung ist heute gekommen, aber zwei der zwölf Räder sind beim Transport beschädigt worden. "
                + "Ich habe das fotografiert. ¶ "
                + "Das zweite Thema ist die Werkstatt. Wir sind bis zum 18. Dezember ausgebucht. "
                + "Das heißt, wir müssen ein paar Termine schieben. ¶ "
                + "Und zum Schluss würde ich gern am Samstag eine Aktion machen."
        )
    }

    func testKeepsShortTextsAndSimilarWordsTogether() {
        assertParagraphs("I am on my way. Finally, the train is here.")
        assertParagraphs("Ich bin gleich da. Außerdem bringe ich Kuchen mit.")
        assertParagraphs("\(filler) Next week we will count them again in the other hall.")
        assertParagraphs(
            "Wir haben gestern den ganzen Nachmittag lang die neuen Regale im Lager aufgebaut. "
                + "Zum Glück hat das Wetter gehalten. Zum Beispiel konnten wir draußen sägen."
        )
        // The last sentence is too short for a paragraph of its own.
        assertParagraphs("\(filler) Finally, thank you all.")
        XCTAssertEqual(ParagraphBreaker.rewrite(""), "")
        XCTAssertEqual(ParagraphBreaker.rewrite(" \n"), " \n")
    }

    func testBreaksByLengthWithoutATopicOpening() {
        let sentence = "We walked along the river and talked about the old days again."
        let five = Array(repeating: sentence, count: 5).joined(separator: " ")
        // 60 words, then a sentence that leans on the one before, then the next one.
        assertParagraphs("\(five) But we had to go home early because of the rain. ¶ \(sentence) \(sentence)")
        // Fewer than 15 words are left.
        assertParagraphs("\(five) \(sentence)")
        // At 90 words even such a sentence starts a paragraph.
        let leaning = Array(repeating: "But we had to go home early because of the rain.", count: 3).joined(separator: " ")
        assertParagraphs("\(five) \(leaning) ¶ But we had a good time there. \(sentence)")
    }

    func testKeepsListsQuotationsAndHeadingsTogether() {
        assertParagraphs(
            "For the meeting tomorrow I have three points that we need to go through together. "
                + "First, the flu shots. Second, the waiting room needs new chairs. And third, the phone hours change."
        )
        assertParagraphs(
            "Der Kunde hat gestern geschrieben und war ziemlich deutlich in dem, was er wollte. "
                + "Er sagte: „Wir warten seit drei Wochen. Außerdem fehlt uns noch das Angebot von letzter Woche.“ "
                + "Ich rufe ihn morgen an."
        )
        for (opening, closing) in [("“", "”"), ("\"", "\"")] {
            assertParagraphs(
                "\(filler) The customer wrote back (\(opening)We waited three weeks. "
                    + "Finally, the parcel came without the two lamps.\(closing)) and wants a refund."
            )
        }
        // The quotation is closed again, whichever way its marks point.
        for quotation in ["»Wir warten noch.«", "«Wir warten noch.»", "„Wir warten noch.“", "„Wir warten noch.\""] {
            assertParagraphs(
                "Der Kunde hat gestern Abend noch einmal wegen der Lampen geschrieben: \(quotation) "
                    + "Ich rufe ihn an. ¶ Außerdem fehlt uns noch das Angebot von letzter Woche."
            )
        }
        let sentence = "Sie hat uns alle Unterlagen schon am Montag nach dem Termin geschickt."
        assertParagraphs(
            "\(Array(repeating: sentence, count: 5).joined(separator: " ")) ¶ "
                + "Zweites Thema, die Referenzen. Morgen rufe ich beim früheren Arbeitgeber an und frage nach."
        )
    }

    func testKeepsDatesAbbreviationsAndExistingLineBreaks() {
        let sentence = "Sie hat uns alle Unterlagen schon am Montag nach dem Termin geschickt."
        let five = Array(repeating: sentence, count: 5).joined(separator: " ")
        // Neither `14.` nor `Dr.` ends a sentence.
        assertParagraphs("\(five) ¶ Morgen kommt Dr. Albrecht am 14. Dezember mit allen anderen aus der Praxis in die Lindenstraße.")
        assertParagraphs(
            "14. Dezember ist der Tag, an dem wir alle neuen Regale im Lager aufbauen wollen. ¶ "
                + "Außerdem fehlt uns noch das Angebot von letzter Woche."
        )
        // A blank line would end the list.
        for marker in ["-", "*", "•", "1.", "2)"] {
            assertParagraphs("\(marker) \(filler) As for the workshop, we are fully booked until December 18.")
        }
        let lines = "Hallo Anna,\n\nich melde mich wegen des Termins.\n- Punkt eins\n- Punkt zwei"
        XCTAssertEqual(ParagraphBreaker.rewrite(lines), lines)
    }

    func testBreaksByLengthInOtherLanguages() {
        let spanish = "Ayer caminamos por el río y hablamos otra vez de los viejos tiempos."
        assertParagraphs(
            "\(Array(repeating: spanish, count: 5).joined(separator: " ")) ¶ \(spanish) \(spanish)"
        )
        // Japanese has no spaces between sentences or words: 20 characters count as 10 words.
        let japanese = "昨日の会議で新しい受付の仕組みを話した。"
        XCTAssertEqual(
            ParagraphBreaker.rewrite(String(repeating: japanese, count: 8)),
            String(repeating: japanese, count: 6) + "\n\n" + String(repeating: japanese, count: 2)
        )
    }

    func testIsOffByDefault() {
        let suiteName = "ParagraphBreakerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(ParagraphBreaker.isEnabled(in: defaults))
        defaults.set(false, forKey: UserDefaultsKeys.greetingLineBreaksEnabled)
        XCTAssertFalse(GreetingLineBreaker.needsBrowserURL(bundleIdentifier: "com.google.Chrome", defaults: defaults))
        defaults.set(true, forKey: UserDefaultsKeys.automaticParagraphsEnabled)
        XCTAssertTrue(ParagraphBreaker.isEnabled(in: defaults))
        // In a browser only the URL tells a web chat from webmail.
        XCTAssertTrue(GreetingLineBreaker.needsBrowserURL(bundleIdentifier: "com.google.Chrome", defaults: defaults))
    }

    // MARK: - Pipeline

    private let message = "Hi Anna, the delivery arrived today, but some of the new bikes were damaged on the way. "
        + "As for the workshop, we are fully booked until December 18. Best regards, Paul."

    @MainActor
    func testPipelineBreaksParagraphsAfterGreetingLines() async throws {
        try await withPipeline { pipeline in
            let mail = PostProcessingContext(bundleIdentifier: "com.apple.mail", language: "en")
            let plain = try await pipeline.process(text: message, context: mail)
            XCTAssertEqual(
                plain.text,
                "Hi Anna,\n\nThe delivery arrived today, but some of the new bikes were damaged on the way.\n\n"
                    + "As for the workshop, we are fully booked until December 18.\n\nBest regards,\nPaul"
            )
            XCTAssertEqual(plain.appliedSteps, ["Greeting Lines", "Paragraphs"])

            let html = try await pipeline.process(text: message, context: mail, outputFormat: "html")
            XCTAssertEqual(
                html.text,
                "<p>Hi Anna,</p>\n<p>The delivery arrived today, but some of the new bikes were damaged on the way.</p>\n"
                    + "<p>As for the workshop, we are fully booked until December 18.</p>\n<p>Best regards,</p>\n<p>Paul</p>"
            )
        }
    }

    @MainActor
    func testPipelineKeepsAMarkdownListItemTogether() async throws {
        try await withPipeline { pipeline in
            let item = "The delivery arrived today, but some of the new bikes were damaged on the way. "
                + "As for the workshop, we are fully booked until December 18."
            let mail = PostProcessingContext(bundleIdentifier: "com.apple.mail", language: "en")
            let list = try await pipeline.process(text: "bullet \(item)", context: mail, outputFormat: "markdown")
            XCTAssertEqual(list.text, "- \(item)")
            let text = try await pipeline.process(text: item, context: mail, outputFormat: "markdown")
            XCTAssertEqual(text.text, item.replacingOccurrences(of: " As for", with: "\n\nAs for"))
        }
    }

    @MainActor
    func testPipelineLeavesParagraphsToTheEngineAndTheModel() async throws {
        try await withPipeline { pipeline in
            let mail = PostProcessingContext(bundleIdentifier: "com.apple.mail", language: "en")
            // The engine wrote a paragraph of its own.
            let laidOut = message.replacingOccurrences(of: "Hi Anna, the", with: "Hello team.\n\nThe")
            let engine = try await pipeline.process(text: laidOut, context: mail)
            XCTAssertFalse(engine.appliedSteps.contains("Paragraphs"))
            XCTAssertTrue(engine.text.hasPrefix("Hello team.\n\nThe delivery arrived"), engine.text)

            var modelInput: String?
            let workflow = try await pipeline.process(text: message, context: mail, llmHandler: { text in
                modelInput = text
                return "Rewritten."
            })
            XCTAssertEqual(workflow.text, "Rewritten.")
            XCTAssertFalse(workflow.appliedSteps.contains("Paragraphs"))
            XCTAssertEqual(modelInput?.contains("on the way. As for the workshop"), true)
        }
    }

    @MainActor
    func testPipelineKeepsChatsTerminalsAndUnknownWebPagesOnOneLine() async throws {
        try await withPipeline { pipeline in
            for bundleIdentifier in ["com.tinyspeck.slackmacgap", "com.apple.Terminal", "com.microsoft.VSCode", "com.google.Chrome"] {
                let result = try await pipeline.process(
                    text: message,
                    context: PostProcessingContext(bundleIdentifier: bundleIdentifier, language: "en")
                )
                XCTAssertEqual(result.text, message, bundleIdentifier)
            }

            // A text without a greeting still waits for the URL of the page.
            let chrome = PostProcessingContext(bundleIdentifier: "com.google.Chrome", language: "en")
            let text = "The delivery arrived today, but some of the new bikes were damaged on the way. "
                + "As for the workshop, we are fully booked until December 18."
            let webChat = try await pipeline.process(text: text, context: chrome, pendingBrowserURL: {
                "https://app.slack.com/client/T1/C1"
            })
            XCTAssertEqual(webChat.text, text)
            let webmail = try await pipeline.process(text: text, context: chrome, pendingBrowserURL: {
                "https://mail.google.com/mail/u/0/"
            })
            XCTAssertEqual(webmail.text, text.replacingOccurrences(of: " As for", with: "\n\nAs for"))
        }
    }

    @MainActor
    private func withPipeline(_ body: @MainActor (PostProcessingPipeline) async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let keys = [
            UserDefaultsKeys.automaticParagraphsEnabled,
            UserDefaultsKeys.greetingLineBreaksEnabled,
            UserDefaultsKeys.appFormattingEnabled,
        ]
        let previousValues = keys.map { defaults.object(forKey: $0) }
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        let previousPluginManager = PluginManager.shared
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileDefaultsName = "ParagraphBreakerTests-\(UUID().uuidString)"
        defer {
            for (key, value) in zip(keys, previousValues) { defaults.set(value, forKey: key) }
            PluginManager.shared = previousPluginManager
            UserDefaults().removePersistentDomain(forName: profileDefaultsName)
            try? FileManager.default.removeItem(at: appSupportDirectory)
        }
        for key in keys { defaults.set(true, forKey: key) }

        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            appFormatterService: AppFormatterService(),
            punctuationStrategyResolver: PunctuationStrategyResolver(
                profileStore: DictationPunctuationProfileStore(
                    defaults: UserDefaults(suiteName: profileDefaultsName)!,
                    storageKey: profileDefaultsName
                )
            )
        )
        pipeline.terminalBundleIdentifiersProvider = { [] }
        try await body(pipeline)
    }
}
