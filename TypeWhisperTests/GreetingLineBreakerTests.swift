import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

/// The rules of `GreetingLineBreaker`, kept in sync with the iPhone app's tests.
final class GreetingLineBreakerTests: XCTestCase {
    private let breaker = GreetingLineBreaker(names: ["deVries", "Pratik"])

    func testEmailsGetTheirGreetingAndSignOffOnLinesOfTheirOwn() {
        let cases: [(transcript: String, language: String?, expected: String)] = [
            (
                "Hi Anna, thanks for the update. Best regards, Paul.",
                "en",
                "Hi Anna,\n\nThanks for the update.\n\nBest regards,\nPaul"
            ),
            // A closing without a comma gets one in English.
            (
                "Hi Anna, see you tomorrow. Best regards Paul",
                "en",
                "Hi Anna,\n\nSee you tomorrow.\n\nBest regards,\nPaul"
            ),
            // German keeps the lowercase after the greeting and writes no comma after the closing.
            (
                "Hallo Frau Müller, vielen Dank für Ihre Nachricht. Viele Grüße, Paul",
                "de",
                "Hallo Frau Müller,\n\nvielen Dank für Ihre Nachricht.\n\nViele Grüße\nPaul"
            ),
            (
                "Sehr geehrte Damen und Herren, ich schreibe Ihnen wegen der Rechnung. Mit freundlichen Grüßen Paul Becker",
                "de",
                "Sehr geehrte Damen und Herren,\n\nich schreibe Ihnen wegen der Rechnung.\n\nMit freundlichen Grüßen\nPaul Becker"
            ),
            (
                "Liebe Anna, wie geht's? Liebe Grüße, Paul",
                "de",
                "Liebe Anna,\n\nwie geht's?\n\nLiebe Grüße\nPaul"
            ),
            (
                "Dear Sir or Madam, I am writing about my order. Yours sincerely, Jane Doe.",
                "en",
                "Dear Sir or Madam,\n\nI am writing about my order.\n\nYours sincerely,\nJane Doe"
            ),
            ("Hola Juan, ¿qué tal? Saludos, Ana", "es", "Hola Juan,\n\n¿Qué tal?\n\nSaludos,\nAna"),
            (
                "Bonjour Marie, je vous écris au sujet de la facture. Cordialement, Paul",
                "fr",
                "Bonjour Marie,\n\nJe vous écris au sujet de la facture.\n\nCordialement,\nPaul"
            ),
            (
                "Ciao Paolo, ti scrivo per la fattura. Cordiali saluti, Anna",
                "it",
                "Ciao Paolo,\n\nti scrivo per la fattura.\n\nCordiali saluti,\nAnna"
            ),
            // Without a language, the greeting decides about the capital.
            ("Guten Morgen Anna, kurze Frage.", nil, "Guten Morgen Anna,\n\nkurze Frage."),
            (
                "Hi team, quick update: the build is green. Cheers, Tom",
                nil,
                "Hi team,\n\nQuick update: the build is green.\n\nCheers,\nTom"
            ),
        ]
        for (transcript, language, expected) in cases {
            XCTAssertEqual(breaker.rewrite(transcript, language: language), expected, transcript)
        }
    }

