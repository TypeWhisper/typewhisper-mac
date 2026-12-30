import Foundation
import TypeWhisperPluginSDK
import TypeWhisperPluginSDKTesting
import XCTest
@testable import TinyASRPlugin

/// These tests run the helper program of the plugin.
class TinyASRHelperTestCase: XCTestCase {
    static let executable = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Helpers/tinyasr-helper")

    func isAlive(_ process: pid_t) -> Bool { kill(process, 0) == 0 }

    /// Fails when the process is still there after two seconds.
    func assertEnds(_ process: pid_t, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 where isAlive(process) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(isAlive(process), "the helper is left over", file: file, line: line)
    }

    func assertThrows<Failure: Error & Equatable>(
        _ expected: Failure, file: StaticString = #filePath, line: UInt = #line, _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("no error, expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? Failure, expected, file: file, line: line)
        }
    }
}

final class TinyASRHelperTests: TinyASRHelperTestCase {
    private static let missing = URL(fileURLWithPath: "/nonexistent/model")

    private static func loadMissing(_ helper: TinyASRHelper) async throws {
        _ = try await helper.loadModel(recognizer: missing, voiceActivity: missing, threads: 1)
    }

    func testAMissingModelIsAnErrorAndTheProcessEndsWithItsLastUser() async throws {
        var helper: TinyASRHelper? = try TinyASRHelper(executable: Self.executable)
        let process = try XCTUnwrap(helper?.processIdentifier)
        await assertThrows(SpeechEngineError.loadFailed("vad file: cannot read")) { try await Self.loadMissing(helper!) }
        XCTAssertTrue(isAlive(process))
        helper = nil
        try await assertEnds(process)
    }

