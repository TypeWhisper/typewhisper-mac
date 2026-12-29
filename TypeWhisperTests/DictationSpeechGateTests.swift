import Foundation
import os
import XCTest
@testable import TypeWhisper

final class DictationSpeechGateTests: XCTestCase {
    private static let sampleRate = Int(AudioRecordingService.targetSampleRate)

    /// Hears speech in every sample above zero and records what it was given.
    private final class FakeClassifier: DictationSpeechClassifying {
        final class Log: Sendable {
            let state = OSAllocatedUnfairLock(initialState: (created: 0, heard: [Float](), finished: 0, reused: 0))
        }
        struct Failure: Error {}

        let log: Log
        let failsToFinish: Bool
        let beforeHearing: @Sendable () -> Void

        init(log: Log, failsToFinish: Bool = false, beforeHearing: @escaping @Sendable () -> Void = {}) {
            self.log = log
            self.failsToFinish = failsToFinish
            self.beforeHearing = beforeHearing
            log.state.withLock { $0.created += 1 }
        }

        func append(_ samples: ArraySlice<Float>) throws -> Bool {
            beforeHearing()
            log.state.withLock { $0.heard += samples }
            return samples.contains { $0 > 0 }
        }

        func finish() throws -> Bool? {
            log.state.withLock { $0.finished += 1 }
            if failsToFinish { throw Failure() }
            return false
        }

        func startNextRecording() throws {
            log.state.withLock { $0.reused += 1 }
        }
    }

    /// A recording buffer as the gate reads it: it grows, and the stop empties it.
    private final class Recording: Sendable {
        let samples = OSAllocatedUnfairLock(initialState: [Float]())

        func read(since offset: Int) -> (samples: [Float], nextOffset: Int) {
            samples.withLock { (Array($0.dropFirst(offset)), $0.count) }
        }
    }

    func testSpeechDuringTheRecordingSettlesTheVerdictBeforeTheStop() async throws {
        let log = FakeClassifier.Log()
        let recording = Recording()
        let gate = DictationSpeechGate { FakeClassifier(log: log) }
        gate.start { recording.read(since: $0) }
        recording.samples.withLock { $0 = [Float](repeating: 1, count: 100) }
        try await waitUntil { log.state.withLock { !$0.heard.isEmpty } }
        recording.samples.withLock { $0 += [Float](repeating: 1, count: 100) }
        try await Task.sleep(for: .milliseconds(600))

        let verdict = await gate.verdict(for: [Float](repeating: 1, count: 200))

        XCTAssertEqual(verdict, .speech)
        log.state.withLock {
            XCTAssertEqual($0.heard.count, 100, "Nothing is classified after the first speech")
            XCTAssertEqual($0.finished, 0)
        }
    }

    func testVerdictAfterTheStopHearsOnlyTheRestOfTheRecording() async throws {
        let log = FakeClassifier.Log()
        let recording = Recording()
        let gate = DictationSpeechGate { FakeClassifier(log: log) }
        let start = (0..<100).map { -Float($0) }
        gate.start { recording.read(since: $0) }
        recording.samples.withLock { $0 = start }
        try await waitUntil { log.state.withLock { $0.heard.count == 100 } }
        // The stop empties the buffer, and a check that is still due reads nothing from it.
        recording.samples.withLock { $0 = [] }
        try await Task.sleep(for: .milliseconds(400))

        let verdict = await gate.verdict(for: start + [-1, -2])

        XCTAssertEqual(verdict, .noSpeech)
        log.state.withLock {
            XCTAssertEqual($0.heard, start + [-1, -2])
            XCTAssertEqual($0.created, 1)
            XCTAssertEqual($0.finished, 1)
        }
    }

    func testSpeechInTheRestOfTheRecordingCounts() async {
        let gate = DictationSpeechGate { FakeClassifier(log: FakeClassifier.Log()) }

        let verdict = await gate.verdict(for: [Float](repeating: 0, count: 100) + [1])

        XCTAssertEqual(verdict, .speech)
    }

    func testRecordingThatDoesNotContinueWhatWasHeardIsJudgedFromItsStart() async throws {
        let log = FakeClassifier.Log()
        let recording = Recording()
        let gate = DictationSpeechGate { FakeClassifier(log: log) }
        gate.start { recording.read(since: $0) }
        recording.samples.withLock { $0 = [Float](repeating: 0, count: 100) }
        try await waitUntil { log.state.withLock { $0.heard.count == 100 } }

        let verdict = await gate.verdict(for: [0, 0, 1])

        XCTAssertEqual(verdict, .speech)
        XCTAssertEqual(log.state.withLock { $0.created }, 2)
    }

    // MARK: - Reuse

    func testNextRecordingUsesTheLoadedClassifierAgain() async {
        let log = FakeClassifier.Log()
        let gate = DictationSpeechGate { FakeClassifier(log: log) }

        for recording in 0..<3 {
            let verdict = await gate.verdict(for: [0, 1])
            XCTAssertEqual(verdict, .speech)
            log.state.withLock {
                XCTAssertEqual($0.created, 1)
                XCTAssertEqual($0.reused, recording)
            }
        }
    }

    func testCancelledRecordingLeavesItsClassifierToTheNextOne() async throws {
        let log = FakeClassifier.Log()
        let recording = Recording()
        let gate = DictationSpeechGate { FakeClassifier(log: log) }
        gate.start { recording.read(since: $0) }
        recording.samples.withLock { $0 = [Float](repeating: 0, count: 100) }
        try await waitUntil { log.state.withLock { $0.heard.count == 100 } }
        gate.cancel()
        try await Task.sleep(for: .milliseconds(100))

        let verdict = await gate.verdict(for: [0, 1])

        XCTAssertEqual(verdict, .speech)
        log.state.withLock {
            XCTAssertEqual($0.created, 1)
            XCTAssertEqual($0.reused, 1)
        }
    }