    func testGreetingWithAnAddressGetsALineOfItsOwn() {
        let cases: [(transcript: String, expected: String)] = [
            ("Hi Anna, thanks for the update.", "Hi Anna,\n\nThanks for the update."),
            // With the comma that speech engines write after the greeting.
            ("Hi, Anna, thanks for the update.", "Hi, Anna,\n\nThanks for the update."),
            ("Hey Pratik! Quick question about the invoice.", "Hey Pratik!\n\nQuick question about the invoice."),
            ("Hi Anna. Thanks for the update.", "Hi Anna.\n\nThanks for the update."),
            ("Hola Juan: gracias por tu mensaje.", "Hola Juan:\n\nGracias por tu mensaje."),
            ("Dear Mr. Smith, I hope you are well.", "Dear Mr. Smith,\n\nI hope you are well."),
            // Spanish and Italian titles keep their name.
            ("Estimada Sra. García, le escribo sobre la factura.", "Estimada Sra. García,\n\nLe escribo sobre la factura."),
            ("Gentile Sig. Rossi, le scrivo per la fattura.", "Gentile Sig. Rossi,\n\nle scrivo per la fattura."),
            ("Egregio Dott. Bianchi, la ringrazio.", "Egregio Dott. Bianchi,\n\nla ringrazio."),
            ("Hi everyone, the build is green.", "Hi everyone,\n\nThe build is green."),
            ("Hallo zusammen, das Meeting fällt aus.", "Hallo zusammen,\n\ndas Meeting fällt aus."),
            ("Ciao a tutti, la riunione è annullata.", "Ciao a tutti,\n\nla riunione è annullata."),
            ("To whom it may concern, I recommend Anna.", "To whom it may concern,\n\nI recommend Anna."),
            ("Madame, Monsieur, je vous écris.", "Madame, Monsieur,\n\nJe vous écris."),
            // Dictionary terms count as names.
            ("Hi deVries, quick question.", "Hi deVries,\n\nQuick question."),
            // Several addresses, joined by a conjunction or each with its own greeting.
            ("Hi Anna and Tom, the build is green.", "Hi Anna and Tom,\n\nThe build is green."),
            ("Hi Anna, Tom and Lisa, the build is green.", "Hi Anna, Tom and Lisa,\n\nThe build is green."),
            ("Liebe Anna, lieber Tom, danke für den Abend.", "Liebe Anna, lieber Tom,\n\ndanke für den Abend."),
            ("Hallo Anna, hallo Tom, kurze Frage.", "Hallo Anna, hallo Tom,\n\nkurze Frage."),
            ("Liebe Anna und lieber Tom, danke für den Abend.", "Liebe Anna und lieber Tom,\n\ndanke für den Abend."),
            // Names in the message are no further addresses.
            (
                "Hi Anna, John Smith, our new hire, starts Monday.",
                "Hi Anna,\n\nJohn Smith, our new hire, starts Monday."
            ),
            ("Hallo Anna, liebe Grüße, Tom", "Hallo Anna,\n\nLiebe Grüße\nTom"),
            // A word with a capital inside keeps its case.
            ("Hi Anna, iPhone builds are ready.", "Hi Anna,\n\niPhone builds are ready."),
            // An emoji comes before the first word; a mention keeps its case.
            ("Hi Anna, 👋 thanks for the update.", "Hi Anna,\n\n👋 Thanks for the update."),
            ("Hi Anna, @tom can you check?", "Hi Anna,\n\n@tom can you check?"),
            // Every line that starts with a greeting counts.
            ("Notes\nHi Anna, see below.", "Notes\nHi Anna,\n\nSee below."),
        ]
        for (transcript, expected) in cases {
            XCTAssertEqual(breaker.rewrite(transcript, language: "en"), expected, transcript)
        }
    }

