import XCTest
@testable import TypeWhisper

@MainActor
private final class HeldTranslator: LiveSubtitlesTranslating {
    private(set) var requests: [String] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    var holdsRequests = true

    func canTranslateDrafts(source: String?, target: String) async -> Bool { true }

    func translate(_ text: String, source: String?, target: String) async -> String? {
        requests.append(target)
        if holdsRequests {
            await withCheckedContinuation { held.append($0) }
        }
        return "\(target): \(text)"
    }

    func releaseAll() {
        let waiting = held
        held.removeAll()
        waiting.forEach { $0.resume() }
    }

    func reset() {}
}

final class LiveSubtitlesTests: XCTestCase {
    private let rate = 16_000

    private func tone(_ seconds: Double, amplitude: Float = 0.1) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { amplitude * sin(Float($0) * 2 * .pi * 220 / Float(rate)) }
    }

    private func quiet(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * Double(rate)))
    }

    /// Feeds audio in 100 ms chunks, as the system audio stream delivers it.
    private func run(_ segmenter: inout SubtitleUtteranceSegmenter, _ audio: [Float]) -> [SubtitleUtteranceSegmenter.Event] {
        stride(from: 0, to: audio.count, by: 1_600).flatMap { start in
            segmenter.process(Array(audio[start..<min(audio.count, start + 1_600)]))
        }
    }

    private func utterances(in events: [SubtitleUtteranceSegmenter.Event]) -> [Int] {
        var lengths: [Int] = []
        var current: Int?
        for event in events {
            switch event {
            case .started(let samples): current = samples.count
            case .audio(let samples): current = (current ?? 0) + samples.count
            case .ended:
                if let current { lengths.append(current) }
                current = nil
            }
        }
        return lengths
    }

    func testSpeechBetweenPausesBecomesOneUtteranceWithItsStart() {
        var segmenter = SubtitleUtteranceSegmenter()
        let events = run(&segmenter, quiet(1) + tone(2) + quiet(1))

        let lengths = utterances(in: events)
        XCTAssertEqual(lengths.count, 1)
        guard let length = lengths.first else { return XCTFail("no utterance") }
        // The whole tone plus the hangover, and no more than the preroll before it.
        XCTAssertGreaterThanOrEqual(length, 2 * rate + Int(0.6 * Double(rate)) - 320)
        XCTAssertLessThanOrEqual(length, 2 * rate + Int(0.9 * Double(rate)) + 320)
    }

    func testShortPausesInsideASentenceDoNotSplitIt() {
        var segmenter = SubtitleUtteranceSegmenter()
        let speech = tone(1) + quiet(0.3) + tone(1) + quiet(0.3) + tone(1)
        let events = run(&segmenter, quiet(1) + speech + quiet(1))

        XCTAssertEqual(utterances(in: events).count, 1)
    }

    func testAShortPauseEndsALongUtterance() {
        var segmenter = SubtitleUtteranceSegmenter()
        let events = run(&segmenter, quiet(1) + tone(5) + quiet(0.35) + tone(2) + quiet(1))

        let lengths = utterances(in: events)
        XCTAssertEqual(lengths.count, 2)
        guard let first = lengths.first else { return XCTFail("no utterance") }
        XCTAssertLessThan(first, 6 * rate)
    }

    func testLongSpeechIsCutAtTheLongestUtteranceAndGoesOn() {
        var segmenter = SubtitleUtteranceSegmenter()
        let audio = quiet(1) + tone(30) + quiet(1)
        let events = run(&segmenter, audio)

        let lengths = utterances(in: events)
        XCTAssertEqual(lengths.count, 3)
        XCTAssertTrue(lengths.dropLast().allSatisfy { $0 <= 12 * rate + 320 })

        // The parts join up to the input without a lost or repeated sample at the cuts.
        let joined = events.flatMap { event -> [Float] in
            switch event {
            case .started(let samples), .audio(let samples): samples
            case .ended: []
            }
        }
        let toneStart = rate
        let leadingQuiet = joined.prefix { $0 == 0 }.count
        // The tone itself starts with a zero sample.
        let offset = toneStart + 1 - leadingQuiet
        XCTAssertGreaterThanOrEqual(offset, 0)
        XCTAssertLessThanOrEqual(offset, toneStart)
        XCTAssertGreaterThanOrEqual(offset + joined.count, toneStart + 30 * rate)
        XCTAssertLessThanOrEqual(offset + joined.count, audio.count)
        XCTAssertTrue(joined.elementsEqual(audio[offset..<min(audio.count, offset + joined.count)]))
    }

    func testSteadyBackgroundNoiseRaisesTheThreshold() {
        var segmenter = SubtitleUtteranceSegmenter()
        // Loud enough to count as speech until the floor adapts to it.
        let noise = tone(12, amplitude: 0.02)
        _ = run(&segmenter, noise)
        let events = run(&segmenter, tone(3, amplitude: 0.02) + tone(2, amplitude: 0.2) + tone(2, amplitude: 0.02))

        XCTAssertGreaterThan(segmenter.threshold, 0.02)
        XCTAssertEqual(utterances(in: events).count, 1)
    }

    func testSilenceStartsNothing() {
        var segmenter = SubtitleUtteranceSegmenter()
        XCTAssertTrue(run(&segmenter, quiet(5)).isEmpty)
        XCTAssertTrue(segmenter.flush().isEmpty)
    }

    func testFlushEndsARunningUtterance() {
        var segmenter = SubtitleUtteranceSegmenter()
        _ = run(&segmenter, quiet(0.5) + tone(1))
        XCTAssertTrue(segmenter.isInUtterance)

        let events = segmenter.flush()
        guard case .ended = events.last else { return XCTFail("expected an end, got \(events)") }
        XCTAssertFalse(segmenter.isInUtterance)
    }

    func testASavedPanelPositionIsMovedOntoItsScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: 760, height: 170)

        // Fits: kept as it is.
        XCTAssertEqual(
            LiveSubtitlesPanelController.restoredOrigin(NSPoint(x: 100, y: 40), size: size, screens: [screen]),
            NSPoint(x: 100, y: 40)
        )
        // One pixel on the screen: moved fully onto it.
        XCTAssertEqual(
            LiveSubtitlesPanelController.restoredOrigin(NSPoint(x: 1439, y: 40), size: size, screens: [screen]),
            NSPoint(x: 680, y: 40)
        )
        // On a screen that is gone: no saved position.
        XCTAssertNil(LiveSubtitlesPanelController.restoredOrigin(NSPoint(x: 3000, y: 40), size: size, screens: [screen]))
    }

    func testTargetLanguageFollowsTheSystemUnlessSet() {
        XCTAssertEqual(LiveSubtitleLanguages.targetLanguage(storedValue: nil, systemLanguage: "de-DE"), "de")
        XCTAssertEqual(LiveSubtitleLanguages.targetLanguage(storedValue: "ja", systemLanguage: "de-DE"), "ja")
        XCTAssertNil(LiveSubtitleLanguages.targetLanguage(storedValue: LiveSubtitleLanguages.noTranslation, systemLanguage: "de-DE"))
        XCTAssertEqual(LiveSubtitleLanguages.targetLanguage(storedValue: nil, systemLanguage: "zh-Hans-CN"), "zh-Hans")
    }

    func testTextInTheTargetLanguageIsNotTranslated() {
        XCTAssertFalse(LiveSubtitleLanguages.needsTranslation(source: "de-DE", target: "de"))
        XCTAssertTrue(LiveSubtitleLanguages.needsTranslation(source: "en", target: "de"))
        XCTAssertTrue(LiveSubtitleLanguages.needsTranslation(source: nil, target: "de"))
        XCTAssertFalse(LiveSubtitleLanguages.needsTranslation(source: "en", target: nil))
    }

    func testPunctuationAloneMakesNoLine() {
        XCTAssertFalse(LiveSubtitleLanguages.isMeaningful(" . "))
        XCTAssertFalse(LiveSubtitleLanguages.isMeaningful("…"))
        XCTAssertTrue(LiveSubtitleLanguages.isMeaningful("Ja."))
        XCTAssertTrue(LiveSubtitleLanguages.isMeaningful("42"))
    }

    @MainActor
    func testADraftIsTranslatedAgainWhenTheTargetChangesDuringARequest() async throws {
        let suite = "LiveSubtitlesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let translator = HeldTranslator()
        let service = LiveSubtitlesService(
            modelManager: ModelManagerService(),
            translator: translator,
            defaults: defaults,
            systemLanguage: { "de-DE" }
        )
        service.draftTranslationInterval = 0
        service.spokenLanguage = "en"
        service.targetLanguageSetting = "de"

        service.receiveDraft(lineId: 1, text: "Good morning")
        try await waitUntil { translator.requests == ["de"] }

        service.targetLanguageSetting = "fr"
        translator.holdsRequests = false
        translator.releaseAll()

        try await waitUntil { service.draft?.translation == "fr: Good morning" }
        XCTAssertEqual(translator.requests, ["de", "fr"])
    }

    @MainActor
    func testANewDraftIsTranslatedWhenTheOlderDraftsRequestFinishes() async throws {
        let suite = "LiveSubtitlesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let translator = HeldTranslator()
        let service = LiveSubtitlesService(
            modelManager: ModelManagerService(),
            translator: translator,
            defaults: defaults,
            systemLanguage: { "de-DE" }
        )
        service.draftTranslationInterval = 0
        service.spokenLanguage = "en"

        service.receiveDraft(lineId: 1, text: "Good morning")
        try await waitUntil { translator.requests.count == 1 }

        // The next utterance speaks while the first request still runs.
        service.receiveDraft(lineId: 2, text: "How are you")
        translator.holdsRequests = false
        translator.releaseAll()

        try await waitUntil { service.draft?.translation == "de: How are you" }
        XCTAssertEqual(service.draft?.id, 2)
    }

    @MainActor
    func testAWaitingDraftTranslationPicksUpANewerDraft() async throws {
        let suite = "LiveSubtitlesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let translator = HeldTranslator()
        translator.holdsRequests = false
        let service = LiveSubtitlesService(
            modelManager: ModelManagerService(),
            translator: translator,
            defaults: defaults,
            systemLanguage: { "de-DE" }
        )
        service.draftTranslationInterval = 0.3
        service.spokenLanguage = "en"

        service.receiveDraft(lineId: 1, text: "Good morning")
        try await waitUntil { service.draft?.translation == "de: Good morning" }

        // Both arrive within the interval: the first waits, the second must not be lost.
        service.receiveDraft(lineId: 1, text: "Good morning everyone")
        service.receiveDraft(lineId: 2, text: "How are you")

        try await waitUntil { service.draft?.translation == "de: How are you" }
        XCTAssertEqual(service.draft?.id, 2)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}
