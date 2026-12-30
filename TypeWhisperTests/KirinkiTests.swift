import Foundation
import XCTest
import os
@testable import TypeWhisper

final class KirinkiTests: XCTestCase {
    private let second = 16_000

    func testLongestPauseAndPartialFinalFrame() {
        var samples = [Float](repeating: 0.1, count: 40 * second + 19)
        for pause in [6..<7, 9..<11] {
            samples.replaceSubrange(pause.lowerBound * second..<pause.upperBound * second,
                                    with: repeatElement(0, count: pause.count * second))
        }
        let pieces = KirinkiAudio.pieces(samples)
        XCTAssertEqual(pieces.first, 0..<(10 * second))
        XCTAssertTrue(pieces.allSatisfy { (5 * second ... 15 * second).contains($0.count) })
        XCTAssertEqual(pieces.flatMap { $0 }, Array(samples.indices))
    }

    func testContinuousSpeechAndSilentGaps() {
        let voice = [Float](repeating: 0.1, count: second)
        let silence = [Float](repeating: 0, count: 35 * second)
        XCTAssertTrue(KirinkiAudio.pieces(silence).isEmpty)
        XCTAssertEqual(KirinkiAudio.pieces(Array(voice.prefix(120))), [0..<120])
        XCTAssertEqual(KirinkiAudio.pieces(voice + silence + voice).count, 2)
        let long = [Float](repeating: 0.1, count: 61 * second)
        let ranges = KirinkiAudio.pieces(long)
        XCTAssertEqual(ranges.flatMap { $0 }, Array(long.indices))
        XCTAssertTrue(ranges.allSatisfy { $0.count <= 15 * second })
    }

    func testExplicitAndAutomaticLanguage() throws {
        for code in KirinkiAudio.languages {
            XCTAssertEqual(try KirinkiAudio.language(code.uppercased() + "_XX", preferred: ["en"]), code)
        }
        XCTAssertEqual(try KirinkiAudio.language(nil, preferred: ["nl", "de-AT", "en"]), "de")
        XCTAssertEqual(try KirinkiAudio.language("auto", preferred: ["el"]), "en")
        XCTAssertThrowsError(try KirinkiAudio.language("nl", preferred: ["en"]))
    }