    func testSignOffGetsLinesOfItsOwn() {
        let cases: [(transcript: String, expected: String)] = [
            ("Best regards, Paul", "Best regards,\nPaul"),
            ("Thanks for your help. Best regards.", "Thanks for your help.\n\nBest regards,"),
            ("Hello, it's me. Kind regards, Anna", "Hello, it's me.\n\nKind regards,\nAnna"),
            // A name with a closing word in it.
            ("Thanks for the help. Best regards, Grace Love", "Thanks for the help.\n\nBest regards,\nGrace Love"),
            // After an emoji that ends a sentence.
            ("Hi Anna, see you at 8 🙂 Best, Tom", "Hi Anna,\n\nSee you at 8 🙂\n\nBest,\nTom"),
            // A closing that starts a line already stays there.
            ("Some notes.\nThanks, Anna", "Some notes.\nThanks,\nAnna"),
            // The whitespace at the end stays.
            ("See you. Kind regards, Paul\n", "See you.\n\nKind regards,\nPaul\n"),
            ("Danke für die Hilfe. Liebe Grüße", "Danke für die Hilfe.\n\nLiebe Grüße"),
            ("Liebe Grüße, Anna", "Liebe Grüße\nAnna"),
            ("Hi Tom, great job on the release. Thanks, Anna", "Hi Tom,\n\nGreat job on the release.\n\nThanks,\nAnna"),
            // A time is no sentence end.
            ("Hi Anna, see you at 3:30. Cheers, Tom", "Hi Anna,\n\nSee you at 3:30.\n\nCheers,\nTom"),
            // A comma before a closing with a name becomes a period.
            (
                "Anbei die Unterlagen, mit freundlichen Grüßen Paul Becker.",
                "Anbei die Unterlagen.\n\nMit freundlichen Grüßen\nPaul Becker"
            ),
            ("Hi Anna, I'll send it tomorrow, best regards, Paul", "Hi Anna,\n\nI'll send it tomorrow.\n\nBest regards,\nPaul"),
            // Thanks after a comma stays in the sentence.
            ("Hello Tom, see you tomorrow, thanks, Anna.", "Hello Tom,\n\nSee you tomorrow, thanks, Anna."),
            // A name already on the next line, as after a spoken new line.
            ("Hi Anna, thanks for your help. Best regards,\nPaul", "Hi Anna,\n\nThanks for your help.\n\nBest regards,\nPaul"),
            ("Thanks for the help. Best regards,\nGrace Love", "Thanks for the help.\n\nBest regards,\nGrace Love"),
            ("Danke für die Hilfe. Liebe Grüße\nAnna", "Danke für die Hilfe.\n\nLiebe Grüße\nAnna"),
            // A day after `see you` is no name.
            ("Hi Anna, see you Monday.", "Hi Anna,\n\nSee you Monday."),
            ("Hi Anna, the draft is ready. See you Friday.", "Hi Anna,\n\nThe draft is ready. See you Friday."),
            ("Hallo Anna, alles klar. Bis bald Montag.", "Hallo Anna,\n\nalles klar. Bis bald Montag."),
            // The period of initials or `Jr.` after the name stays.
            ("Update ready. Best regards,\nJ.-P.", "Update ready.\n\nBest regards,\nJ.-P."),
            ("Update ready. Best regards, A.B.", "Update ready.\n\nBest regards,\nA.B."),
            ("Update ready. Best regards, Paul Jr.", "Update ready.\n\nBest regards,\nPaul Jr."),
            ("Update ready. Best regards, Paul B.", "Update ready.\n\nBest regards,\nPaul B."),
        ]
        for (transcript, expected) in cases {
            XCTAssertEqual(breaker.rewrite(transcript), expected, transcript)
        }
    }

    func testChatsAndSentencesStayAsTheyAre() {
        let unchanged = [
            // No address after the greeting.
            "Hi, how are you?",
            "Hello, it's me.",
            "Hi, I'm Paul.",
            "Hallo, wie geht's?",
            // Answers in the other languages are no names either.
            "Bonjour, Merci! À demain.",
            "Hola, Gracias. Hasta luego.",
            "Ciao, Grazie! A domani.",
            // Nothing after it on the line.
            "Hi Anna!",
            "Hi Anna,\n\nthanks for the update.",
            // No punctuation after the address.
            "Hey Pratik 👋 quick question",
            "Hi Dr. Smith is on leave.",
            "Morning meeting is at 9, see you there.",
            // Greetings inside a sentence.
            "I said hi, Anna, to the team.",
            // Closings that are no sign-off.
            "Give Tom my best regards.",
            "Best regards to your mother.",
            "Grüße an Anna.",
            "Viele Grüße aus Berlin, Paul",
            "Richte Tom aus, viele Grüße von mir.",
            "Please pass on, best regards to your team.",
            "Sag Anna, liebe Grüße",
            // A closing in a sentence before a line of its own.
            "Best regards to your mother.\nAnna",
            "Best regards",
            "See you tomorrow, Anna.",
            // Thanks without a greeting more often thanks the person.
            "Great job on the release. Thanks, Anna",
            "Thanks, Anna",
            "Can you send the report? Thanks.",
            "Danke, Anna!",
            // A greeting that is a closing.
            "Liebe Grüße und bis bald, Paul",
        ]
        for transcript in unchanged {
            XCTAssertEqual(breaker.rewrite(transcript), transcript, transcript)
        }
    }

    func testThanksToTheGreetedPersonOrAGroupStays() {
        // The message thanks the person it greets.
        XCTAssertEqual(
            breaker.rewrite("Hi Anna, see you at 3. Thanks, Anna.", language: "en"),
            "Hi Anna,\n\nSee you at 3. Thanks, Anna."
        )
        XCTAssertEqual(
            breaker.rewrite("Hi Anna,\nsee you at 3. Thanks, Anna.", language: "en"),
            "Hi Anna,\nsee you at 3. Thanks, Anna."
        )
        XCTAssertEqual(breaker.rewrite("Hi Anna and Tom,\nsee you. Thanks, Tom"), "Hi Anna and Tom,\nsee you. Thanks, Tom")
        // A group is no name below a closing.
        XCTAssertEqual(
            breaker.rewrite("Hi team, the build is green. Thanks, everyone.", language: "en"),
            "Hi team,\n\nThe build is green. Thanks, everyone."
        )
        XCTAssertEqual(
            breaker.rewrite("Hola a todos,\nnos vemos. Gracias, a todos."),
            "Hola a todos,\nnos vemos. Gracias, a todos."
        )
    }

