import AVFoundation
import CoreML
import Foundation
import XCTest
@testable import GigaAMPlugin

final class GigaAMAdaptiveTests: XCTestCase {
    func testBundledSettingsAndErrorsHaveAllShippedLocalizations() throws {
        let description = "GigaAM by Sber transcribes locally with punctuation and capitalization. Choose v3 for Russian, v4 for Russian and English, or Multilingual v2 for 21 languages."
        let error = "GigaAM transcription failed: %@"
        let manifestURL = try XCTUnwrap(gigaAMPluginBundle.url(forResource: "manifest", withExtension: "json"))
        struct Manifest: Decodable { let descriptions: [String: String] }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(gigaAMPluginBundle.developmentLocalization, "en")
        for code in ["de", "es", "ja", "ru", "zh-Hans"] {
            let path = try XCTUnwrap(gigaAMPluginBundle.path(forResource: code, ofType: "lproj"), code)
            let localized = try XCTUnwrap(Bundle(path: path), code)
            let descriptionText = localized.localizedString(forKey: description, value: nil, table: nil)
            let errorText = localized.localizedString(forKey: error, value: nil, table: nil)
            for key in [
                "Download Core ML acceleration",
                "Optional download from Hugging Face (484 MB). GigaAM v4 can use the CPU without it.",
                "Checking Core ML files…",
                "Downloading Core ML acceleration…",
                "Cancel",
                "Retry",
                "Could not install Core ML acceleration. Check your connection and available disk space.",
                "Core ML files failed verification. Download them again.",
                "Speech recognition", "Uses only the CPU (ONNX). No Core ML warm-up is needed.",
                "Core ML prepares when GigaAM v4 loads. Until then, recognition uses the CPU.",
                "Preparing Core ML. Recognition uses the CPU until it is ready.",
                "Core ML is ready. It can use the Neural Engine for the encoder. Other steps use the CPU.",
                "Core ML failed. Using the CPU. Switch to CPU and back to retry.",
                "Preview and live insertion",
                "GigaAM does not support streaming recognition. When selected as the preview engine in TypeWhisper, it reprocesses up to the last 10 seconds of audio about every 3 seconds. The preview may change. The selected dictation engine produces the final transcript after recording.",
                "Hide the draft in Appearance → Indicator → Show live transcript preview. If you do not see the preview setting, choose an indicator style that shows text.",
                "To insert only the final transcript, turn off Advanced → Recording → Show live transcript in the active text field in TypeWhisper. The indicator preview is independent and can stay enabled."
            ] {
                XCTAssertNotEqual(localized.localizedString(forKey: key, value: nil, table: nil), key, code)
            }
            XCTAssertNotEqual(descriptionText, description, code)
            XCTAssertNotEqual(errorText, error, code)
            XCTAssertTrue(errorText.contains("%@"), code)
            XCTAssertFalse(manifest.descriptions[code, default: ""].isEmpty, code)
        }
    }

    func testShortestProfileThatFitsActualMelFrames() {
        XCTAssertEqual(GigaAMAdaptivePolicy.profile(frameCount: 1), .short)
        XCTAssertEqual(GigaAMAdaptivePolicy.profile(frameCount: 512), .short)
        XCTAssertEqual(GigaAMAdaptivePolicy.profile(frameCount: 513), .main)
        XCTAssertEqual(GigaAMAdaptivePolicy.profile(frameCount: 1_024), .main)
        XCTAssertNil(GigaAMAdaptivePolicy.profile(frameCount: 1_025))
        XCTAssertNil(GigaAMAdaptivePolicy.profile(frameCount: 0))
    }

