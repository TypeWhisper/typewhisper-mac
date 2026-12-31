import CryptoKit
import Foundation
import TypeWhisperPluginSDK
import TypeWhisperPluginSDKTesting
import XCTest
@testable import TinyASRPlugin

final class TinyASRPluginTests: XCTestCase {
    // MARK: - Languages

    func testDictionaryTermsReachTheEngineInFilesAndLiveSessions() async throws {
        let (plugin, engine, _) = try makePlugin(packs: ["fr-de"])
        XCTAssertEqual(plugin.dictionaryTermsSupport, .supported)
        let hints = (0..<70).map { PluginDictionaryTermHint(text: "Term\($0)") }
        _ = try await plugin.transcribe(
            audio: Self.audio, language: "de", translate: false, prompt: nil, dictionaryTermHints: hints
        )
        _ = try await plugin.createLiveTranscriptionSession(
            language: "de", translate: false, prompt: nil, dictionaryTermHints: Array(hints.prefix(2))
        ) { _ in true }
        _ = try await plugin.transcribe(audio: Self.audio, language: "de", translate: false, prompt: "Grafana, Kafka")
        XCTAssertEqual(engine.terms.value.map(\.count), [70, 2, 2])
        XCTAssertEqual(engine.terms.value.last, ["Grafana", "Kafka"])
    }

    func testTermsGetTheirOwnSpellingAndOrdinaryWordsStay() {
        let terms = TinyASRTerms(["TypeWhisper", "PostgreSQL", "Notion", "IT", "Claude Code", "Diabetes mellitus", "helicobacter pylori"])
        func spelled(_ text: String) -> String {
            terms.applySpelling(to: text.split(separator: " ").map {
                RecognizedWord(text: String($0), start: 0, end: 1)
            }).transcript
        }
        XCTAssertEqual(spelled("Mit Typewhisper. Und typewhisper-App, \"Type Whisper\"!"), "Mit TypeWhisper. Und TypeWhisper-App, \"TypeWhisper\"!")
        XCTAssertEqual(spelled("Typewhispers Version von Postgresql"), "TypeWhispers Version von PostgreSQL")
        XCTAssertEqual(spelled("Mit claude code, nicht claude, code."), "Mit Claude Code, nicht claude, code.")
        XCTAssertEqual(spelled("Diabetes Mellitus und helicobacter Pylori."), "Diabetes mellitus und helicobacter pylori.")
        XCTAssertEqual(spelled("a notion of it, I type, whisper and typewhisperer"), "a notion of it, I type, whisper and typewhisperer")
    }

    @MainActor func testTheHelperNamesTheCommitItWasBuiltFrom() throws {
        let path = try XCTUnwrap(TinyASRSettingsView.helperSource).path
        XCTAssertNotNil(path.wholeMatch(of: /\/TypeWhisper\/typewhisper-mac\/tree\/[0-9a-f]{40}\/Vendor\/TinyASRHelper/), path)
    }

    func testEveryLanguageToChooseHasItsOwnName() {
        let languages = TinyASRCatalog.languages
        for locale in ["en", "de"].map(Locale.init) {
            let names = Dictionary(grouping: languages) { $0.displayName(locale: locale) }
            XCTAssertEqual(names.filter { $0.value.count > 1 || $0.key == $0.value[0].code }.keys.sorted(), [])
        }
        let codes = languages.map(\.code)
        XCTAssertTrue(Set(["en", "no", "nn", "sr", "sr-Latn", "zh-Hans", "zh-Hant", "uz-Latn", "uz-Cyrl"]).isSubset(of: codes))
        XCTAssertFalse(codes.contains("zh") || codes.contains("uz"))
    }

    func testLanguageCodesFindTheirPack() throws {
        let packs = TinyASRCatalog.packs
        func engineCode(_ code: String) -> String? { TinyASRCatalog.target(for: code, in: packs)?.language.engineCode }
        XCTAssertEqual(TinyASRCatalog.target(for: "en", in: packs)?.pack.id, "en-ru-uk")
        XCTAssertEqual(TinyASRCatalog.target(for: "de-DE", in: packs)?.pack.id, "fr-de")
        XCTAssertEqual(engineCode("pt-BR"), "pt")
        XCTAssertEqual(engineCode("nb"), "no-Bokmål")
        XCTAssertEqual(engineCode("zh"), "zh-Hans")
        XCTAssertEqual(engineCode("zh_TW"), "zh-Hant")
        XCTAssertEqual(engineCode("zh-Hant-HK"), "zh-Hant")
        XCTAssertNil(engineCode("eo"))
        let romance = packs.filter { $0.id == "en-es-it-pt" }
        XCTAssertEqual(TinyASRCatalog.target(for: "en", in: romance)?.pack.id, "en-es-it-pt")
    }