    func testSettingIsOnByDefault() throws {
        let suiteName = "GreetingLineBreakerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(GreetingLineBreaker.isEnabledByDefault)
        XCTAssertTrue(GreetingLineBreaker.isEnabled(in: defaults))
        defaults.set(false, forKey: UserDefaultsKeys.greetingLineBreaksEnabled)
        XCTAssertFalse(GreetingLineBreaker.isEnabled(in: defaults))
    }

    /// In a browser only the URL tells a web chat from webmail, so dictation waits for it.
    func testNeedsTheURLOfABrowser() throws {
        let suiteName = "GreetingLineBreakerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(GreetingLineBreaker.needsBrowserURL(bundleIdentifier: "com.google.Chrome", defaults: defaults))
        XCTAssertTrue(GreetingLineBreaker.needsBrowserURL(bundleIdentifier: "com.apple.Safari", defaults: defaults))
        XCTAssertFalse(GreetingLineBreaker.needsBrowserURL(bundleIdentifier: "com.apple.mail", defaults: defaults))
        XCTAssertFalse(GreetingLineBreaker.needsBrowserURL(bundleIdentifier: nil, defaults: defaults))
        defaults.set(false, forKey: UserDefaultsKeys.greetingLineBreaksEnabled)
        XCTAssertFalse(GreetingLineBreaker.needsBrowserURL(bundleIdentifier: "com.google.Chrome", defaults: defaults))
    }

    @MainActor
    func testSkipsChatsTerminalsAndCodeEditors() {
        func applies(_ bundleIdentifier: String?, url: String? = nil, terminals: [String] = []) -> Bool {
            GreetingLineBreaker.applies(bundleIdentifier: bundleIdentifier, url: url, terminalBundleIdentifiers: terminals)
        }

        XCTAssertTrue(applies("com.apple.mail"))
        XCTAssertTrue(applies("com.apple.TextEdit"))
        XCTAssertTrue(applies(nil))
        XCTAssertTrue(applies("com.google.Chrome", url: "https://mail.google.com/mail/u/0/"))
        XCTAssertFalse(applies("com.tinyspeck.slackmacgap"))
        XCTAssertFalse(applies("com.apple.MobileSMS"))
        XCTAssertFalse(applies("net.whatsapp.WhatsApp"))
        XCTAssertFalse(applies("com.google.Chrome", url: "https://web.whatsapp.com/"))
        XCTAssertFalse(applies("com.apple.Terminal"))
        XCTAssertFalse(applies("com.microsoft.VSCode"))
        XCTAssertFalse(applies("com.panic.Nova"))
        XCTAssertFalse(applies("com.jetbrains.pycharm"))
        // In a browser only the URL tells a web chat from webmail.
        XCTAssertFalse(applies("com.google.Chrome"))
        XCTAssertFalse(applies("org.mozilla.firefox"))
        XCTAssertFalse(applies("com.example.term", terminals: ["com.example.term"]))
    }

