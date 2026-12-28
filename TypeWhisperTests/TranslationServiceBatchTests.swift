#if canImport(Translation)
import Translation
import XCTest
@testable import TypeWhisper

/// Regression tests for the batch translation ownership fixes: overlapping
/// requests must never lose a continuation, a stalled framework session
/// must still hit its timeout with exactly-once completion, and silently
/// untranslated segments must not ship under the target language.
/// A controllable `BatchSessionTranslator` double stands in for the Apple
/// framework session; availability and the watchdog duration are stubbed.
@available(macOS 15, *)
@MainActor
final class TranslationServiceBatchTests: XCTestCase {

    // MARK: - Doubles

    /// Async gate: `wait()` suspends until `open()` is called.
    private actor TestGate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func open() {
            guard !isOpen else { return }
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    /// Controllable stand-in for the framework batch session.
    private struct ControllableBatchSession: TranslationService.BatchSessionTranslator {
        var gate: TestGate?
        var entered: TestGate?
        var results: ([String]) -> [String]

        func prepareTranslation() async throws {}
        func translateTexts(_ texts: [String]) async throws -> [String] {
            if let entered { await entered.open() }
            if let gate { await gate.wait() }
            return results(texts)
        }
    }

    private enum BatchTestError: Error {
        case timedOutWaiting
    }

    // MARK: - Helpers

    private func makeService(
        availability: ((String, Locale.Language?, Locale.Language) async -> LanguageAvailability.Status?)? = nil,
        batchTimeout: Duration? = nil
    ) -> TranslationService {
        let service = TranslationService()
        service.availabilityStub = availability ?? { _, _, _ in .installed }
        service.batchTimeoutOverride = batchTimeout
        return service
    }

    /// Starts a batch, returning a task for its terminal outcome.
    private func startBatch(
        _ service: TranslationService,
        texts: [String],
        target: Locale.Language,
        strict: Bool = true
    ) -> Task<Result<[String], Error>, Never> {
        Task { @MainActor in
            do {
                return .success(try await service.translateBatch(texts: texts, to: target, strict: strict))
            } catch {
                return .failure(error)
            }
        }
    }

    /// Awaits a batch task, failing if it never settles — a hung batch is
    /// exactly the regression these tests guard against.
    private func awaitBatch(
        _ task: Task<Result<[String], Error>, Never>,
        timeout: Duration = .seconds(30)
    ) async throws -> Result<[String], Error> {
        try await withThrowingTaskGroup(of: Result<[String], Error>.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw BatchTestError.timedOutWaiting
            }
            defer { group.cancelAll() }
            return try await group.next() ?? .failure(BatchTestError.timedOutWaiting)
        }
    }