    func testInvalidEncoderValuesRejectTheResultButNotUnusedPadding() throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Multifunction Core ML needs macOS 15") }
        let encoded = try MLMultiArray(shape: [1, 768, 128], dataType: .float16)
        // Five input frames produce two valid encoder frames per channel.
        encoded.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, strides in
            for w in 0..<768 {
                for f in 0..<128 {
                    buffer[w * strides[1] + f * strides[2]] = f < 2 ? Float16(f) : .nan
                }
            }
        }
        let values = try GigaAMAdaptiveRuntime.unpackEncoderOutput(encoded, frames: 5, profile: .short)
        XCTAssertEqual(values.count, 768 * 2)
        XCTAssertEqual(Array(values.suffix(2)), [0, 1])
        for invalid in [Float16.nan, .infinity, -.infinity] {
            encoded.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, strides in
                buffer[767 * strides[1] + strides[2]] = invalid
            }
            XCTAssertThrowsError(try GigaAMAdaptiveRuntime.unpackEncoderOutput(encoded, frames: 5, profile: .short)) {
                guard case GigaAMAdaptiveError.invalidTensor = $0 else { return XCTFail("Expected an invalid tensor") }
            }
        }
    }

    func testShortRecordingDoesNotWaitForMaximum() throws {
        XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: [Float](repeating: 0, count: 8_000)), [0..<8_000])
        XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: []), [])
    }

    func testTenSecondPreviewUsesOneMainProfileWithoutSplittingAtAPause() throws {
        let frontend = try GigaAMAdaptiveFeatures(window: Array(repeating: 1, count: 320),
                                                 melBank: Array(repeating: 0, count: 64 * 161))
        // 9.8 s, the host's 10 s preview, and the last sample before frame 1,025.
        for (count, expected) in [(156_800, 979), (160_000, 999), (164_159, 1_024)] {
            let samples = [Float](repeating: 0, count: count)
            XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: samples), [0..<count])
            let frames = try frontend.compute(samples[...]).frames
            XCTAssertEqual(frames, expected)
            XCTAssertEqual(GigaAMAdaptivePolicy.profile(frameCount: frames), .main)
        }
    }

    func testSinglePassCapacityDoesNotMoveTheQuietCutWindowForLongAudio() throws {
        let capacity = 164_159
        var samples = [Float](repeating: 0.5, count: capacity)
        // A deeper pause beyond 9.8 seconds must not move the long-recording cut.
        samples.replaceSubrange(159_200..<160_800, with: [Float](repeating: 0, count: 1_600))
        samples.replaceSubrange(140_000..<141_600, with: [Float](repeating: 0.1, count: 1_600))
        XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: samples), [0..<capacity])
        samples.append(0.5)
        XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: samples), [0..<140_800, 140_800..<samples.count])
    }

    func testQuietCutComparesMeanPowerWhenTheLastWindowIsTruncated() throws {
        var samples = [Float](repeating: 0.5, count: 252_801)
        samples.replaceSubrange(95_200..<96_800, with: [Float](repeating: 0, count: 1_600))
        samples.replaceSubrange(223_200..<224_800, with: [Float](repeating: 0.35, count: 1_600))
        // The clipped final window has a smaller sum but higher mean than the full pause.
        samples.replaceSubrange(252_000..., with: [Float](repeating: 0.4, count: 801))
        XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: samples),
                       [0..<96_000, 96_000..<224_000, 224_000..<samples.count])
        samples.replaceSubrange(252_000..., with: [Float](repeating: 0.1, count: 801))
        XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: samples),
                       [0..<96_000, 96_000..<252_800, 252_800..<samples.count])
    }

    func testQuietCutIncludesTheSecondHalfOfTheWindowButNeverCutsShortAudio() throws {
        var samples = [Float](repeating: 0.5, count: GigaAMAdaptivePolicy.maximumSamples)
        // A 100 ms pause at 5.2 s, outside the old 6.66–9.8 s search interval.
        samples.replaceSubrange(82_400..<84_000, with: [Float](repeating: 0, count: 1_600))
        XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: samples), [0..<samples.count])
        samples.append(0.5)
        XCTAssertEqual(try GigaAMAdaptivePolicy.ranges(in: samples), [0..<83_200, 83_200..<samples.count])
    }

    func testLongRecordingUsesQuietBoundaryWithoutGapsOrOverlap() throws {
        var samples = [Float](repeating: 0.5, count: 320_000)
        samples.replaceSubrange(140_000..<142_000, with: [Float](repeating: 0, count: 2_000))
        let ranges = try GigaAMAdaptivePolicy.ranges(in: samples)
        XCTAssertEqual(ranges.first?.lowerBound, 0)
        XCTAssertTrue((140_700...141_300).contains(try XCTUnwrap(ranges.first).upperBound))
        XCTAssertEqual(ranges.last?.upperBound, samples.count)
        XCTAssertTrue(ranges.allSatisfy { $0.count <= 156_800 })
        XCTAssertTrue(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
    }
}