    @MainActor
    func testPipelineBreaksLinesAfterSpokenPunctuationExceptInChats() async throws {
        try await withPipeline(lineBreaksEnabled: true) { pipeline in
            let mail = try await pipeline.process(
                text: "Hi, Anna, thanks for the update. Best regards, Paul.",
                context: PostProcessingContext(bundleIdentifier: "com.apple.mail", language: "en")
            )
            XCTAssertEqual(mail.text, "Hi Anna,\n\nThanks for the update.\n\nBest regards,\nPaul")
            XCTAssertEqual(mail.appliedSteps, ["Greeting Comma", "Greeting Lines"])

            // Spoken punctuation joins lines into one, so the line step comes after it and
            // sees the dictated comma.
            let spoken = try await pipeline.process(
                text: "Hi Anna comma thanks for the update",
                context: PostProcessingContext(bundleIdentifier: "com.apple.mail", language: "en"),
                dictationContext: DictationRuntimeContext(
                    engineId: "parakeet",
                    modelId: "parakeet-v3",
                    configuredLanguage: "en",
                    detectedLanguage: nil
                )
            )
            XCTAssertEqual(spoken.text, "Hi Anna,\n\nThanks for the update")

            let slack = try await pipeline.process(
                text: "Hi, Anna, thanks for the update. Best regards, Paul.",
                context: PostProcessingContext(bundleIdentifier: "com.tinyspeck.slackmacgap", language: "en")
            )
            XCTAssertEqual(slack.text, "Hi Anna, thanks for the update. Best regards, Paul.")
            XCTAssertEqual(slack.appliedSteps, ["Greeting Comma"])
        }

        try await withPipeline(lineBreaksEnabled: false) { pipeline in
            let result = try await pipeline.process(
                text: "Hi Anna, thanks for the update.",
                context: PostProcessingContext(bundleIdentifier: "com.apple.mail", language: "en")
            )
            XCTAssertEqual(result.text, "Hi Anna, thanks for the update.")
            XCTAssertEqual(result.appliedSteps, [])
        }
    }

    /// With HTML output the formatter has made `<p>` paragraphs before the step runs. The step
    /// lays out their text and makes each line a paragraph. Other HTML, such as a list, stays.
    @MainActor
    func testPipelineLaysOutHTMLParagraphs() async throws {
        try await withPipeline(lineBreaksEnabled: true, appFormatting: true) { pipeline in
            let mailContext = PostProcessingContext(bundleIdentifier: "com.apple.mail", language: "en")
            let parakeet = DictationRuntimeContext(
                engineId: "parakeet",
                modelId: "parakeet-v3",
                configuredLanguage: "en",
                detectedLanguage: nil
            )
            let message = "Hi Anna, thanks for the update. Best regards, Paul."
            let html = "<p>Hi Anna,</p>\n<p>Thanks for the update.</p>\n<p>Best regards,</p>\n<p>Paul</p>"

            let automatic = try await pipeline.process(text: message, context: mailContext, outputFormat: "auto")
            XCTAssertEqual(automatic.text, html)
            XCTAssertEqual(automatic.appliedSteps, ["Formatting", "Greeting Lines"])

            let explicit = try await pipeline.process(text: message, context: mailContext, outputFormat: "html")
            XCTAssertEqual(explicit.text, html)

            let escaped = try await pipeline.process(
                text: "Hi Anna, the Q&A is at 3. Best regards, Paul.",
                context: mailContext,
                outputFormat: "html"
            )
            XCTAssertEqual(
                escaped.text,
                "<p>Hi Anna,</p>\n<p>The Q&amp;A is at 3.</p>\n<p>Best regards,</p>\n<p>Paul</p>"
            )

            // A line that starts with `Bullet` after the layout stays a paragraph.
            let bullet = try await pipeline.process(
                text: "Hi Anna, bullet trains are fast.",
                context: mailContext,
                outputFormat: "html"
            )
            XCTAssertEqual(bullet.text, "<p>Hi Anna,</p>\n<p>Bullet trains are fast.</p>")

            // Spoken punctuation writes a dictated comma before the line step looks for it.
            let spoken = try await pipeline.process(
                text: "Hi Anna comma thanks for the update",
                context: mailContext,
                dictationContext: parakeet,
                outputFormat: "html"
            )
            XCTAssertEqual(spoken.text, "<p>Hi Anna,</p>\n<p>Thanks for the update</p>")

            // A list keeps its items, also when spoken punctuation applies.
            let list = try await pipeline.process(
                text: "Hi Anna comma please bring\n- milk\n- eggs",
                context: mailContext,
                dictationContext: parakeet,
                outputFormat: "html"
            )
            XCTAssertTrue(list.text.contains("<li>milk</li>"), list.text)
            XCTAssertTrue(list.text.contains("<li>eggs</li>"), list.text)

            let markdown = try await pipeline.process(
                text: message,
                context: PostProcessingContext(bundleIdentifier: "md.obsidian", language: "en"),
                outputFormat: "auto"
            )
            XCTAssertEqual(markdown.text, "Hi Anna,\n\nThanks for the update.\n\nBest regards,\nPaul")
        }
    }