    func testDetectionOffersEachLanguageOnce() {
        let packs = TinyASRCatalog.packs.filter { ["en-ru-uk", "en-es-it-pt", "zh"].contains($0.id) }
        let targets = TinyASRCatalog.detectionTargets(among: ["en", "zh-Hant", "zh-Hans", "es"], in: packs)
        XCTAssertEqual(targets.map(\.language.code), ["en", "zh-Hant", "es"])
        XCTAssertEqual(TinyASRCatalog.detectionTargets(among: ["es", "de", "en"], in: packs).map(\.language.code), ["es", "en"])
    }

    // MARK: - Installation

    func testInstallVerifiesUnpacksAndRemovesFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        // "tiny" with a file name in the header, as gzip writes it.
        let archive = try XCTUnwrap(Data(base64Encoded: "H4sICAAAAAAAA2EAK8nMqwQAyZe4UAQAAAA="))
        XCTAssertEqual(try TinyASRPackStore.unzipped(archive), Data("tiny".utf8))
        XCTAssertThrowsError(try TinyASRPackStore.unzipped(archive.dropLast(9)))

        var store = TinyASRPackStore(pluginDataDirectory: folder)
        store.fetch = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try archive.write(to: url)
            return url
        }
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let file = TinyASRFile(name: "x.tzf", size: Int64(archive.count), sha256: digest)
        for shared in [TinyASRCatalog.voiceActivity, TinyASRCatalog.languageDetector] {
            try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
            try Data([1]).write(to: store.url(of: shared))
        }
        try await store.install(TinyASRPack(id: "x", file: file, languages: [])) { _ in }
        XCTAssertEqual(try Data(contentsOf: store.url(of: file)), Data("tiny".utf8))

        let damaged = TinyASRCatalog.packs[0]
        do {
            try await store.install(damaged) { _ in }
            XCTFail("installed a damaged file")
        } catch {
            XCTAssertEqual(error as? TinyASRPluginError, .verificationFailed(damaged.file.name))
        }
        XCTAssertFalse(store.isInstalled(damaged.file))

        try Data([1]).write(to: store.url(of: damaged.file))
        XCTAssertEqual(store.installedPacks(), [damaged])
        try store.remove(damaged)
        XCTAssertFalse(store.isInstalled(TinyASRCatalog.voiceActivity))
    }

    func testLanguagesShareTheirFiles() async throws {
        let (plugin, _, host) = try makePlugin(packs: ["fr-de", "en-ru-uk"], languages: ["de", "en"])
        let store = TinyASRPackStore(pluginDataDirectory: host.pluginDataDirectory)
        func language(_ code: String) throws -> TinyASRLanguage { try XCTUnwrap(TinyASRCatalog.languages.first { $0.code == code }) }
        XCTAssertEqual(plugin.languages.map(\.code), ["de", "en"])
        XCTAssertEqual(plugin.downloadedModels.map(\.languageCount), [1, 1])

        // French comes with German: ready at once, and its files stay until both are gone.
        plugin.add(try language("fr"))
        XCTAssertEqual(plugin.status(of: try language("fr")), .ready)
        await plugin.remove(try language("de"))
        XCTAssertEqual(store.installedPacks().map(\.id), ["fr-de", "en-ru-uk"])
        await plugin.remove(try language("fr"))
        XCTAssertEqual(store.installedPacks().map(\.id), ["en-ru-uk"])
        XCTAssertEqual(host.userDefault(forKey: "languages") as? [String], ["en"])

        try await plugin.deleteDownloadedModel("en-ru-uk")
        XCTAssertEqual(plugin.languages, [])
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.installedBytes, 0)
    }

    func testALanguageShowsItsDownload() async throws {
        let host = try PluginTestHostServices()
        addTeardownBlock { host.cleanup() }
        var store = TinyASRPackStore(pluginDataDirectory: host.pluginDataDirectory)
        let requested = Recorded<[String]>([])
        let failing = Recorded(false)
        store.fetch = { file, onProgress in
            requested.update { $0.append(file.name) }
            if failing.value { throw URLError(.notConnectedToInternet) }
            onProgress(0.5)
            try await Task.sleep(for: .seconds(60))
            throw URLError(.timedOut)
        }
        let plugin = TinyASRPlugin(runtime: TinyASRRuntime(engine: FakeEngine(detected: "de")))
        plugin.activate(host: host, store: store)
        func language(_ code: String) throws -> TinyASRLanguage { try XCTUnwrap(TinyASRCatalog.languages.first { $0.code == code }) }
        let (german, french) = (try language("de"), try language("fr"))
        XCTAssertEqual(plugin.languages, [])

        // Both languages wait for the same file.
        plugin.add(german)
        plugin.add(french)
        let total = try XCTUnwrap(TinyASRCatalog.pack("fr-de")).file.size + TinyASRCatalog.voiceActivity.size + TinyASRCatalog.languageDetector.size
        let half = TinyASRPlugin.LanguageStatus.download(.running(.init(done: TinyASRCatalog.voiceActivity.size / 2, total: total)))
        try await waitUntil { plugin.status(of: german) == half }
        XCTAssertEqual(plugin.status(of: french), half)
        XCTAssertEqual(requested.value, [TinyASRCatalog.voiceActivity.name])
        XCTAssertFalse(plugin.isConfigured)

        await plugin.remove(german)
        XCTAssertEqual(plugin.status(of: french), half)
        await plugin.remove(french)
        XCTAssertNil(plugin.currentSettingsActivity)

        failing.update { $0 = true }
        plugin.add(german)
        try await waitUntil { if case .download(.failed) = plugin.status(of: german) { true } else { false } }
        XCTAssertEqual(plugin.languages, [german])
    }

    func testRemovingTheOnlyLanguageDuringItsDownloadLeavesNoFiles() async throws {
        let host = try PluginTestHostServices()
        addTeardownBlock { host.cleanup() }
        var store = TinyASRPackStore(pluginDataDirectory: host.pluginDataDirectory)
        let hasEnded = Recorded(false)
        store.fetch = { [store] _, _ in
            // The first shared file is there. The cancelled download still writes something at its end.
            try Data([1]).write(to: store.url(of: TinyASRCatalog.voiceActivity))
            try? await Task.sleep(for: .seconds(60))
            await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
            try Data([1]).write(to: store.url(of: TinyASRCatalog.languageDetector))
            hasEnded.update { $0 = true }
            throw URLError(.cancelled)
        }
        let plugin = TinyASRPlugin(runtime: TinyASRRuntime(engine: FakeEngine(detected: "de")))
        plugin.activate(host: host, store: store)
        let german = try XCTUnwrap(TinyASRCatalog.languages.first { $0.code == "de" })
        plugin.add(german)
        try await waitUntil { plugin.installedBytes == 1 }
        await plugin.remove(german)
        XCTAssertTrue(hasEnded.value)
        XCTAssertEqual(plugin.installedBytes, 0)
        XCTAssertNil(plugin.currentSettingsActivity)
    }

    // MARK: - Transcription

    func testNothingLoadsOrDownloadsWithoutALanguage() async throws {
        let (plugin, engine, _) = try makePlugin(packs: [])
        XCTAssertFalse(plugin.isConfigured)
        await assertThrows(.noLanguageInstalled) { _ = try await plugin.transcribe(audio: Self.audio, language: "de", translate: false, prompt: nil) }
        XCTAssertEqual(engine.loads.value, [])
    }

    func testRequestedLanguagePicksItsPackAndReportsSentences() async throws {
        let (plugin, engine, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"])
        let collector = PluginWordTimingCollector()
        let result = try await PluginWordTimings.$collector.withValue(collector) {
            try await plugin.transcribe(audio: Self.audio, language: "en-GB", translate: false, prompt: nil)
        }
        XCTAssertEqual(result.text, "en one. en two.")
        XCTAssertEqual(result.detectedLanguage, "en")
        XCTAssertEqual(result.segments.map(\.text), ["en one.", "en two."])
        XCTAssertEqual(collector.words.count, 4)
        XCTAssertEqual(engine.loads.value, ["en-ru-uk.tzf"])
        await assertThrows(.languageNotInstalled("es")) { _ = try await plugin.transcribe(audio: Self.audio, language: "es", translate: false, prompt: nil) }
        await assertThrows(.languageUnavailable("eo")) { _ = try await plugin.transcribe(audio: Self.audio, language: "eo", translate: false, prompt: nil) }
        await assertThrows(.translationUnsupported) { _ = try await plugin.transcribe(audio: Self.audio, language: "en", translate: true, prompt: nil) }
    }

    func testAutomaticLanguageIsDetectedAmongTheAddedOrHintedOnes() async throws {
        let (plugin, engine, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"], languages: ["de", "en"], detected: "de")
        let result = try await plugin.transcribe(audio: Self.audio, language: "auto", translate: false, prompt: nil)
        XCTAssertEqual(result.detectedLanguage, "de")
        XCTAssertEqual(engine.candidates.value, ["de", "en"])
        _ = try await plugin.transcribe(
            audio: Self.audio, languageSelection: .init(languageHints: ["uk", "de"]), translate: false, prompt: nil
        )
        XCTAssertEqual(engine.candidates.value, ["uk", "de"])
    }

    func testOneLanguageNeedsNoDetection() async throws {
        let (plugin, engine, _) = try makePlugin(packs: ["fr-de"], languages: ["de"])
        _ = try await plugin.transcribe(audio: Self.audio, language: nil, translate: false, prompt: nil)
        XCTAssertEqual(engine.loads.value, ["fr-de.tzf"])
        XCTAssertEqual(plugin.supportedLanguages, ["de"])
    }

    func testLiveSessionWaitsForTheLanguageAndKeepsTheEarlierAudio() async throws {
        let (plugin, engine, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"], detected: "de")
        let progress = Recorded<[String]>([])
        let session = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { text in
            progress.update { $0.append(text) }
            return true
        }
        try await session.appendAudio(samples: Self.speech(seconds: 1))
        XCTAssertEqual(progress.value, [])
        XCTAssertEqual(engine.loads.value, ["tinylid.bin"])
        try await session.appendAudio(samples: Self.speech(seconds: 1))
        XCTAssertFalse(progress.value.isEmpty)
        let result = try await session.finish()
        XCTAssertEqual(result.text, "de 32000")
        XCTAssertEqual(result.detectedLanguage, "de")
    }

    func testShortLiveRecordingIsDetectedAtTheEndAndSilenceStaysEmpty() async throws {
        let (plugin, _, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"], detected: "en")
        let short = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
        try await short.appendAudio(samples: Self.speech(seconds: 0.4))
        let result = try await short.finish()
        XCTAssertEqual(result.text, "en 6400")

        let silent = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
        try await silent.appendAudio(samples: [Float](repeating: 0, count: 48_000))
        let nothing = try await silent.finish()
        XCTAssertEqual(nothing.text, "")
    }

    func testSpeechWithoutWordsIsTriedInTheNextLanguage() async throws {
        let (plugin, engine, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"], languages: ["de", "en"], detected: "en")
        engine.wordless.update { $0 = ["en"] }
        let file = try await plugin.transcribe(audio: Self.audio, language: nil, translate: false, prompt: nil)
        XCTAssertEqual(file.text, "de one. de two.")
        XCTAssertEqual(file.detectedLanguage, "de")

        let live = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
        for _ in 0..<4 { try await live.appendAudio(samples: Self.speech(seconds: 1)) }
        let result = try await live.finish()
        XCTAssertEqual(result.text, "de 64000")
        XCTAssertEqual(result.detectedLanguage, "de")

        // No other language has words either.
        engine.wordless.update { $0 = ["de", "en"] }
        let nothing = try await plugin.transcribe(audio: Self.audio, language: nil, translate: false, prompt: nil)
        XCTAssertEqual(nothing.text, "")
        XCTAssertEqual(nothing.detectedLanguage, "en")
    }

    func testSpeechIsFoundAfterOrBeforeALongSilence() async throws {
        let (plugin, _, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"], detected: "en")
        let samples = [Float](repeating: 0, count: 70 * 16_000) + Self.speech(seconds: 5)
        let file = try await plugin.transcribe(
            audio: AudioData(samples: samples, wavData: Data(), duration: 75), language: nil, translate: false, prompt: nil
        )
        XCTAssertEqual(file.text, "en one. en two.")

        let live = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
        try await live.appendAudio(samples: Self.speech(seconds: 1))
        for _ in 0..<16 { try await live.appendAudio(samples: [Float](repeating: 0, count: 16_000)) }
        let result = try await live.finish()
        XCTAssertEqual(result.text, "en \(17 * 16_000)")
    }

    func testCancellingEndsALiveSessionThatIsFinishing() async throws {
        for wordless in [Set<String>(), ["en"]] {
            let (plugin, engine, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"], detected: "en")
            engine.wordless.update { $0 = wordless }
            // The first session, or the one that tries the next language.
            engine.stuck.update { $0 = wordless.isEmpty ? "en" : "de" }
            let live = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
            for _ in 0..<2 { try await live.appendAudio(samples: Self.speech(seconds: 1)) }
            let result = Task { try await live.finish() }
            try await waitUntil { engine.isStuck.value }
            await live.cancel()
            do {
                _ = try await result.value
                XCTFail("a cancelled session returned a text")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }
    }

    func testCancellingStopsTheSearchForSpeech() async throws {
        let (plugin, engine, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"], detected: "en")
        let live = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
        try await live.appendAudio(samples: [Float](repeating: 0, count: 180 * 16_000))
        engine.searches.update { $0 = 0 }
        engine.stuck.update { $0 = "search" }
        let result = Task { try await live.finish() }
        try await waitUntil { engine.isStuck.value }
        await live.cancel()
        engine.stuck.update { $0 = "" }
        do {
            _ = try await result.value
            XCTFail("a cancelled session returned a text")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(engine.searches.value, 1)
    }

    func testAStoppedEngineIsReplacedAndTheRecordingTranscribedAgain() async throws {
        let (plugin, engine, _) = try makePlugin(packs: ["fr-de", "en-ru-uk"])
        _ = try await plugin.transcribe(audio: Self.audio, language: nil, translate: false, prompt: nil)
        // Ended while nobody used it: the detector and the model are loaded again.
        engine.models.value.forEach { $0.isUsable = false }
        engine.loads.update { $0 = [] }
        let idle = try await plugin.transcribe(audio: Self.audio, language: nil, translate: false, prompt: nil)
        XCTAssertEqual(idle.text, "de one. de two.")
        XCTAssertEqual(engine.loads.value, ["fr-de.tzf"])

        // Ends during the recognition, once and then every time.
        engine.stops.update { $0 = 1 }
        let recovered = try await plugin.transcribe(audio: Self.audio, language: "de", translate: false, prompt: nil)
        XCTAssertEqual(recovered.text, "de one. de two.")
        engine.stops.update { $0 = .max }
        do {
            _ = try await plugin.transcribe(audio: Self.audio, language: "de", translate: false, prompt: nil)
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? SpeechEngineError, .engineStopped)
        }
    }

    func testAPackRemovedInTheFinderIsNoticed() async throws {
        let (plugin, engine, host) = try makePlugin(packs: ["fr-de"])
        let pack = try XCTUnwrap(TinyASRCatalog.pack("fr-de"))
        try FileManager.default.removeItem(at: TinyASRPackStore(pluginDataDirectory: host.pluginDataDirectory).url(of: pack.file))
        await assertThrows(.noLanguageInstalled) { _ = try await plugin.transcribe(audio: Self.audio, language: "de", translate: false, prompt: nil) }
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(engine.loads.value, [])
    }

    func testCancelledLiveSessionTakesNoMoreAudio() async throws {
        let (plugin, _, _) = try makePlugin(packs: ["fr-de"])
        let session = try await plugin.createLiveTranscriptionSession(language: "de", translate: false, prompt: nil) { _ in true }
        await session.cancel()
        do {
            try await session.appendAudio(samples: Self.speech(seconds: 1))
            XCTFail("took audio")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    // MARK: - Helpers

    private static let audio = AudioData(samples: speech(seconds: 1), wavData: Data(), duration: 1)

    private static func speech(seconds: Double) -> [Float] {
        [Float](repeating: 0.1, count: Int(seconds * 16_000))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    private func makePlugin(packs: [String], languages: [String]? = nil, detected: String = "de") throws -> (TinyASRPlugin, FakeEngine, PluginTestHostServices) {
        let host = try PluginTestHostServices()
        addTeardownBlock { host.cleanup() }
        let store = TinyASRPackStore(pluginDataDirectory: host.pluginDataDirectory)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        for file in [TinyASRCatalog.voiceActivity, TinyASRCatalog.languageDetector] + packs.compactMap({ TinyASRCatalog.pack($0)?.file }) {
            try Data([1]).write(to: store.url(of: file))
        }
        host.setUserDefault(languages ?? packs.compactMap { TinyASRCatalog.pack($0)?.languages[0].code }, forKey: "languages")
        let engine = FakeEngine(detected: detected)
        let plugin = TinyASRPlugin(runtime: TinyASRRuntime(engine: engine))
        plugin.activate(host: host, store: store)
        return (plugin, engine, host)
    }

    private func assertThrows(_ expected: TinyASRPluginError, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("no error, expected \(expected)")
        } catch {
            XCTAssertEqual(error as? TinyASRPluginError, expected)
        }
    }
}

private final class Recorded<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

private final class FakeEngine: SpeechEngine, @unchecked Sendable {
    let loads = Recorded<[String]>([])
    let candidates = Recorded<[String]>([])
    let models = Recorded<[FakeModel]>([])
    let terms = Recorded<[[String]]>([])
    /// Recognitions that end with a stopped engine.
    let stops = Recorded(0)
    /// Languages in which nothing is recognized.
    let wordless = Recorded<Set<String>>([])
    /// How often the detector looked for speech.
    let searches = Recorded(0)
    /// The language whose live sessions finish only when they are cancelled, or "search" for the detector.
    let stuck = Recorded("")
    let isStuck = Recorded(false)
    let detected: String

    init(detected: String) { self.detected = detected }

    func loadModel(recognizer: URL, voiceActivity: URL) async throws -> any SpeechModel {
        loads.update { $0.append(recognizer.lastPathComponent) }
        let model = FakeModel(engine: self)
        models.update { $0.append(model) }
        return model
    }

    func loadLanguageDetector(model: URL, voiceActivity: URL) async throws -> any SpokenLanguageDetector {
        loads.update { $0.append(model.lastPathComponent) }
        return FakeDetector(engine: self)
    }
}

private final class FakeModel: SpeechModel, @unchecked Sendable {
    let languages: [String] = []
    var isUsable = true
    private let engine: FakeEngine
    init(engine: FakeEngine) { self.engine = engine }

    func transcribe(
        _ samples: [Float], language: String, terms: [String], onProgress: @escaping @Sendable ([RecognizedWord]) -> Bool
    ) async throws -> [RecognizedWord] {
        engine.terms.update { $0.append(terms) }
        if engine.stops.value > 0 {
            engine.stops.update { $0 -= 1 }
            isUsable = false
            throw SpeechEngineError.engineStopped
        }
        if engine.wordless.value.contains(language) { return [] }
        return [language, "one.", language, "two."].enumerated().map {
            RecognizedWord(text: $1, start: Double($0), end: Double($0) + 0.5)
        }
    }

    func makeLiveSession(language: String, terms: [String]) async throws -> any LiveSpeechSession {
        engine.terms.update { $0.append(terms) }
        return FakeSession(language: language, engine: engine)
    }
}

private final class FakeSession: LiveSpeechSession, @unchecked Sendable {
    private let language: String
    private let engine: FakeEngine
    private let isCancelled = Recorded(false)
    private var count = 0
    init(language: String, engine: FakeEngine) { (self.language, self.engine) = (language, engine) }
    private var words: [RecognizedWord] {
        engine.wordless.value.contains(language) ? [] : [RecognizedWord(text: language, start: 0, end: 1), RecognizedWord(text: "\(count)", start: 1, end: 2)]
    }
    func append(_ samples: [Float]) async throws -> [RecognizedWord]? { count += samples.count; return words }
    func finish() async throws -> [RecognizedWord] {
        guard engine.stuck.value == language else { return words }
        engine.isStuck.update { $0 = true }
        for _ in 0..<500 where !isCancelled.value { try await Task.sleep(for: .milliseconds(10)) }
        return words
    }
    func cancel() { isCancelled.update { $0 = true } }
}

private final class FakeDetector: SpokenLanguageDetector {
    let isUsable = true
    let engine: FakeEngine
    init(engine: FakeEngine) { self.engine = engine }
    func speechDuration(in samples: [Float]) async throws -> Double {
        engine.searches.update { $0 += 1 }
        for _ in 0..<500 where engine.stuck.value == "search" {
            engine.isStuck.update { $0 = true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return Double(samples.filter { $0 != 0 }.count) / 16_000
    }
    func detect(in samples: [Float], among candidates: [String]) async throws -> DetectedLanguage? {
        engine.candidates.update { $0 = candidates }
        let code = candidates.contains(engine.detected) ? engine.detected : candidates[0]
        return try await speechDuration(in: samples) > 0 ? DetectedLanguage(code: code, probability: 0.95) : nil
    }
}