    func testRegistryExcludesIntelAndOldHosts() throws {
        let url = TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins/KirinkiGlobalPlugin/manifest.json")
        let data = try Data(contentsOf: url)
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        manifest["size"] = 100
        manifest["downloadURL"] = "https://example.com/kirinki.zip"
        manifest["releases"] = [manifest]
        let entry = try JSONDecoder().decode(RegistryPluginEntry.self, from: JSONSerialization.data(withJSONObject: manifest))
        func resolve(_ architecture: String, _ version: String) -> RegistryPlugin? {
            entry.resolvedPlugin(appVersion: version, sdkCompatibilityVersion: "v1", architecture: architecture)
        }
        XCTAssertNil(resolve("x86_64", "1.9.1"))
        XCTAssertNil(resolve("arm64", "1.7.9"))
        XCTAssertEqual(resolve("arm64", "1.8.0")?.id, "com.typewhisper.kirinki")
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testChecksumAndDamagedDownload() async throws {
        let root = try directory()
        let archive = root.appendingPathComponent("damaged.zip")
        try Data("abc".utf8).write(to: archive)
        try KirinkiFiles.verify(archive, hash: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let engine = KirinkiEngine(directory: root, fetch: { _ in archive }, open: { _ in Decoder() }) {}
        do {
            try await engine.prepare()
            XCTFail("Accepted invalid archive")
        } catch KirinkiError.message { }
        XCTAssertFalse(engine.installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertNil(engine.progress)
    }

    func testCancellationThenDiskFull() async throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let started = expectation(description: "Download started")
        let engine = KirinkiEngine(directory: try directory(), fetch: { _ in
            if attempts.withLock({ $0 += 1; return $0 }) == 1 {
                started.fulfill()
                try await Task.sleep(for: .seconds(30))
            }
            throw CocoaError(.fileWriteOutOfSpace)
        }, open: { _ in Decoder() }) {}
        let load = Task { try await engine.prepare() }
        await fulfillment(of: [started], timeout: 3)
        await engine.unload()
        do {
            try await load.value
            XCTFail("Cancelled download completed")
        } catch is CancellationError { }
        do {
            try await engine.prepare()
            XCTFail("Ignored disk error")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteOutOfSpace) }
        XCTAssertFalse(engine.installed)
        XCTAssertNil(engine.progress)
    }

    private final class Decoder: KirinkiDecoder {
        var calls = 0
        let onDecode: () -> Void
        let onRelease: () -> Void
        let texts: [String]
        init(texts: [String] = [], onDecode: @escaping () -> Void = {}, onRelease: @escaping () -> Void = {}) {
            self.texts = texts
            self.onRelease = onRelease
            self.onDecode = onDecode
        }
        deinit { onRelease() }
        func decode(_ samples: ArraySlice<Float>, language: String) throws -> String {
            calls += 1
            onDecode()
            return calls <= texts.count ? texts[calls - 1] : String(calls)
        }
    }

    /// The app checks the state right after asking to unload, so it changes before the memory is released.
    func testUnloadShowsAtOnceAndTheNextDictationLoadsAgain() async throws {
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let engine = KirinkiEngine(directory: try directory(), open: { _ in
            opened.withLock { $0 += 1 }
            return Decoder()
        }) {}
        try Data().write(to: engine.file)
        try await engine.prepare()
        XCTAssertTrue(engine.isLoaded)

        engine.requestUnload()
        XCTAssertFalse(engine.isLoaded)
        XCTAssertTrue(engine.installed)
        // A load that comes before the release opens the model anew, and the late release keeps it.
        _ = try await engine.transcribe([0.1], language: "en")
        await engine.finishRequestedUnload()
        XCTAssertTrue(engine.isLoaded)
        XCTAssertEqual(opened.withLock { $0 }, 2)

        engine.requestUnload()
        await engine.finishRequestedUnload()
        XCTAssertFalse(engine.isLoaded)
    }

    /// The running dictation keeps the model until it is done, then the memory is released.
    func testUnloadDuringADictationKeepsItsResult() async throws {
        let released = OSAllocatedUnfairLock(initialState: false)
        let started = expectation(description: "Dictation started")
        let resume = DispatchSemaphore(value: 0)
        let engine = KirinkiEngine(directory: try directory(), open: { _ in
            Decoder(onDecode: {
                started.fulfill()
                _ = resume.wait(timeout: .now() + 3)
            }, onRelease: { released.withLock { $0 = true } })
        }) {}
        try Data().write(to: engine.file)
        let dictation = Task { try await engine.transcribe([0.1], language: "en") }
        await fulfillment(of: [started], timeout: 3)

        engine.requestUnload()
        XCTAssertFalse(engine.isLoaded)
        XCTAssertFalse(released.withLock { $0 })
        resume.signal()
        let text = try await dictation.value
        XCTAssertEqual(text, "1")
        await engine.finishRequestedUnload()
        XCTAssertTrue(released.withLock { $0 })
        XCTAssertFalse(engine.isLoaded)
    }

    func testLongDictationsJoinTheirPartsAsTheLanguageIsWritten() async throws {
        let cases = [
            ("ja", ["今日は東", "京へ行きます。", "明日も"], "今日は東京へ行きます。明日も"),
            ("zh", ["我们使用", "TypeWhisper", "听写。"], "我们使用 TypeWhisper 听写。"),
            ("ko", ["오늘은", "서울에", "갑니다."], "오늘은 서울에 갑니다."),
            ("en", ["one", "", "two"], "one two"),
        ]
        for (language, texts, expected) in cases {
            let engine = KirinkiEngine(directory: try directory(), open: { _ in Decoder(texts: texts) }) {}
            try Data().write(to: engine.file)
            // 40 seconds without a pause make three parts.
            let text = try await engine.transcribe([Float](repeating: 0.1, count: 640_000), language: language)
            XCTAssertEqual(text, expected, language)
        }
    }

    func testReuseAndRemovalDuringDictation() async throws {
        let started = expectation(description: "Second dictation started")
        let resume = DispatchSemaphore(value: 0)
        let engine = KirinkiEngine(directory: try directory(), open: { _ in
            var first = true
            return Decoder {
                if first { first = false; return }
                started.fulfill()
                _ = resume.wait(timeout: .now() + 3)
            }
        }) {}
        try Data().write(to: engine.file)
        let first = try await engine.transcribe([0.1], language: "en")
        XCTAssertEqual(first, "1")
        let second = Task { try await engine.transcribe([0.1], language: "de") }
        await fulfillment(of: [started], timeout: 3)
        let removal = Task { try await engine.remove() }
        resume.signal()
        let result = try await second.value
        XCTAssertEqual(result, "2")
        try await removal.value
        XCTAssertFalse(engine.installed)
        XCTAssertFalse(engine.isLoaded)
    }
}