    /// A cancel while the step waits for the browser URL stops the run before the model.
    @MainActor
    func testPipelineStopsBeforeTheModelWhenCancelledDuringTheURLWait() async throws {
        try await withPipeline(lineBreaksEnabled: true) { pipeline in
            let modelRuns = ModelRunCounter()
            let run = Task { @MainActor in
                try await pipeline.process(
                    text: "Hi Anna, thanks for the update.",
                    context: PostProcessingContext(bundleIdentifier: "com.google.Chrome", language: "en"),
                    llmHandler: { text in
                        modelRuns.count += 1
                        return text
                    },
                    pendingBrowserURL: {
                        withUnsafeCurrentTask { $0?.cancel() }
                        return "https://mail.google.com/mail/u/0/"
                    }
                )
            }
            do {
                _ = try await run.value
                XCTFail("The cancelled run finished")
            } catch is CancellationError {}
            XCTAssertEqual(modelRuns.count, 0)
        }
    }

    /// In a browser whose URL is still being looked up, the step waits for it only when it
    /// would change the text, so a web chat keeps its message on one line.
    @MainActor
    func testPipelineWaitsForTheBrowserURLOnlyWhenItWouldBreakLines() async throws {
        try await withPipeline(lineBreaksEnabled: true) { pipeline in
            let chrome = PostProcessingContext(bundleIdentifier: "com.google.Chrome", language: "en")
            let message = "Hi Anna, thanks for the update."
            var lookups = 0

            let webChat = try await pipeline.process(text: message, context: chrome, pendingBrowserURL: {
                lookups += 1
                return "https://app.slack.com/client/T1/C1"
            })
            XCTAssertEqual(webChat.text, message)

            let webmail = try await pipeline.process(text: message, context: chrome, pendingBrowserURL: {
                lookups += 1
                return "https://mail.google.com/mail/u/0/"
            })
            XCTAssertEqual(webmail.text, "Hi Anna,\n\nThanks for the update.")
            XCTAssertEqual(lookups, 2)

            // Without a URL the step can't tell a web chat apart, so the text stays.
            let unknown = try await pipeline.process(text: message, context: chrome, pendingBrowserURL: {
                lookups += 1
                return nil
            })
            XCTAssertEqual(unknown.text, message)
            XCTAssertEqual(lookups, 3)

            let noGreeting = try await pipeline.process(text: "See you tomorrow.", context: chrome, pendingBrowserURL: {
                lookups += 1
                return "https://app.slack.com/client/T1/C1"
            })
            XCTAssertEqual(noGreeting.text, "See you tomorrow.")
            XCTAssertEqual(lookups, 3)
        }
    }

    @MainActor
    private final class ModelRunCounter {
        var count = 0
    }

    @MainActor
    private func withPipeline(
        lineBreaksEnabled: Bool,
        appFormatting: Bool = false,
        _ body: @MainActor (PostProcessingPipeline) async throws -> Void
    ) async throws {
        let defaults = UserDefaults.standard
        let previousValue = defaults.object(forKey: UserDefaultsKeys.greetingLineBreaksEnabled)
        let previousCommaValue = defaults.object(forKey: UserDefaultsKeys.greetingCommaRemovalEnabled)
        let previousFormattingValue = defaults.object(forKey: UserDefaultsKeys.appFormattingEnabled)
        let appSupportDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        let previousPluginManager = PluginManager.shared
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        let profileDefaultsName = "GreetingLineBreakerTests-\(UUID().uuidString)"
        defer {
            defaults.set(previousValue, forKey: UserDefaultsKeys.greetingLineBreaksEnabled)
            defaults.set(previousCommaValue, forKey: UserDefaultsKeys.greetingCommaRemovalEnabled)
            defaults.set(previousFormattingValue, forKey: UserDefaultsKeys.appFormattingEnabled)
            PluginManager.shared = previousPluginManager
            UserDefaults().removePersistentDomain(forName: profileDefaultsName)
            try? FileManager.default.removeItem(at: appSupportDirectory)
        }
        defaults.set(lineBreaksEnabled, forKey: UserDefaultsKeys.greetingLineBreaksEnabled)
        defaults.set(true, forKey: UserDefaultsKeys.greetingCommaRemovalEnabled)
        defaults.set(appFormatting, forKey: UserDefaultsKeys.appFormattingEnabled)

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
            appFormatterService: appFormatting ? AppFormatterService() : nil,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: rulesLoader),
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