    private func awaitClaim(on service: TranslationService, timeoutSeconds: Double = 10) async throws {
        let deadline = Date(timeIntervalSinceNow: timeoutSeconds)
        while service.claimedBatchRequestId == nil {
            guard Date() < deadline else { throw BatchTestError.timedOutWaiting }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func assertBatchThrows(
        _ expected: TypeWhisper.TranslationError,
        _ result: Result<[String], Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .failure(let error) = result,
              let translationError = error as? TypeWhisper.TranslationError,
              translationError == expected else {
            XCTFail("expected batch to throw \(expected), got \(result)", file: file, line: line)
            return
        }
    }

    // MARK: - P1: overlapping requests

    func testCancelAllEndsARequestWaitingForDownloadApproval() async throws {
        let service = makeService(availability: { _, _, _ in .supported })
        var hostModes: [Bool] = []
        service.setInteractiveHostMode = { hostModes.append($0) }

        let request = Task { @MainActor in
            do {
                return Result<String, Error>.success(
                    try await service.translate(text: "Guten Morgen", to: Locale.Language(identifier: "en"), strict: true)
                )
            } catch {
                return .failure(error)
            }
        }
        for _ in 0..<200 where service.configuration == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(service.configuration)

        service.cancelAll(reason: "test")

        guard case .failure(let error) = await request.value else { return XCTFail("expected a cancellation") }
        XCTAssertEqual(error as? TypeWhisper.TranslationError, .cancelled)
        XCTAssertNil(service.configuration)
        XCTAssertEqual(hostModes, [true, false])
    }

    func testOverlappingBatchCallsWithinResetWindowBothFinish() async throws {
        let service = makeService()
        let german = Locale.Language(identifier: "de")

        let first = startBatch(service, texts: ["eins"], target: german)
        // Start the second call inside the first call's 100 ms reset window.
        try await Task.sleep(for: .milliseconds(50))
        let second = startBatch(service, texts: ["zwei"], target: german)

        // The second request preempts the first, which must surface
        // cancellation instead of hanging on a lost continuation.
        assertBatchThrows(.cancelled, try await awaitBatch(first))

        // The surviving request completes through its own session.
        await service.handleBatchSession(ControllableBatchSession(results: { texts in texts.map { "DE:\($0)" } }))
        let secondTranslated = try await awaitBatch(second).get()
        XCTAssertEqual(secondTranslated, ["DE:zwei"])
    }

    func testNewBatchWhileSessionExecutingResolvesBothExactlyOnce() async throws {
        let service = makeService(batchTimeout: .seconds(30))
        let german = Locale.Language(identifier: "de")
        let gate = TestGate()
        let entered = TestGate()

        let first = startBatch(service, texts: ["eins"], target: german)
        try await awaitClaim(on: service)
        // The framework session for the first request is now executing; hold it.
        let staleSession = Task { @MainActor in
            await service.handleBatchSession(ControllableBatchSession(gate: gate, entered: entered, results: { _ in ["IGNORED"] }))
        }

        await entered.wait()
        // A new request arrives while the earlier session is executing.
        let second = startBatch(service, texts: ["zwei"], target: german)

        // The superseded request must surface cancellation, not hang.
        assertBatchThrows(.cancelled, try await awaitBatch(first))

        // Releasing the stale session: its late result must be ignored, not
        // resume anything a second time.
        await gate.open()
        await staleSession.value

        // The surviving request completes through its own session.
        try await awaitClaim(on: service)
        await service.handleBatchSession(ControllableBatchSession(results: { texts in texts.map { "DE:\($0)" } }))
        let secondTranslated = try await awaitBatch(second).get()
        XCTAssertEqual(secondTranslated, ["DE:zwei"])
    }

    // MARK: - P2: timeout during an executing session

    func testStalledBatchSessionHitsTimeoutAndLateResultIsIgnored() async throws {
        let service = makeService(batchTimeout: .milliseconds(300))
        let german = Locale.Language(identifier: "de")
        let gate = TestGate()

        let first = startBatch(service, texts: ["hello"], target: german)
        try await awaitClaim(on: service)
        // Hand the claimed request to a session, then hold it past the deadline.
        Task { @MainActor in
            await service.handleBatchSession(ControllableBatchSession(gate: gate, results: { _ in ["HALLO"] }))
        }

        // The caller must time out even though the session is still running.
        assertBatchThrows(.timedOut, try await awaitBatch(first))

        // Release the session: the late result is safely ignored and the
        // timed-out request has released its registration.
        await gate.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(service.claimedBatchRequestId, "timed-out request must release its registration")
    }

    // MARK: - Unchanged-result fallback

    func testUnchangedBatchResultRetriesViaEnglish() async throws {
        let service = makeService(availability: { _, _, target in
            // Direct pair looks usable but not installed; the English legs are.
            target.minimalIdentifier == "en" ? .installed : .supported
        })
        let german = Locale.Language(identifier: "de")

        let first = startBatch(service, texts: ["Hello world", "Good morning"], target: german)
        try await awaitClaim(on: service)

        // The framework silently echoes the source text for the direct pair.
        await service.handleBatchSession(ControllableBatchSession(results: { $0 }))

        // The fallback reissues through English: drive both legs.
        try await awaitClaim(on: service)
        await service.handleBatchSession(ControllableBatchSession(results: { $0 }))
        try await awaitClaim(on: service)
        await service.handleBatchSession(ControllableBatchSession(results: { texts in
            texts.map { $0 == "Hello world" ? "Hallo Welt" : "Guten Morgen" }
        }))

        // The segments come back translated, never as source text reported
        // under the target language.
        let firstTranslated = try await awaitBatch(first).get()
        XCTAssertEqual(firstTranslated, ["Hallo Welt", "Guten Morgen"])
    }

    // MARK: - Managed model downloads

    private static let refusal = "Downloads are off"

    private func makeManagedService(
        _ status: LanguageAvailability.Status,
        onCheck: @escaping (Locale.Language?) -> Void = { _ in }
    ) -> TranslationService {
        let service = makeService(availability: { _, source, _ in
            onCheck(source)
            return status
        })
        service.modelDownloadRefusal = { Self.refusal }
        return service
    }

    func testRefusedDownloadStartsNoSessionForAMissingLanguage() async throws {
        let service = makeManagedService(.supported)
        var hostModes: [Bool] = []
        service.setInteractiveHostMode = { hostModes.append($0) }
        let english = Locale.Language(identifier: "en")
        let german = Locale.Language(identifier: "de")
        let expected = ManagedPolicyRefusal(reason: Self.refusal)

        // Not strict either: the caller has to learn why the text is not translated.
        for strict in [true, false] {
            do {
                _ = try await service.translate(text: "Guten Morgen", to: english, source: german, strict: strict)
                XCTFail("a missing language must not be requested")
            } catch {
                XCTAssertEqual(error as? ManagedPolicyRefusal, expected)
            }
            do {
                _ = try await service.translateBatch(
                    texts: ["Guten Morgen"], to: english, source: german, strict: strict
                )
                XCTFail("a missing language must not be requested")
            } catch {
                XCTAssertEqual(error as? ManagedPolicyRefusal, expected)
            }
        }
        XCTAssertNil(service.configuration)
        XCTAssertEqual(hostModes, [], "no download UI")
    }

    func testInstalledLanguageTranslatesWhileDownloadsAreRefused() async throws {
        var checkedSources: [String?] = []
        let service = makeManagedService(.installed) { checkedSources.append($0?.minimalIdentifier) }
        let batch = startBatch(
            service,
            texts: ["Guten Morgen, wie geht es dir heute?"],
            target: Locale.Language(identifier: "en")
        )
        try await awaitClaim(on: service)
        // The session gets the language that was checked, so it cannot pick a missing one.
        XCTAssertEqual(service.configuration?.source?.minimalIdentifier, "de")
        XCTAssertEqual(checkedSources, ["de"])

        await service.handleBatchSession(ControllableBatchSession(results: { _ in ["Good morning, how are you today?"] }))
        let translated = try await awaitBatch(batch).get()
        XCTAssertEqual(translated, ["Good morning, how are you today?"])
    }

    func testABatchStartingWithNumbersIsTranslatedWhileDownloadsAreRefused() async throws {
        var checkedSources: [String?] = []
        let service = makeManagedService(.installed) { checkedSources.append($0?.minimalIdentifier) }
        let numbers = ["1", "2", "3", "4", "5"]
        let batch = startBatch(
            service,
            texts: numbers + ["Guten Morgen, wie geht es dir heute?"],
            target: Locale.Language(identifier: "en")
        )
        try await awaitClaim(on: service)
        XCTAssertEqual(service.configuration?.source?.minimalIdentifier, "de")
        XCTAssertEqual(checkedSources, ["de"])

        let expected = numbers + ["Good morning, how are you today?"]
        await service.handleBatchSession(ControllableBatchSession(results: { _ in expected }))
        let translated = try await awaitBatch(batch).get()
        XCTAssertEqual(translated, expected)
    }

    func testTextWithoutALanguageStaysAsItIsWhileDownloadsAreRefused() async throws {
        let service = makeManagedService(.supported)
        let english = Locale.Language(identifier: "en")

        let text = try await service.translate(text: "123", to: english)
        let texts = try await service.translateBatch(texts: ["123"], to: english)

        XCTAssertEqual(text, "123")
        XCTAssertEqual(texts, ["123"])
        XCTAssertNil(service.configuration)
    }

    // MARK: - P2: strict fallback rejects invalid final output

    /// Drives one full fallback round: the direct leg echoes the source, the
    /// English leg translates, and the target leg answers with `targetResults`.
    private func driveFallbackRound(
        _ service: TranslationService,
        targetResults: @escaping ([String]) -> [String]
    ) async throws {
        try await awaitClaim(on: service)
        // Direct leg echoes the source; the fallback retries through English.
        await service.handleBatchSession(ControllableBatchSession(results: { $0 }))
        try await awaitClaim(on: service)
        await service.handleBatchSession(ControllableBatchSession(results: { _ in ["Hello world"] }))
        try await awaitClaim(on: service)
        await service.handleBatchSession(ControllableBatchSession(results: targetResults))
    }

    private func makeFallbackService() -> TranslationService {
        makeService(availability: { _, _, target in
            // Direct pair looks usable but not installed; the English legs are.
            target.minimalIdentifier == "en" ? .installed : .supported
        })
    }

    func testEmptyTargetLegResponseThrowsInStrictMode() async throws {
        let service = makeFallbackService()
        let german = Locale.Language(identifier: "de")

        let batch = startBatch(service, texts: ["Bonjour le monde"], target: german, strict: true)
        // The target leg answers empty: strict must fail, not report success.
        try await driveFallbackRound(service, targetResults: { _ in [""] })

        assertBatchThrows(.noTranslation, try await awaitBatch(batch))
    }

    func testEmptyTargetLegResponseKeepsSourceWhenNotStrict() async throws {
        let service = makeFallbackService()
        let german = Locale.Language(identifier: "de")

        let batch = startBatch(service, texts: ["Bonjour le monde"], target: german, strict: false)
        try await driveFallbackRound(service, targetResults: { _ in [""] })

        let translated = try await awaitBatch(batch).get()
        XCTAssertEqual(translated, ["Bonjour le monde"])
    }

    func testEchoedEnglishIntermediateThrowsInStrictMode() async throws {
        let service = makeFallbackService()
        let german = Locale.Language(identifier: "de")

        let batch = startBatch(service, texts: ["Bonjour le monde"], target: german, strict: true)
        // The target leg echoes the English intermediate unchanged: strict
        // must fail instead of reporting English as German.
        try await driveFallbackRound(service, targetResults: { _ in ["Hello world"] })

        assertBatchThrows(.noTranslation, try await awaitBatch(batch))
    }

    func testEchoedEnglishIntermediateKeepsSourceWhenNotStrict() async throws {
        let service = makeFallbackService()
        let german = Locale.Language(identifier: "de")

        let batch = startBatch(service, texts: ["Bonjour le monde"], target: german, strict: false)
        try await driveFallbackRound(service, targetResults: { _ in ["Hello world"] })

        let translated = try await awaitBatch(batch).get()
        XCTAssertEqual(translated, ["Bonjour le monde"])
    }
    // MARK: - Stale single-text sessions

    private struct ControllableSingleSession: TranslationService.SingleSessionTranslator {
        var gate: TestGate?
        var entered: TestGate?
        var result: Result<String, Error>

        func prepareTranslation() async throws {}
        func translateText(_ text: String) async throws -> String {
            if let entered { await entered.open() }
            if let gate { await gate.wait() }
            return try result.get()
        }
    }

    private func verifyStaleSingleSession(_ staleResult: Result<String, Error>) async throws {
        let service = makeService()
        let gate = TestGate()
        let entered = TestGate()
        let first = Task { @MainActor in
            do { return Result<[String], Error>.success([try await service.translate(
                text: "erste Anfrage", to: .init(identifier: "en"), strict: true
            )]) } catch { return .failure(error) }
        }
        let deadline = Date(timeIntervalSinceNow: 10)
        while service.configuration == nil {
            guard Date() < deadline else { throw BatchTestError.timedOutWaiting }
            try await Task.sleep(for: .milliseconds(10))
        }
        let staleSession = Task { @MainActor in
            await service.handleSingleSession(ControllableSingleSession(
                gate: gate, entered: entered, result: staleResult
            ))
        }
        await entered.wait()
        let second = Task { @MainActor in
            do { return Result<[String], Error>.success([try await service.translate(
                text: "zweite Anfrage", to: .init(identifier: "en"), strict: true
            )]) } catch { return .failure(error) }
        }
        assertBatchThrows(.cancelled, try await awaitBatch(first))
        await gate.open()
        await staleSession.value
        await service.handleSingleSession(ControllableSingleSession(result: .success("second request")))
        let translated = try await awaitBatch(second).get()
        XCTAssertEqual(translated, ["second request"])
    }

    func testStaleSingleSessionSuccessCannotCompleteNewRequest() async throws {
        try await verifyStaleSingleSession(.success("first request"))
    }

    func testStaleSingleSessionErrorCannotCompleteNewRequest() async throws {
        try await verifyStaleSingleSession(.failure(TypeWhisper.TranslationError.noTranslation))
    }

}
#endif