extension GigaAMAdaptiveTests {
    /// Opt in with an audited model directory and a JSON array containing
    /// absolute WAV paths and matching benchmark transcripts.
    @MainActor
    func testRealAdaptiveModelMatchesReference() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Multifunction Core ML needs macOS 15") }
        let env = ProcessInfo.processInfo.environment
        guard let model = env["GIGAAM_COREML_MODEL_DIR"], let corpus = env["GIGAAM_COREML_CORPUS"] else {
            throw XCTSkip("Set GIGAAM_COREML_MODEL_DIR and GIGAAM_COREML_CORPUS")
        }
        let cache = URL(fileURLWithPath: env["GIGAAM_COREML_CACHE_DIR"] ?? NSTemporaryDirectory())
            .appendingPathComponent("typewhisper-gigaam-verified-test-cache")
        let fixtureURL = URL(fileURLWithPath: corpus)
        let fixtures = try JSONDecoder().decode([AdaptiveFixture].self, from: Data(contentsOf: fixtureURL))
        XCTAssertFalse(fixtures.isEmpty)
        let prepareStart = ContinuousClock.now
        let runtime = try await GigaAMAdaptiveRuntime.prepare(assets: .init(root: URL(fileURLWithPath: model)), cache: cache)
        print("Adaptive Core ML prepared in \(ContinuousClock.now - prepareStart)")
        for fixture in fixtures {
            let audio = try AVAudioFile(forReading: URL(fileURLWithPath: fixture.path))
            let format = audio.processingFormat
            XCTAssertEqual(format.sampleRate, 16_000)
            XCTAssertEqual(format.channelCount, 1)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.length)))
            try audio.read(into: buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData)
            let samples = Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
            let start = ContinuousClock.now
            let ranges = try GigaAMAdaptivePolicy.ranges(in: samples)
            let text = try ranges.map { try runtime.transcribe(samples[$0]) }
                .filter { !$0.isEmpty }.joined(separator: " ")
            XCTAssertEqual(text, fixture.text, fixture.path)
            print("\(URL(fileURLWithPath: fixture.path).lastPathComponent) \(ContinuousClock.now - start)")
        }
    }

    func testUntrustedAssetsFailBeforeCoreMLLoads() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        try Data([0, 0, 0, 0]).write(to: root.appendingPathComponent("e2e.f32"))
        XCTAssertThrowsError(try GigaAMAdaptiveAssets(root: root).validate()) {
            guard case GigaAMAdaptiveError.invalidAsset = $0 else { return XCTFail("Expected an asset error") }
        }
    }

    private struct AdaptiveFixture: Decodable {
        let path: String
        let text: String
    }
}

extension GigaAMAdaptiveTests {
    private enum Failure: Error { case encoder }

    func testCoreMLFailureBeforeProgressAllowsAFullRetry() throws {
        let samples = [Float](repeating: 0, count: GigaAMAdaptivePolicy.maximumSamples + 100)
        var published: [String] = []
        var failures = 0
        XCTAssertFalse(try GigaAMAdaptivePolicy.transcribe(
            samples, recognize: { _ in throw Failure.encoder },
            continueOnCPU: { _ in XCTFail("Expected a full retry"); return "" },
            publish: { published.append($0) }, failed: { failures += 1 }
        ))
        XCTAssertEqual(published, [])
        XCTAssertEqual(failures, 1)
    }

