import XCTest
@testable import TypeWhisper

@MainActor
private final class HeldTranslator: LiveSubtitlesTranslating {
    private(set) var requests: [String] = []
    private(set) var checks: [String] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var heldChecks: [CheckedContinuation<Void, Never>] = []
    var holdsRequests = true
    var holdsChecks = false
    /// Targets with an installed pair, or nil for all.
    var installedTargets: Set<String>?
    /// Sources with an installed pair, or nil for all.
    var installedSources: Set<String>?

    func canTranslateDrafts(source: String?, target: String) async -> Bool {
        checks.append(target)
        if holdsChecks {
            await withCheckedContinuation { heldChecks.append($0) }
        }
        return (installedTargets?.contains(target) ?? true)
            && (installedSources.map { source.map($0.contains) ?? false } ?? true)
    }

    func releaseChecks() {
        let waiting = heldChecks
        heldChecks.removeAll()
        waiting.forEach { $0.resume() }
    }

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
        assertJoinedUtterances(events, cover: audio, toneStart: rate, toneLength: 30 * rate)
    }

    func testASpeechTailShorterThanTheOnsetSurvivesACut() {
        var segmenter = SubtitleUtteranceSegmenter()
        // Ends 0.06 s after the cut at 12 s, less than the 0.12 s an onset needs.
        let toneLength = Int(11.88 * Double(rate))
        let audio = quiet(1) + Array(tone(12).prefix(toneLength)) + quiet(1)
        let events = run(&segmenter, audio)

        XCTAssertEqual(utterances(in: events).count, 2)
        assertJoinedUtterances(events, cover: audio, toneStart: rate, toneLength: toneLength)
    }

    /// The utterances, joined, are one contiguous slice of the input that holds the whole tone.
    private func assertJoinedUtterances(
        _ events: [SubtitleUtteranceSegmenter.Event],
        cover audio: [Float],
        toneStart: Int,
        toneLength: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let joined = events.flatMap { event -> [Float] in
            switch event {
            case .started(let samples), .audio(let samples): samples
            case .ended: []
            }
        }
        let leadingQuiet = joined.prefix { $0 == 0 }.count
        // The tone itself starts with a zero sample.
        let offset = toneStart + 1 - leadingQuiet
        XCTAssertGreaterThanOrEqual(offset, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(offset, toneStart, file: file, line: line)
        XCTAssertGreaterThanOrEqual(offset + joined.count, toneStart + toneLength, file: file, line: line)
        XCTAssertLessThanOrEqual(offset + joined.count, audio.count, file: file, line: line)
        guard offset >= 0, offset <= audio.count else { return }
        XCTAssertTrue(
            joined.elementsEqual(audio[offset..<min(audio.count, offset + joined.count)]),
            file: file, line: line
        )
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
            LiveSubtitlesPanelController.fittedFrame(from: NSRect(origin: NSPoint(x: 100, y: 40), size: size), size: size, screens: [screen])?.origin,
            NSPoint(x: 100, y: 40)
        )
        // One pixel on the screen: moved fully onto it.
        XCTAssertEqual(
            LiveSubtitlesPanelController.fittedFrame(from: NSRect(origin: NSPoint(x: 1439, y: 40), size: size), size: size, screens: [screen])?.origin,
            NSPoint(x: 680, y: 40)
        )
        // On a screen that is gone: no saved position.
        XCTAssertNil(LiveSubtitlesPanelController.fittedFrame(from: NSRect(origin: NSPoint(x: 3000, y: 40), size: size), size: size, screens: [screen])?.origin)
    }

    @MainActor
    func testAppearanceDefaultsAndPersistence() throws {
        let suite = "LiveSubtitlesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func makeService() -> LiveSubtitlesService {
            LiveSubtitlesService(modelManager: ModelManagerService(), translator: HeldTranslator(), defaults: defaults)
        }

        let service = makeService()
        XCTAssertEqual(service.textSize, .medium)
        XCTAssertFalse(service.highContrast)
        defaults.set("unknown", forKey: UserDefaultsKeys.liveSubtitlesTextSize)
        XCTAssertEqual(makeService().textSize, .medium)

        service.textSize = .large
        service.highContrast = true
        let reopened = makeService()
        XCTAssertEqual(reopened.textSize, .large)
        XCTAssertTrue(reopened.highContrast)
    }

    func testGrowingAtTopRightStaysOnSecondaryDisplay() throws {
        let secondary = NSRect(x: -1280, y: 0, width: 1280, height: 800)
        let neighbor = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let medium = LiveSubtitlesTextSize.medium.layout.panel
        XCTAssertEqual(medium, NSSize(width: 760, height: 170))
        let oldFrame = NSRect(x: secondary.maxX - medium.width, y: secondary.maxY - medium.height,
                              width: medium.width, height: medium.height)
        let large = LiveSubtitlesTextSize.large.layout.panel
        let frame = try XCTUnwrap(LiveSubtitlesPanelController.fittedFrame(from: oldFrame, size: large, screens: [neighbor, secondary]))
        XCTAssertEqual(frame.size, large)
        XCTAssertEqual(frame.maxX, secondary.maxX)
        XCTAssertEqual(frame.maxY, secondary.maxY)
        XCTAssertTrue(secondary.contains(frame))
    }

    func testLargePanelFitsNarrowDisplayBeforeOverlappingNeighbor() throws {
        let narrow = NSRect(x: -500, y: 0, width: 500, height: 800)
        let neighbor = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let previous = NSRect(x: -500, y: 40, width: 500, height: 170)
        let large = LiveSubtitlesTextSize.large.layout.panel
        XCTAssertEqual(large.width, 1040)
        let frame = try XCTUnwrap(LiveSubtitlesPanelController.fittedFrame(from: previous, size: large, screens: [neighbor, narrow]))
        XCTAssertEqual(frame.width, narrow.width)
        XCTAssertEqual(frame.height, large.height)
        XCTAssertTrue(narrow.contains(frame))
    }

    func testRestoringSavedPositionStraddlingSeamPrefersMajorityOverlapDisplay() throws {
        let left = NSRect(x: -1280, y: 0, width: 1280, height: 800)
        let right = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let medium = LiveSubtitlesTextSize.medium.layout.panel
        // Origin is inside `left`, but 660 of 760 pt sit on `right`.
        let savedOrigin = NSPoint(x: -100, y: 40)

        let frame = try XCTUnwrap(
            LiveSubtitlesPanelController.restoredFrame(from: savedOrigin, size: medium, screens: [left, right])
        )
        XCTAssertEqual(frame.origin, NSPoint(x: 0, y: 40))
        XCTAssertEqual(frame.size, medium)
        XCTAssertTrue(right.contains(frame))
    }

    func testRestoringPartiallyOffscreenSavedPositionFallsBackToLargestPreset() throws {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let small = LiveSubtitlesTextSize.small.layout.panel
        // Origin was dragged off the left edge while Large (1040x240) still overlapped the screen,
        // then restored after switching to Small (620x150).
        let savedOrigin = NSPoint(x: -800, y: 40)

        let frame = try XCTUnwrap(
            LiveSubtitlesPanelController.restoredFrame(from: savedOrigin, size: small, screens: [screen])
        )
        XCTAssertEqual(frame.origin, NSPoint(x: 0, y: 40))
        XCTAssertEqual(frame.size, small)
        XCTAssertTrue(screen.contains(frame))

        // On a screen that is gone: no saved position.
        XCTAssertNil(
            LiveSubtitlesPanelController.restoredFrame(from: NSPoint(x: 3000, y: 40), size: small, screens: [screen])
        )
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
    func testADraftIsTranslatedWhenTheTargetChangesDuringTheAvailabilityCheck() async throws {
        let suite = "LiveSubtitlesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let translator = HeldTranslator()
        translator.holdsRequests = false
        translator.holdsChecks = true
        // The old pair is not installed, the new one is.
        translator.installedTargets = ["fr"]
        let service = LiveSubtitlesService(
            modelManager: ModelManagerService(),
            translator: translator,
            defaults: defaults,
            systemLanguage: { "de-DE" }
        )
        service.draftTranslationInterval = 0
        service.spokenLanguage = "en"

        service.receiveDraft(lineId: 1, text: "Good morning")
        try await waitUntil { translator.checks == ["de"] }

        service.targetLanguageSetting = "fr"
        translator.holdsChecks = false
        translator.releaseChecks()

        try await waitUntil { service.draft?.translation == "fr: Good morning" }
        XCTAssertEqual(translator.requests, ["fr"])
    }

    @MainActor
    func testADraftIsTranslatedWhenItsDetectedLanguageChangesDuringTheAvailabilityCheck() async throws {
        let suite = "LiveSubtitlesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let translator = HeldTranslator()
        translator.holdsRequests = false
        translator.holdsChecks = true
        // Only the pair from Spanish is installed.
        translator.installedSources = ["es"]
        let service = LiveSubtitlesService(
            modelManager: ModelManagerService(),
            translator: translator,
            defaults: defaults,
            systemLanguage: { "de-DE" }
        )
        service.draftTranslationInterval = 0
        let english = "Good morning everyone, thank you all for joining the call today"
        let spanish = "Buenos días a todos, gracias por unirse a la llamada de hoy"
        XCTAssertEqual(LiveSubtitleLanguages.detectedLanguage(of: english).flatMap(LiveSubtitleLanguages.baseCode), "en")
        XCTAssertEqual(LiveSubtitleLanguages.detectedLanguage(of: spanish).flatMap(LiveSubtitleLanguages.baseCode), "es")

        service.receiveDraft(lineId: 1, text: english)
        try await waitUntil { translator.checks.count == 1 }

        // The engine revises the same draft, and it now reads as Spanish.
        service.receiveDraft(lineId: 1, text: spanish)
        translator.holdsChecks = false
        translator.releaseChecks()

        try await waitUntil { service.draft?.translation == "de: \(spanish)" }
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

    #if canImport(Translation)
    @available(macOS 15, *)
    @MainActor
    func testStoppingCancelsATranslationStillCheckingAvailability() async throws {
        actor Gate {
            private var waiter: CheckedContinuation<Void, Never>?
            private var isOpen = false
            func wait() async {
                if isOpen { return }
                await withCheckedContinuation { waiter = $0 }
            }
            func open() {
                isOpen = true
                waiter?.resume()
                waiter = nil
            }
        }
        @MainActor final class Record {
            var checks = 0
            var hostModes: [Bool] = []
        }
        let gate = Gate()
        let record = Record()
        let service = TranslationService()
        service.setInteractiveHostMode = { record.hostModes.append($0) }
        service.availabilityStub = { _, _, _ in
            await MainActor.run { record.checks += 1 }
            await gate.wait()
            return .supported
        }
        let translator = LiveSubtitlesTranslator(translationService: service)

        // No source language, so the request goes to the service, not a fast session.
        let request = Task { await translator.translate("Guten Morgen", source: nil, target: "en") }
        try await waitUntil { record.checks == 1 }

        translator.reset()
        await gate.open()

        let result = await request.value
        XCTAssertNil(result)
        XCTAssertEqual(record.hostModes, [], "no download UI after a stop")
        XCTAssertNil(service.configuration)
    }

    @available(macOS 15, *)
    @MainActor
    func testAMissingLanguageReportsTheRefusedDownloadUntilAReset() async throws {
        let service = TranslationService()
        service.availabilityStub = { _, _, _ in .supported }
        service.modelDownloadRefusal = { "Downloads are off" }
        let translator = LiveSubtitlesTranslator(translationService: service)

        // No source language, so the request goes to the service, not a fast session.
        let translated = await translator.translate("Guten Morgen zusammen", source: nil, target: "en")

        XCTAssertNil(translated)
        XCTAssertNil(service.configuration)
        XCTAssertEqual(translator.translationRefusal, "Downloads are off")
        translator.reset()
        XCTAssertNil(translator.translationRefusal)
    }

    @available(macOS 15, *)
    @MainActor
    func testATranslationFinishedBeforeAResetIsDroppedAfterIt() async throws {
        struct Session: TranslationService.SingleSessionTranslator {
            func prepareTranslation() async throws {}
            func translateText(_ text: String) async throws -> String { "Good morning" }
        }
        let service = TranslationService()
        service.availabilityStub = { _, _, _ in .installed }
        let translator = LiveSubtitlesTranslator(translationService: service)
        let request = Task { await translator.translate("Guten Morgen", source: nil, target: "en") }
        try await waitUntil { service.configuration != nil }

        // The session has its result, but the request only resumes after the reset.
        await service.handleSingleSession(Session())
        translator.reset()

        let result = await request.value
        XCTAssertNil(result)
    }
    #endif

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}