    func testACrashFailsWhatWaitsAndEverythingAfterIt() async throws {
        let helper = try TinyASRHelper(executable: Self.executable)
        // Stopped, so the request is still waiting when the process dies.
        kill(helper.processIdentifier, SIGSTOP)
        async let waiting: Void = Self.loadMissing(helper)
        for _ in 0..<500 where helper.waitingRequestCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(helper.waitingRequestCount, 1)
        kill(helper.processIdentifier, SIGKILL)
        do {
            try await waiting
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? SpeechEngineError, .engineStopped)
        }
        XCTAssertFalse(helper.isRunning)
        await assertThrows(SpeechEngineError.engineStopped) { try await Self.loadMissing(helper) }
        helper.close(1)
        try await assertEnds(helper.processIdentifier)
    }

    func testWritingToADeadProcessDoesNotEndTheApp() async throws {
        for _ in 0..<10 {
            let helper = try TinyASRHelper(executable: Self.executable)
            kill(helper.processIdentifier, SIGKILL)
            // Whichever comes first, the write or the news of the end.
            await assertThrows(SpeechEngineError.engineStopped) {
                _ = try await helper.speechDuration(in: [Float](repeating: 0, count: 160_000)[...], detector: 1)
            }
        }
    }

    func testAMissingProgramIsAnError() async {
        let engine = TinyASRHelperEngine(executable: Self.missing)
        await assertThrows(SpeechEngineError.engineStopped) {
            _ = try await engine.loadModel(recognizer: Self.missing, voiceActivity: Self.missing)
        }
    }

    func testLiveOutputReplacesOpenWordsAndKeepsCommittedOnes() throws {
        func events(_ json: String) throws -> [TinyASRHelper.Reply.Event]? {
            try JSONDecoder().decode(TinyASRHelper.Reply.self, from: Data(#"{"id":1,"events":\#(json)}"#.utf8)).events
        }
        var output = TinyASRLiveOutput()
        XCTAssertTrue(try output.apply(events(#"[{"type":"partial","open":[{"text":"Guten","start":0.1,"end":0.4}],"tail":[{"text":"Tak","start":0.4,"end":0.7}]}]"#)))
        XCTAssertEqual(output.words.transcript, "Guten Tak")
        XCTAssertEqual(output.committed, [])
        XCTAssertTrue(try output.apply(events(#"[{"type":"commit","words":[{"text":"Guten","start":0.1,"end":0.4},{"text":"Tag.","start":0.4,"end":0.8}]},{"type":"partial","open":[],"tail":[{"text":"Wie","start":1.5,"end":1.7}]}]"#)))
        XCTAssertEqual(output.words.transcript, "Guten Tag. Wie")
        XCTAssertEqual(output.committed.last, RecognizedWord(text: "Tag.", start: 0.4, end: 0.8))
        XCTAssertFalse(try output.apply([]))
        XCTAssertThrowsError(try output.apply(nil))
        XCTAssertEqual([RecognizedWord(text: "你", start: 0, end: 0.2), RecognizedWord(text: "好", start: 0.2, end: 0.4, joinsPrevious: true)].transcript, "你好")
    }
}

/// Run only with `TINYASR_TEST_MODELS`, a folder with the unpacked fr-de.tzf, silero_vad.onnx and
/// tinylid.bin, and `TINYASR_TEST_AUDIO`, German speech of some minutes as a 16 kHz mono 16-bit WAV.
final class TinyASRHelperModelTests: TinyASRHelperTestCase {
    private var engine: TinyASRHelperEngine!
    private var plugin: TinyASRPlugin!
    private var samples: [Float] = []

    override func setUpWithError() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let models = environment["TINYASR_TEST_MODELS"], let audio = environment["TINYASR_TEST_AUDIO"] else {
            throw XCTSkip("no models")
        }
        samples = try Data(contentsOf: URL(fileURLWithPath: audio)).dropFirst(44).withUnsafeBytes { bytes in
            (0..<bytes.count / 2).map { Float(bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) / 32_768 }
        }
        let host = try PluginTestHostServices()
        addTeardownBlock { host.cleanup() }
        let store = TinyASRPackStore(pluginDataDirectory: host.pluginDataDirectory)
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        for name in ["fr-de.tzf", "silero_vad.onnx", "tinylid.bin"] {
            try FileManager.default.createSymbolicLink(
                at: store.directory.appendingPathComponent(name),
                withDestinationURL: URL(fileURLWithPath: models).appendingPathComponent(name)
            )
        }
        engine = TinyASRHelperEngine(executable: Self.executable)
        plugin = TinyASRPlugin(runtime: TinyASRRuntime(engine: engine))
        plugin.activate(host: host, store: store)
    }

    private func transcribe(_ samples: [Float], language: String? = "de") async throws -> PluginTranscriptionResult {
        try await Self.transcribe(samples, language: language, plugin: plugin)
    }

    private static func transcribe(
        _ samples: [Float], language: String? = "de", plugin: TinyASRPlugin
    ) async throws -> PluginTranscriptionResult {
        try await plugin.transcribe(
            audio: AudioData(samples: samples, wavData: Data(), duration: Double(samples.count) / 16_000),
            language: language, translate: false, prompt: nil
        )
    }

    private func openLiveSession() async throws -> any LiveTranscriptionSession {
        try await plugin.createLiveTranscriptionSession(language: "de", translate: false, prompt: nil) { _ in true }
    }

    func testRecognizesFilesAndLiveAudioAndEndsWhenUnloaded() async throws {
        let short = Array(samples.prefix(12 * 16_000))
        let file = try await transcribe(short, language: nil)
        XCTAssertEqual(file.detectedLanguage, "de")
        XCTAssertGreaterThan(file.text.split(separator: " ").count, 8)

        let session = try await openLiveSession()
        for start in stride(from: 0, to: short.count, by: 1_600) {
            try await session.appendAudio(samples: Array(short[start..<min(start + 1_600, short.count)]))
        }
        let live = try await session.finish()
        XCTAssertGreaterThan(live.text.split(separator: " ").count, 8)

        let process = try XCTUnwrap(engine.helper?.processIdentifier)
        plugin.triggerAutoUnload()
        try await assertEnds(process)
        let again = try await transcribe(short)
        XCTAssertEqual(again.text, file.text)
    }

    func testACrashDuringARecordingStartsANewProcessAndLosesNothing() async throws {
        let expected = try await transcribe(samples)
        let first = try XCTUnwrap(engine.helper?.processIdentifier)
        let result = Task { [plugin, samples] in try await Self.transcribe(samples, plugin: plugin!) }
        try await Task.sleep(for: .milliseconds(300))
        kill(first, SIGKILL)
        let recovered = try await result.value
        XCTAssertEqual(recovered.text, expected.text)
        XCTAssertNotEqual(engine.helper?.processIdentifier, first)

        // In a live dictation the session fails, and the app transcribes the recording instead.
        let session = try await openLiveSession()
        try await session.appendAudio(samples: Array(samples.prefix(16_000)))
        kill(try XCTUnwrap(engine.helper?.processIdentifier), SIGKILL)
        await assertThrows(SpeechEngineError.engineStopped) {
            for _ in 0..<100 { try await session.appendAudio(samples: Array(samples.prefix(16_000))) }
        }
        await session.cancel()
        let final = try await transcribe(samples)
        XCTAssertEqual(final.text, expected.text)
    }

    func testCancellingStopsAtOnceAndTheProcessGoesOn() async throws {
        let short = Array(samples.prefix(5 * 16_000))
        let expected = try await transcribe(short)
        let process = try XCTUnwrap(engine.helper?.processIdentifier)

        let clock = ContinuousClock()
        let task = Task { [plugin, samples] in try await Self.transcribe(samples, plugin: plugin!) }
        try await Task.sleep(for: .milliseconds(200))
        let cancelled = clock.now
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(clock.now - cancelled, .milliseconds(50))

        // A dictation that is cancelled while the helper still works on its audio.
        let session = try await openLiveSession()
        let append = Task { [samples] in try await session.appendAudio(samples: samples) }
        try await Task.sleep(for: .milliseconds(100))
        let stopped = clock.now
        await session.cancel()
        let appended = await append.result
        XCTAssertThrowsError(try appended.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(clock.now - stopped, .milliseconds(50))

        let after = try await transcribe(short)
        XCTAssertEqual(after.text, expected.text)
        XCTAssertEqual(engine.helper?.processIdentifier, process)
    }
}