    func testCoreMLFailureAfterProgressFinishesWithoutReplayingThePrefix() throws {
        let samples = [Float](repeating: 0, count: 16_000 * 17)
        let ranges = try GigaAMAdaptivePolicy.ranges(in: samples)
        XCTAssertEqual(ranges.count, 3)
        var calls = 0
        var failures = 0
        var published: [String] = []
        var cpuRanges: [Range<Int>] = []
        let progress = GigaAMTranscriptProgress()
        let finished = try GigaAMAdaptivePolicy.transcribe(
            samples, recognize: { _ in
                calls += 1
                if calls > 1 { throw Failure.encoder }
                return "First"
            }, continueOnCPU: { chunk in
                cpuRanges.append(chunk.indices)
                return cpuRanges.count == 1 ? "second" : "third"
            }, publish: { published.append(progress.append($0)) }, failed: { failures += 1 }
        )
        XCTAssertTrue(finished)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(cpuRanges, Array(ranges.dropFirst()))
        XCTAssertEqual(published, ["First", "First second", "First second third"])
    }

    func testSilentCPUContinuationDoesNotRepublishThePrefix() throws {
        let progress = GigaAMTranscriptProgress()
        var published: [String] = []
        let finished = try GigaAMAdaptivePolicy.transcribe(
            [Float](repeating: 0, count: 16_000 * 17),
            recognize: { chunk in
                guard chunk.startIndex == 0 else { throw Failure.encoder }
                return "First"
            }, continueOnCPU: { _ in "" },
            publish: { published.append(progress.append($0)) }, failed: {}
        )
        XCTAssertTrue(finished)
        XCTAssertEqual(published, ["First"])
    }