    func testRecordingThatEndsWhileThePreviousOneIsJudgedGetsItsOwnClassifier() async throws {
        let log = FakeClassifier.Log()
        let previousMayGoOn = DispatchSemaphore(value: 0)
        let gate = DictationSpeechGate(timeout: 10) {
            let isFirst = log.state.withLock { $0.created } == 0
            return FakeClassifier(log: log, beforeHearing: {
                guard isFirst else { return }
                previousMayGoOn.wait()
                previousMayGoOn.signal()
            })
        }
        async let previousVerdict = gate.verdict(for: [0, 1])
        try await waitUntil { log.state.withLock { $0.created == 1 } }

        let verdict = await gate.verdict(for: [0, 1])
        XCTAssertEqual(verdict, .speech)
        log.state.withLock {
            XCTAssertEqual($0.created, 2)
            XCTAssertEqual($0.reused, 0)
        }

        previousMayGoOn.signal()
        let finishedPreviousVerdict = await previousVerdict
        XCTAssertEqual(finishedPreviousVerdict, .speech)
        let nextVerdict = await gate.verdict(for: [0, 1])
        XCTAssertEqual(nextVerdict, .speech)
        log.state.withLock {
            XCTAssertEqual($0.created, 2)
            XCTAssertEqual($0.reused, 1)
        }
    }

    func testClassifierThatFinishedOrFailedIsNotUsedAgain() async {
        for failsToFinish in [false, true] {
            let log = FakeClassifier.Log()
            let gate = DictationSpeechGate { FakeClassifier(log: log, failsToFinish: failsToFinish) }

            for _ in 0..<2 {
                let verdict = await gate.verdict(for: [0, 0])
                XCTAssertEqual(verdict, failsToFinish ? .unavailable : .noSpeech)
            }

            log.state.withLock {
                XCTAssertEqual($0.created, 2)
                XCTAssertEqual($0.reused, 0)
            }
        }
    }

    // MARK: - Failure fallback

    func testClassifierThatCannotStartOrFinishGivesNoVerdict() async {
        let broken = DictationSpeechGate { throw FakeClassifier.Failure() }
        let brokenVerdict = await broken.verdict(for: [0, 0])
        XCTAssertEqual(brokenVerdict, .unavailable)

        let failing = DictationSpeechGate { FakeClassifier(log: FakeClassifier.Log(), failsToFinish: true) }
        let failingVerdict = await failing.verdict(for: [0, 0])
        XCTAssertEqual(failingVerdict, .unavailable)
    }

    func testClassifierThatHangsGivesNoVerdictInTime() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let gate = DictationSpeechGate(timeout: 0.1) {
            release.wait()
            return FakeClassifier(log: FakeClassifier.Log())
        }
        let start = ContinuousClock.now

        let verdict = await gate.verdict(for: [0, 0])

        XCTAssertEqual(verdict, .unavailable)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    // MARK: - The macOS classifier

    func testSoundClassifierHearsNoSpeechInSilenceAndKeyClicks() async {
        let gate = DictationSpeechGate(timeout: 30)
        let silence = [Float](repeating: 0, count: 3 * Self.sampleRate)
        let silenceVerdict = await gate.verdict(for: silence)
        XCTAssertEqual(silenceVerdict, .noSpeech)

        var clicks = silence
        for start in stride(from: 2_000, to: clicks.count - 400, by: 5_000) {
            for offset in 0..<400 {
                clicks[start + offset] = 0.3 * exp(-Float(offset) / 40) * (offset % 3 == 0 ? 1 : -0.6)
            }
        }
        let clicksVerdict = await gate.verdict(for: clicks)
        XCTAssertEqual(clicksVerdict, .noSpeech)
    }

    func testSoundClassifierHearsSpeechBelowTheNoSpeechLevel() async throws {
        let speech = try await SpeechOnlyAudioTests().synthesizedSpeech("Please send the report before noon.")
        let peak = speech.map(abs).max() ?? 1
        // A sample peak of 0.004 keeps every slice's RMS below the 0.006 of the level check.
        let quiet = speech.map { $0 / peak * 0.004 }

        let verdict = await DictationSpeechGate(timeout: 30).verdict(for: quiet)

        XCTAssertEqual(verdict, .speech)
    }

    func testSoundClassifierJudgesTheNextRecordingLikeANewOne() async throws {
        let speech = try await SpeechOnlyAudioTests().synthesizedSpeech("Please send the report before noon.")
        let silence = [Float](repeating: 0, count: 2 * Self.sampleRate)
        // None of the lengths ends where a window begins.
        let recordings = [speech.dropLast(speech.count % 8_000 + 1_234), silence[...], speech[4_321...]]
        let reused = try SpeechClassifierStream(sampleRate: AudioRecordingService.targetSampleRate)

        for (index, recording) in recordings.enumerated() {
            if index > 0 { try reused.startNextRecording() }
            try reused.append(recording)
            let new = try SpeechClassifierStream(sampleRate: AudioRecordingService.targetSampleRate)
            try new.append(recording)

            XCTAssertFalse(new.windows.isEmpty)
            XCTAssertEqual(reused.windows.count, new.windows.count)
            for (window, expected) in zip(reused.windows, new.windows) {
                XCTAssertEqual(window.start, expected.start, accuracy: 0.001)
                XCTAssertEqual(window.end, expected.end, accuracy: 0.001)
                XCTAssertEqual(window.speechConfidence, expected.speechConfidence, accuracy: 0.0001)
                XCTAssertEqual(window.bodySoundConfidence, expected.bodySoundConfidence, accuracy: 0.0001)
            }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}