    func testProgressCancellationDuringCPUContinuationStopsTheRemainingAudio() {
        var failures = 0
        var cpuCalls = 0
        var published: [String] = []
        XCTAssertThrowsError(try GigaAMAdaptivePolicy.transcribe(
            [Float](repeating: 0, count: 16_000 * 17),
            recognize: { chunk in
                guard chunk.startIndex == 0 else { throw Failure.encoder }
                return "First"
            }, continueOnCPU: { _ in
                cpuCalls += 1
                return "second"
            }, publish: { text in
                published.append(text)
                if published.count == 2 { throw CancellationError() }
            }, failed: { failures += 1 }
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(published, ["First", "second"])
        XCTAssertEqual(cpuCalls, 1)
        XCTAssertEqual(failures, 1)
    }

    @MainActor
    func testCancellingTaskDuringCPUContinuationDiscardsTheInflightResult() async {
        let task = Task {
            try GigaAMAdaptivePolicy.transcribe(
                [Float](repeating: 0, count: 16_000 * 17),
                recognize: { chunk in
                    guard chunk.startIndex == 0 else { throw Failure.encoder }
                    return "First"
                }, continueOnCPU: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return "Cancelled"
                }, publish: { XCTAssertEqual($0, "First") }, failed: {}
            )
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled CPU work must not complete the transcription")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testBatchRequestCanRetryAfterRecognizingPartOfTheAudio() throws {
        let audio = [Float](repeating: 0, count: GigaAMAdaptivePolicy.maximumSamples + 100)
        var chunks = 0
        var draft: [String] = []
        var failures = 0
        let finished = try GigaAMAdaptivePolicy.transcribe(
            audio, progressIsObservable: false, recognize: { _ in
                chunks += 1
                if chunks == 2 { throw Failure.encoder }
                return "First segment"
            }, continueOnCPU: { _ in XCTFail("Expected a full retry"); return "" },
            publish: { draft.append($0) }, failed: { failures += 1 }
        )
        XCTAssertFalse(finished, "The caller can retry the full audio because no progress was observed")
        XCTAssertEqual(draft, ["First segment"])
        XCTAssertEqual(chunks, 2)
        XCTAssertEqual(failures, 1)
    }

    func testEmptyFirstChunkStillAllowsFallbackOnSecondChunkFailure() throws {
        let audio = [Float](repeating: 0, count: GigaAMAdaptivePolicy.maximumSamples + 100)
        var chunks = 0
        var output: [String] = []
        let finished = try GigaAMAdaptivePolicy.transcribe(
            audio, recognize: { _ in
                chunks += 1
                if chunks == 2 { throw Failure.encoder }
                return ""
            }, continueOnCPU: { _ in XCTFail("Expected a full retry"); return "" },
            publish: { output.append($0) }, failed: {}
        )
        XCTAssertFalse(finished)
        XCTAssertTrue(output.allSatisfy(\.isEmpty))
        XCTAssertEqual(chunks, 2)
    }

    @MainActor
    func testRealAdaptiveModelRecoversFromCorruptCompiledCache() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("Multifunction Core ML needs macOS 15") }
        guard let root = ProcessInfo.processInfo.environment["GIGAAM_COREML_MODEL_DIR"] else {
            throw XCTSkip("Set GIGAAM_COREML_MODEL_DIR to the verified model package")
        }
        let cache = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let damaged = cache.appendingPathComponent("encoder-v1.mlmodelc", isDirectory: true)
        let sentinel = damaged.appendingPathComponent("incomplete")
        let manager = FileManager.default
        try manager.createDirectory(at: damaged, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: cache) }
        try Data().write(to: sentinel)
        let runtime = try await GigaAMAdaptiveRuntime.prepare(assets: .init(root: URL(fileURLWithPath: root)), cache: cache)
        XCTAssertFalse(manager.fileExists(atPath: sentinel.path))
        _ = try runtime.transcribe(Array(repeating: Float.zero, count: 16_000)[...])
    }

    func testProgressCancellationDoesNotDisableAccelerator() {
        var failures = 0
        XCTAssertThrowsError(try GigaAMAdaptivePolicy.transcribe(
            [0], recognize: { _ in "Phrase" },
            continueOnCPU: { _ in XCTFail("Do not retry cancellation"); return "" },
            publish: { _ in throw CancellationError() },
            failed: { failures += 1 }
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(failures, 0)
    }

    @MainActor
    func testUnloadedPreparationCannotReplaceNewGeneration() async throws {
        let preparation = GigaAMAdaptivePreparation<Int>()
        let barrier = SelfBarrier()
        var first: Task<Void, Never>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            first = preparation.start {
                await withCheckedContinuation { (finish: CheckedContinuation<Int, Never>) in
                    Task {
                        // Only the test releases this older generation after it is invalidated.
                        await barrier.store(finish)
                        started.resume()
                    }
                }
            }
        }
        XCTAssertEqual(preparation.state, .preparing)
        XCTAssertNil(preparation.start { 99 })
        preparation.reset()
        let current = try XCTUnwrap(preparation.start { 2 })
        await current.value
        await barrier.release(1)
        await first?.value
        XCTAssertEqual(preparation.ready?.value, 2)
        XCTAssertEqual(preparation.state, .ready)
        let previous = try XCTUnwrap(preparation.ready)
        preparation.reset()
        XCTAssertEqual(preparation.state, .idle)
        XCTAssertNil(preparation.ready)
        let next = try XCTUnwrap(preparation.start { 3 })
        await next.value
        preparation.reject(previous)
        XCTAssertEqual(preparation.state, .ready, "An old inference must not disable the new backend")
        preparation.reject(try XCTUnwrap(preparation.ready))
        XCTAssertEqual(preparation.state, .failed)
        preparation.reset()
        XCTAssertEqual(preparation.state, .idle)
    }

    private actor SelfBarrier {
        private var continuation: CheckedContinuation<Int, Never>?
        func store(_ continuation: CheckedContinuation<Int, Never>) { self.continuation = continuation }
        func release(_ value: Int) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}
