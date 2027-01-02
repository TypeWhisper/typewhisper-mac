import AVFoundation
import Combine
import CryptoKit
import XCTest
@testable import TypeWhisper

@MainActor
// @unchecked Sendable is safe here because @MainActor serializes all access in tests,
// so there are no concurrent cross-thread mutations. Revisit this if the store
// gains nonisolated mutable state or loses MainActor isolation.
private final class InMemoryUserDataSyncStore: UserDataSyncStore, @unchecked Sendable {
    var dictionaryEntries: [UserDataSyncDictionaryEntry]
    var snippets: [UserDataSyncSnippet]
    var historyRecords: [UserDataSyncHistoryRecord]
    var deletedHistoryRecords: [UserDataSyncHistoryDeletion]
    var appliedMutations: [UserDataSyncMutation] = []
    let syncsHistory = true
    /// Like the app's store, which saves the dictionary, the snippets and History one after
    /// another: the dictionary is saved, then this error ends the batch.
    var errorAfterDictionary: (any Error)?
    /// Ends the next batch before anything is saved.
    var errorBeforeDictionary: (any Error)?
    private(set) var snapshotCount = 0
    private var observers: [UUID: @MainActor @Sendable () -> Void] = [:]

    init(
        dictionaryEntries: [UserDataSyncDictionaryEntry] = [],
        snippets: [UserDataSyncSnippet] = [],
        historyRecords: [UserDataSyncHistoryRecord] = [],
        deletedHistoryRecords: [UserDataSyncHistoryDeletion] = []
    ) {
        self.dictionaryEntries = dictionaryEntries
        self.snippets = snippets
        self.historyRecords = historyRecords
        self.deletedHistoryRecords = deletedHistoryRecords
    }

    func snapshot() -> UserDataSyncSnapshot {
        snapshotCount += 1
        return UserDataSyncSnapshot(
            dictionaryEntries: dictionaryEntries,
            snippets: snippets,
            historyRecords: historyRecords,
            deletedHistoryRecords: deletedHistoryRecords
        )
    }

    func snapshot(ofHistoryRecords recordIDs: Set<UUID>) -> UserDataSyncSnapshot {
        UserDataSyncSnapshot(
            dictionaryEntries: dictionaryEntries, snippets: snippets,
            historyRecords: historyRecords.filter { recordIDs.contains($0.content.recordID) }
        )
    }

    func apply(_ mutations: [UserDataSyncMutation]) throws {
        if let error = errorBeforeDictionary {
            errorBeforeDictionary = nil
            throw error
        }
        if let error = errorAfterDictionary {
            errorAfterDictionary = nil
            try apply(mutations.filter {
                switch $0 {
                case .upsertDictionary, .deleteDictionary: true
                default: false
                }
            })
            throw error
        }
        appliedMutations.append(contentsOf: mutations)

        for mutation in mutations {
            switch mutation {
            case .restoreLegacyDictionaryRegex(let entry):
                if let index = dictionaryEntries.firstIndex(where: { $0.isLegacyLiteralCopy(of: entry) }) {
                    dictionaryEntries[index] = dictionaryEntries[index].preservingRegexMode(true)
                }
            case .upsertDictionary(let entry):
                let itemID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original, isRegex: entry.isRegex)
                let existing = dictionaryEntries.first {
                    UserDataSyncIdentity.dictionaryItemID(
                        entryType: $0.entryType,
                        original: $0.original, isRegex: $0.isRegex
                    ) == itemID
                }
                dictionaryEntries.removeAll {
                    UserDataSyncIdentity.dictionaryItemID(entryType: $0.entryType, original: $0.original, isRegex: $0.isRegex) == itemID
                }
                dictionaryEntries.append(UserDataSyncDictionaryEntry(
                    entryType: entry.entryType, original: entry.original, replacement: entry.replacement,
                    caseSensitive: entry.caseSensitive, isEnabled: entry.isEnabled,
                    isRegex: entry.isRegexFieldPresent ? entry.isRegex : (existing?.isRegex ?? false),
                    source: entry.source,
                    ctcMinSimilarity: entry.ctcMinSimilarityFieldPresent ? entry.ctcMinSimilarity : existing?.ctcMinSimilarity,
                    createdAt: entry.createdAt, updatedAt: entry.updatedAt
                ))
            case .deleteDictionary(let itemID):
                dictionaryEntries.removeAll {
                    UserDataSyncIdentity.dictionaryItemID(entryType: $0.entryType, original: $0.original, isRegex: $0.isRegex) == itemID
                }
            case .upsertSnippet(let snippet):
                let itemID = UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
                snippets.removeAll {
                    UserDataSyncIdentity.snippetItemID(trigger: $0.trigger) == itemID
                }
                snippets.append(snippet)
            case .restoreSnippetTags(let snippet):
                if let index = snippets.firstIndex(where: { $0.isTaglessCopy(of: snippet) }) {
                    snippets[index] = snippet
                }
            case .deleteSnippet(let itemID):
                snippets.removeAll {
                    UserDataSyncIdentity.snippetItemID(trigger: $0.trigger) == itemID
                }
            case .upsertHistoryContent(let content):
                upsertHistory(content: content)
            case .upsertHistoryInbox(let inbox):
                upsertHistory(inbox: inbox)
            case .upsertHistoryAudio(let audio):
                upsertHistory(audio: audio)
            case .upsertHistoryTranscript(let transcript):
                upsertHistory(recordID: transcript.recordID, updatedAt: transcript.updatedAt, transcript: transcript)
            case .upsertHistorySpeakers(let speakers):
                upsertHistory(recordID: speakers.recordID, updatedAt: speakers.updatedAt, speakers: speakers)
            case .raiseHistoryDates:
                // Tests of these dates use a real History store.
                XCTFail("This store cannot raise dates")
            case .deleteHistory(let recordID):
                historyRecords.removeAll { $0.content.recordID == recordID }
            }
        }
    }

    private func upsertHistory(content: UserDataSyncHistoryContentV1) {
        let existing = historyRecords.first { $0.content.recordID == content.recordID }
        replaceHistory(
            UserDataSyncHistoryRecord(
                content: content,
                inbox: existing?.inbox ?? Self.placeholderInbox(
                    recordID: content.recordID,
                    updatedAt: content.createdAt
                ),
                audio: existing?.audio,
                transcript: existing?.transcript,
                speakers: existing?.speakers,
                localAudioFileURL: existing?.localAudioFileURL,
                audioEligible: existing?.audioEligible ?? false
            )
        )
    }

    private func upsertHistory(inbox: UserDataSyncHistoryInboxV1) {
        let existing = historyRecords.first { $0.content.recordID == inbox.recordID }
        replaceHistory(
            UserDataSyncHistoryRecord(
                content: existing?.content ?? Self.placeholderContent(
                    recordID: inbox.recordID,
                    updatedAt: inbox.updatedAt
                ),
                inbox: inbox,
                audio: existing?.audio,
                transcript: existing?.transcript,
                speakers: existing?.speakers,
                localAudioFileURL: existing?.localAudioFileURL,
                audioEligible: existing?.audioEligible ?? false
            )
        )
    }

    private func upsertHistory(audio: UserDataSyncHistoryAudioV1) {
        let existing = historyRecords.first { $0.content.recordID == audio.recordID }
        replaceHistory(
            UserDataSyncHistoryRecord(
                content: existing?.content ?? Self.placeholderContent(
                    recordID: audio.recordID,
                    updatedAt: audio.createdAt
                ),
                inbox: existing?.inbox ?? Self.placeholderInbox(
                    recordID: audio.recordID,
                    updatedAt: audio.createdAt
                ),
                audio: audio,
                transcript: existing?.transcript,
                speakers: existing?.speakers,
                localAudioFileURL: existing?.localAudioFileURL,
                audioEligible: false
            )
        )
    }

    private func upsertHistory(
        recordID: UUID,
        updatedAt: Date,
        transcript: UserDataSyncHistoryTranscriptV1? = nil,
        speakers: UserDataSyncHistorySpeakersV1? = nil
    ) {
        let existing = historyRecords.first { $0.content.recordID == recordID }
        replaceHistory(
            UserDataSyncHistoryRecord(
                content: existing?.content ?? Self.placeholderContent(recordID: recordID, updatedAt: updatedAt),
                inbox: existing?.inbox ?? Self.placeholderInbox(recordID: recordID, updatedAt: updatedAt),
                audio: existing?.audio,
                transcript: transcript ?? existing?.transcript,
                speakers: speakers ?? existing?.speakers,
                localAudioFileURL: existing?.localAudioFileURL,
                audioEligible: existing?.audioEligible ?? false
            )
        )
    }

    private func replaceHistory(_ record: UserDataSyncHistoryRecord) {
        historyRecords.removeAll { $0.content.recordID == record.content.recordID }
        historyRecords.append(record)
    }

    private static func placeholderContent(
        recordID: UUID,
        updatedAt: Date
    ) -> UserDataSyncHistoryContentV1 {
        UserDataSyncHistoryContentV1(
            recordID: recordID,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            originDeviceID: "remote",
            originPlatform: "unknown",
            source: "other",
            processingState: "importing",
            rawTranscript: "",
            finalText: "",
            durationSeconds: 0,
            engineDisplayName: "remote"
        )
    }

    private static func placeholderInbox(
        recordID: UUID,
        updatedAt: Date
    ) -> UserDataSyncHistoryInboxV1 {
        UserDataSyncHistoryInboxV1(
            recordID: recordID,
            updatedAt: updatedAt,
            state: "none",
            kind: nil,
            completionPolicy: .explicit,
            completedAt: nil,
            safeAction: nil
        )
    }

    @discardableResult
    func observeLocalChanges(_ handler: @escaping @MainActor @Sendable () -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    func removeLocalChangeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    func notifyLocalChange() {
        for observer in Array(observers.values) {
            observer()
        }
    }
}

private final class PremiumAccountTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ date: Date) { value = date }

    var date: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class PremiumAccountTestTriggers: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<Void>.Continuation?
    private var terminated = false

    var wasTerminated: Bool { lock.withLock { terminated } }

    func stream() -> AsyncStream<Void> {
        AsyncStream { continuation in
            lock.withLock { self.continuation = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.terminated = true }
            }
        }
    }

    func yield() {
        _ = lock.withLock { continuation }?.yield()
    }
}

private actor PremiumAccountRequestGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false

    var isWaiting: Bool { waiter != nil }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}

private actor PremiumAccountHTTPRecorder {
    private let responses: [String: String]
    private let statusCodes: [String: Int]
    private(set) var requests: [URLRequest] = []

    init(
        responses: [String: String],
        statusCodes: [String: Int] = [:]
    ) {
        self.responses = responses
        self.statusCodes = statusCodes
    }

    func execute(_ request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        let path = request.url?.path ?? ""
        guard let body = responses[path],
              let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: statusCodes[path] ?? 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              ) else {
            throw URLError(.badServerResponse)
        }
        return (Data(body.utf8), response)
    }

    func recordedRequests() -> [URLRequest] {
        requests
    }
}

private final class BlockingPremiumTokenReader: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var released = false
    private var storedReadCount = 0
    private var storedReadWasOnMainThread = false

    var readCount: Int {
        lock.withLock { storedReadCount }
    }

    var readWasOnMainThread: Bool {
        lock.withLock { storedReadWasOnMainThread }
    }

    func read(service: String) -> String? {
        lock.withLock {
            storedReadCount += 1
            storedReadWasOnMainThread = Thread.isMainThread
        }
        releaseSemaphore.wait()
        return "stored-token"
    }

    func release() {
        let shouldSignal = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if shouldSignal {
            releaseSemaphore.signal()
        }
    }
}

private final class RecordingPremiumICloudBridge: PremiumICloudBridging, @unchecked Sendable {
    let isAvailable = true
    let localFolderURL: URL?

    private let lock = NSLock()
    private var storedSynchronizeCount = 0
    private var storedDeleteCount = 0
    private var storedRemovedDeviceIDs: [String] = []

    var synchronizeCount: Int { lock.withLock { storedSynchronizeCount } }
    var deleteCount: Int { lock.withLock { storedDeleteCount } }
    var removedDeviceIDs: [String] { lock.withLock { storedRemovedDeviceIDs } }

    init(localFolderURL: URL) {
        self.localFolderURL = localFolderURL
    }

    /// Thrown by every mirror pass while set.
    var synchronizeError: PremiumICloudBridgeError? {
        get { lock.withLock { storedSynchronizeError } }
        set { lock.withLock { storedSynchronizeError = newValue } }
    }
    /// Reported by every completed mirror pass.
    var report: PremiumICloudBridgeReport {
        get { lock.withLock { storedReport } }
        set { lock.withLock { storedReport = newValue } }
    }
    private var storedSynchronizeError: PremiumICloudBridgeError?
    private var storedReport = PremiumICloudBridgeReport()

    @discardableResult
    func synchronize() async throws -> PremiumICloudBridgeReport {
        let (error, report) = lock.withLock {
            storedSynchronizeCount += 1
            return (storedSynchronizeError, storedReport)
        }
        if let synchronizeGate {
            await synchronizeGate.wait()
        }
        if let error { throw error }
        return report
    }

    /// Holds mirror passes until opened, to act while one is running.
    var synchronizeGate: RemovalGate?

    func deleteRemotePackage() async throws {
        lock.withLock { storedDeleteCount += 1 }
    }

    func removeDevice(_ deviceID: String) async throws {
        lock.withLock { storedRemovedDeviceIDs.append(deviceID) }
        if let removalGate {
            await removalGate.wait()
        }
    }

    /// Holds removals until opened, to request a sync while one is running.
    var removalGate: RemovalGate?
}

/// iCloud access for tests: preparing a folder unlocks it, standing in for iCloud Drive
/// fetching the listing of a dataless folder, and every prepared folder is recorded.
private final class LockedFolderAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPrepared: [String] = []

    var prepared: Set<String> { lock.withLock { Set(storedPrepared) } }

    func access(
        unlocks: Bool = true,
        uploadStatus: @escaping @Sendable (URL) -> PremiumICloudBridgeUploadStatus = { _ in .uploaded }
    ) -> PremiumICloudBridgeFolderAccess {
        PremiumICloudBridgeFolderAccess(
            prepareDirectory: { [self] url in
                lock.withLock { storedPrepared.append(url.standardizedFileURL.path) }
                let permissions = try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
                if unlocks, (permissions as? NSNumber)?.intValue == 0 {
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                }
            },
            coordinatesChanges: true,
            uploadStatus: uploadStatus
        )
    }
}

/// A flag shared with an upload status closure.
private final class UploadedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storedIsUploaded = false

    var isUploaded: Bool {
        get { lock.withLock { storedIsUploaded } }
        set { lock.withLock { storedIsUploaded = newValue } }
    }
}

private actor RemovalGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

@MainActor
private final class PremiumAppleWebAuthenticator: AppleWebAuthenticating {
    private(set) var authorizationURLs: [URL] = []
    let callbackURL: URL

    init(callbackURL: URL) {
        self.callbackURL = callbackURL
    }

    func authenticate(at authorizationURL: URL, callbackScheme: String) async throws -> URL {
        authorizationURLs.append(authorizationURL)
        XCTAssertEqual(callbackScheme, "typewhisper")
        return callbackURL
    }
}

final class CloudFolderSyncTests: XCTestCase {
    @MainActor
    func testPremiumAccountDefersStartupTokenReadOffMainThread() async throws {
        let suiteName = "PremiumStartupToken-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let reader = BlockingPremiumTokenReader()
        defer { reader.release() }

        let service = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            isSignedInOverride: nil,
            automaticallyRefresh: false,
            startupTokenReader: { reader.read(service: $0) }
        )

        XCTAssertEqual(reader.readCount, 0)
        XCTAssertFalse(service.isSignedIn)

        for _ in 0..<100 {
            if reader.readCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertFalse(reader.readWasOnMainThread)
        XCTAssertFalse(service.isSignedIn)

        reader.release()
        for _ in 0..<100 {
            if service.isSignedIn { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(service.isSignedIn)
    }

    func testProductionPublicKeyStillVerifiesLegacyTwoDeviceEntitlement() throws {
        let response = """
        {
          "status": "active",
          "tier": "individual",
          "source": "storeKit",
          "isLifetime": false,
          "expiresAt": "2026-08-01T00:00:00Z",
          "deviceLimit": 2,
          "verifiedAt": "2026-07-16T12:00:00Z",
          "signature": "eyJzdGF0dXMiOiJhY3RpdmUiLCJ0aWVyIjoiaW5kaXZpZHVhbCIsInNvdXJjZSI6InN0b3JlS2l0IiwiaXNMaWZldGltZSI6ZmFsc2UsImV4cGlyZXNBdCI6IjIwMjYtMDgtMDFUMDA6MDA6MDBaIiwiZGV2aWNlTGltaXQiOjIsInZlcmlmaWVkQXQiOiIyMDI2LTA3LTE2VDEyOjAwOjAwWiJ9.zUbfGhBQzTCXdp3Epq0FKr_J-tX7PC_pGMN-X9G2LcNd7XiP_rW4PLObpJxY6lhJVLg1Oh-k9lHNPfkK4NmS5w"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entitlement = try decoder.decode(
            CrossDevicePremiumEntitlement.self,
            from: Data(response.utf8)
        )
        let verifier = try XCTUnwrap(CrossDevicePremiumEntitlementVerifier(
            publicKeyBase64: "8ZwFh+yrpkZZ1VsZgjpZcOz2h3jKpGG93MTdRaCPqXFn/Loqh8u36hB9FLho+ozwuHbaNeoN1MxM2/AJKyBNvQ=="
        ))

        XCTAssertEqual(verifier.verified(entitlement), entitlement)
    }

    @MainActor
    func testPremiumAccountAcceptsOnlyAuthenticallySignedCachedEntitlements() throws {
        let suiteName = "PremiumEntitlementSignature-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privateKey = P256.Signing.PrivateKey()
        let valid = try Self.signedEntitlement(privateKey: privateKey)
        defaults.set(
            try Self.entitlementEncoder.encode(valid),
            forKey: "premium.account.cachedEntitlement"
        )

        let validService = PremiumAccountService(
            defaults: defaults,
            keychainService: "\(suiteName).valid",
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )
        XCTAssertEqual(validService.entitlement, valid)
        XCTAssertTrue(validService.hasPremiumEntitlement)

        let tampered = CrossDevicePremiumEntitlement(
            status: valid.status,
            tier: "enterprise",
            source: valid.source,
            isLifetime: valid.isLifetime,
            expiresAt: valid.expiresAt,
            deviceLimit: valid.deviceLimit,
            verifiedAt: valid.verifiedAt,
            signature: valid.signature
        )
        defaults.set(
            try Self.entitlementEncoder.encode(tampered),
            forKey: "premium.account.cachedEntitlement"
        )

        let tamperedService = PremiumAccountService(
            defaults: defaults,
            keychainService: "\(suiteName).tampered",
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )
        XCTAssertNil(tamperedService.entitlement)
        XCTAssertFalse(tamperedService.hasPremiumEntitlement)
        XCTAssertNil(defaults.data(forKey: "premium.account.cachedEntitlement"))
    }

    @MainActor
    func testPremiumAccountRefreshesRecentMissingEntitlementAfterPurchase() async throws {
        let suiteName = "PremiumMissingEntitlementRefresh-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        let entitlementObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Self.entitlementEncoder.encode(entitlement)
            ) as? [String: Any]
        )
        let responseData = try JSONSerialization.data(
            withJSONObject: ["entitlement": entitlementObject]
        )
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/auth/apple/web/start": """
            {
              "authorizationURL": "https://appleid.apple.com/auth/authorize?state=server-state",
              "state": "server-state",
              "expiresAt": "2099-07-19T12:10:00.000Z"
            }
            """,
            "/v1/auth/apple/web/exchange": """
            {"accessToken": "account-token", "entitlement": null}
            """,
            "/v1/entitlements/polar/device/attach": """
            {"entitlement": null}
            """,
            "/v1/entitlements/current": try XCTUnwrap(
                String(data: responseData, encoding: .utf8)
            ),
        ])
        let authenticator = PremiumAppleWebAuthenticator(
            callbackURL: try XCTUnwrap(URL(
                string: "typewhisper://premium-auth/callback?state=server-state&code=exchange-code"
            ))
        )

        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            appleWebAuthenticator: authenticator,
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        defer { service.signOut() }

        await service.signInWithApple(
            commercialLicenseProof: CommercialLicenseLinkProof(
                key: "polar-license",
                activationId: "polar-activation"
            )
        )
        XCTAssertTrue(service.isSignedIn)
        XCTAssertNil(service.entitlement)
        defaults.set(Date(), forKey: "premium.account.lastRefresh")

        await service.refreshIfNeeded()

        XCTAssertEqual(service.entitlement, entitlement)
        XCTAssertTrue(service.hasPremiumEntitlement)
        let requests = await recorder.recordedRequests()
        XCTAssertEqual(
            requests.compactMap(\.url?.path),
            [
                "/v1/auth/apple/web/start",
                "/v1/auth/apple/web/exchange",
                "/v1/entitlements/polar/device/attach",
                "/v1/entitlements/current",
            ]
        )
    }

    @MainActor
    func testPremiumAccountKeepsRecentActiveEntitlementRefreshThrottled() async throws {
        let suiteName = "PremiumActiveEntitlementRefresh-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        defaults.set(
            try Self.entitlementEncoder.encode(entitlement),
            forKey: "premium.account.cachedEntitlement"
        )
        defaults.set(Date(), forKey: "premium.account.lastRefresh")
        let recorder = PremiumAccountHTTPRecorder(responses: [:])
        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )

        await service.refreshIfNeeded()

        XCTAssertEqual(service.entitlement, entitlement)
        let requests = await recorder.recordedRequests()
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor
    func testPremiumAccountPassesTheSignedEnvelopeOnlyWhileSignedIn() throws {
        let suiteName = "PremiumSignedEnvelope-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        defaults.set(try Self.entitlementEncoder.encode(entitlement), forKey: "premium.account.cachedEntitlement")

        func service(signedIn: Bool) -> PremiumAccountService {
            PremiumAccountService(
                defaults: defaults,
                keychainService: suiteName,
                entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
                isSignedInOverride: signedIn,
                automaticallyRefresh: false
            )
        }

        // A cached entitlement without an account token stays with the host.
        XCTAssertNil(service(signedIn: false).signedEntitlement)
        XCTAssertEqual(service(signedIn: true).signedEntitlement, entitlement.signature)
    }

    @MainActor
    func testPremiumAccountRefreshesOncePerDayWhileRunning() async throws {
        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        let clock = PremiumAccountTestClock(Self.date(0))
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/entitlements/current": try Self.entitlementResponse(entitlement),
        ])
        let service = try makeSignedInPremiumAccount(
            cached: entitlement,
            lastRefresh: Self.date(0),
            privateKey: privateKey,
            recorder: recorder,
            clock: clock
        )
        defer { service.signOut() }

        XCTAssertEqual(service.signedEntitlement, entitlement.signature)
        clock.date = Self.date(PremiumAccountService.refreshInterval - 60)
        await service.refreshIfDue()
        var requests = await recorder.recordedRequests()
        XCTAssertTrue(requests.isEmpty)

        clock.date = Self.date(PremiumAccountService.refreshInterval)
        await service.refreshIfDue()
        await service.refreshIfDue()
        requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.compactMap(\.url?.path), ["/v1/entitlements/current"])
        XCTAssertEqual(service.entitlement, entitlement)

        // A launch the same day does not reach the server either.
        await service.refreshIfNeeded()
        requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor
    func testPremiumAccountKeepsEntitlementWhenDailyRefreshFails() async throws {
        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        let clock = PremiumAccountTestClock(Self.date(PremiumAccountService.refreshInterval))
        let recorder = PremiumAccountHTTPRecorder(
            responses: ["/v1/entitlements/current": #"{"error": "unavailable"}"#],
            statusCodes: ["/v1/entitlements/current": 503]
        )
        let service = try makeSignedInPremiumAccount(
            cached: entitlement,
            lastRefresh: Self.date(0),
            privateKey: privateKey,
            recorder: recorder,
            clock: clock
        )
        defer { service.signOut() }

        await service.refreshIfDue()
        XCTAssertEqual(service.entitlement, entitlement)
        XCTAssertTrue(service.isSignedIn)
        XCTAssertNil(service.errorMessage)

        clock.date = clock.date.addingTimeInterval(PremiumAccountService.refreshRetryInterval - 60)
        await service.refreshIfDue()
        clock.date = clock.date.addingTimeInterval(60)
        await service.refreshIfDue()

        let requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(service.entitlement, entitlement)
    }

    @MainActor
    func testPremiumAccountRetriesAFailedLaunchRefreshBeforeTheDailyInterval() async throws {
        let privateKey = P256.Signing.PrivateKey()
        let clock = PremiumAccountTestClock(Self.date(60 * 60))
        let recorder = PremiumAccountHTTPRecorder(
            responses: ["/v1/entitlements/current": #"{"error": "unavailable"}"#],
            statusCodes: ["/v1/entitlements/current": 503]
        )
        // Refreshed an hour ago, but no active entitlement, so launch refreshes early.
        let service = try makeSignedInPremiumAccount(
            cached: nil,
            lastRefresh: Self.date(0),
            privateKey: privateKey,
            recorder: recorder,
            clock: clock
        )
        defer { service.signOut() }

        await service.refreshIfNeeded()
        clock.date = clock.date.addingTimeInterval(PremiumAccountService.refreshRetryInterval - 60)
        await service.refreshIfDue()
        var requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.count, 1)

        clock.date = clock.date.addingTimeInterval(60)
        await service.refreshIfDue()
        requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor
    func testPremiumAccountWaitsBeforeRetryingAFailedSignInRefresh() async throws {
        let suiteName = "PremiumSignInRefreshRetry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let clock = PremiumAccountTestClock(Self.date(0))
        let recorder = PremiumAccountHTTPRecorder(
            responses: [
                "/v1/auth/apple/web/start": """
                {
                  "authorizationURL": "https://appleid.apple.com/auth/authorize?state=server-state",
                  "state": "server-state",
                  "expiresAt": "2099-07-19T12:10:00.000Z"
                }
                """,
                "/v1/auth/apple/web/exchange": #"{"accessToken": "account-token", "entitlement": null}"#,
                "/v1/entitlements/current": #"{"error": "unavailable"}"#,
            ],
            statusCodes: ["/v1/entitlements/current": 503]
        )
        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            appleWebAuthenticator: PremiumAppleWebAuthenticator(
                callbackURL: try XCTUnwrap(URL(
                    string: "typewhisper://premium-auth/callback?state=server-state&code=exchange-code"
                ))
            ),
            keychainService: suiteName,
            entitlementPublicKeyBase64: P256.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: false,
            automaticallyRefresh: false,
            now: { clock.date }
        )
        defer { service.signOut() }

        await service.signInWithApple(commercialLicenseProof: nil)
        XCTAssertTrue(service.isSignedIn)
        clock.date = Self.date(PremiumAccountService.refreshRetryInterval - 60)
        await service.refreshIfDue()
        var refreshes = await recorder.recordedRequests().filter { $0.url?.path == "/v1/entitlements/current" }
        XCTAssertEqual(refreshes.count, 1)

        clock.date = Self.date(PremiumAccountService.refreshRetryInterval)
        await service.refreshIfDue()
        refreshes = await recorder.recordedRequests().filter { $0.url?.path == "/v1/entitlements/current" }
        XCTAssertEqual(refreshes.count, 2)
    }

    @MainActor
    func testPremiumAccountFollowsDailyRefreshTriggersWhileSignedIn() async throws {
        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        let clock = PremiumAccountTestClock(Self.date(0))
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/entitlements/current": try Self.entitlementResponse(entitlement),
        ])
        let triggers = PremiumAccountTestTriggers()
        let service = try makeSignedInPremiumAccount(
            cached: entitlement,
            lastRefresh: Self.date(0),
            privateKey: privateKey,
            recorder: recorder,
            clock: clock,
            triggers: triggers
        )
        defer { service.signOut() }
        // Let the launch refresh find the entitlement current.
        try await Task.sleep(for: .milliseconds(50))
        let launchRequests = await recorder.recordedRequests()
        XCTAssertTrue(launchRequests.isEmpty)

        // Waking after a night asleep.
        clock.date = Self.date(PremiumAccountService.refreshInterval + 8 * 60 * 60)
        triggers.yield()
        for _ in 0..<200 {
            if await recorder.recordedRequests().count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.compactMap(\.url?.path), ["/v1/entitlements/current"])

        service.signOut()
        for _ in 0..<200 where !triggers.wasTerminated {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(triggers.wasTerminated)
    }

    @MainActor
    func testPremiumAccountKeepsEntitlementWhenRefreshSignatureFails() async throws {
        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        let forged = try Self.signedEntitlement(privateKey: P256.Signing.PrivateKey())
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/entitlements/current": try Self.entitlementResponse(forged),
        ])
        let service = try makeSignedInPremiumAccount(
            cached: entitlement,
            lastRefresh: Self.date(0),
            privateKey: privateKey,
            recorder: recorder,
            clock: PremiumAccountTestClock(Self.date(PremiumAccountService.refreshInterval))
        )
        defer { service.signOut() }

        await service.refreshIfDue()

        let requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(service.entitlement, entitlement)
        XCTAssertEqual(service.signedEntitlement, entitlement.signature)
    }

    @MainActor
    func testPremiumAccountDiscardsARefreshThatFinishesAfterSignOut() async throws {
        // A late answer, a late failure and a late rejection of the old token.
        let answers: [(body: String?, status: Int)] = [
            (nil, 200),
            (#"{"error": "unavailable"}"#, 503),
            (#"{"error": "unauthorized"}"#, 401),
        ]
        for answer in answers {
            let privateKey = P256.Signing.PrivateKey()
            let entitlement = try Self.signedEntitlement(privateKey: privateKey)
            let body = try answer.body ?? Self.entitlementResponse(entitlement)
            let recorder = PremiumAccountHTTPRecorder(
                responses: ["/v1/entitlements/current": body],
                statusCodes: ["/v1/entitlements/current": answer.status]
            )
            let gate = PremiumAccountRequestGate()
            let suiteName = "PremiumLateRefresh-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            let service = try makeSignedInPremiumAccount(
                cached: entitlement,
                lastRefresh: Self.date(0),
                privateKey: privateKey,
                recorder: recorder,
                clock: PremiumAccountTestClock(Self.date(PremiumAccountService.refreshInterval)),
                gate: gate,
                suiteName: suiteName
            )

            let refresh = Task { await service.refreshIfDue() }
            for _ in 0..<200 {
                if await gate.isWaiting { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let reachedServer = await gate.isWaiting
            XCTAssertTrue(reachedServer, "HTTP \(answer.status)")
            service.signOut()
            // Signed in again with a new token before the old answer arrives.
            Self.storeAccountToken("new-account-token", service: suiteName)
            await gate.open()
            await refresh.value

            XCTAssertNil(service.entitlement, "HTTP \(answer.status)")
            XCTAssertNil(service.errorMessage, "HTTP \(answer.status)")
            XCTAssertNil(defaults.data(forKey: "premium.account.cachedEntitlement"), "HTTP \(answer.status)")
            XCTAssertNil(defaults.object(forKey: "premium.account.lastRefresh"), "HTTP \(answer.status)")
            XCTAssertEqual(Self.accountToken(service: suiteName), "new-account-token", "HTTP \(answer.status)")
            service.signOut()
        }
    }

    @MainActor
    func testPremiumAccountKeepsALinkedEntitlementOverAnOlderRefreshAnswer() async throws {
        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/entitlements/current": #"{"entitlement": null}"#,
            "/v1/entitlements/polar/device/attach": try Self.entitlementResponse(entitlement),
        ])
        let gate = PremiumAccountRequestGate()
        let service = try makeSignedInPremiumAccount(
            cached: nil,
            lastRefresh: Self.date(0),
            privateKey: privateKey,
            recorder: recorder,
            clock: PremiumAccountTestClock(Self.date(60)),
            gate: gate
        )
        defer { service.signOut() }

        // The refresh sent before the license was linked answers last.
        let refresh = Task { await service.refreshIfNeeded() }
        for _ in 0..<200 {
            if await gate.isWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await service.linkCommercialLicense(CommercialLicenseLinkProof(key: "polar-license", activationId: "polar-activation"))
        XCTAssertEqual(service.entitlement, entitlement)
        await gate.open()
        await refresh.value

        XCTAssertEqual(service.entitlement, entitlement)
        XCTAssertNil(service.errorMessage)
    }

    @MainActor
    func testPremiumAccountPublishesWhenTheEntitlementExpires() async throws {
        let suiteName = "PremiumEntitlementExpiry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(
            privateKey: privateKey,
            expiresAt: Date().addingTimeInterval(0.3)
        )
        defaults.set(try Self.entitlementEncoder.encode(entitlement), forKey: "premium.account.cachedEntitlement")
        let service = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )
        var changes = 0
        let observation = service.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        XCTAssertTrue(service.hasPremiumEntitlement)

        for _ in 0..<200 where changes == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(changes, 1)
        XCTAssertFalse(service.hasPremiumEntitlement)
    }

    @MainActor
    private func makeSignedInPremiumAccount(
        cached entitlement: CrossDevicePremiumEntitlement?,
        lastRefresh: Date,
        privateKey: P256.Signing.PrivateKey,
        recorder: PremiumAccountHTTPRecorder,
        clock: PremiumAccountTestClock,
        triggers: PremiumAccountTestTriggers? = nil,
        gate: PremiumAccountRequestGate? = nil,
        suiteName: String = "PremiumDailyRefresh-\(UUID().uuidString)"
    ) throws -> PremiumAccountService {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        if let entitlement {
            defaults.set(try Self.entitlementEncoder.encode(entitlement), forKey: "premium.account.cachedEntitlement")
        }
        defaults.set(lastRefresh, forKey: "premium.account.lastRefresh")
        // Requests need a stored account token; signing out removes it.
        Self.storeAccountToken("account-token", service: suiteName)

        return PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in
                // The gate holds only the refresh.
                if request.url?.path == "/v1/entitlements/current" { await gate?.wait() }
                return try await recorder.execute(request)
            },
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: triggers != nil,
            now: { clock.date },
            dailyRefreshTriggers: { triggers?.stream() ?? AsyncStream { $0.finish() } }
        )
    }

    private static func storeAccountToken(_ token: String, service: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "access-token",
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
    }

    private static func accountToken(service: String) -> String? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "access-token",
            kSecReturnData as String: true,
        ] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func entitlementResponse(_ entitlement: CrossDevicePremiumEntitlement) throws -> String {
        let object = try JSONSerialization.jsonObject(with: entitlementEncoder.encode(entitlement))
        let data = try JSONSerialization.data(withJSONObject: ["entitlement": object])
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    @MainActor
    func testPremiumAccountLinksCommercialLicenseAfterSignIn() async throws {
        let suiteName = "PremiumCommercialLink-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        let entitlementObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Self.entitlementEncoder.encode(entitlement)
            ) as? [String: Any]
        )
        let attachResponse = try JSONSerialization.data(
            withJSONObject: ["entitlement": entitlementObject]
        )
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/auth/apple/web/start": """
            {
              "authorizationURL": "https://appleid.apple.com/auth/authorize?state=server-state",
              "state": "server-state",
              "expiresAt": "2099-07-19T12:10:00.000Z"
            }
            """,
            "/v1/auth/apple/web/exchange": """
            {"accessToken": "account-token", "entitlement": null}
            """,
            "/v1/entitlements/current": """
            {"entitlement": null}
            """,
            "/v1/entitlements/polar/device/attach": try XCTUnwrap(
                String(data: attachResponse, encoding: .utf8)
            ),
        ])
        let authenticator = PremiumAppleWebAuthenticator(
            callbackURL: try XCTUnwrap(URL(
                string: "typewhisper://premium-auth/callback?state=server-state&code=exchange-code"
            ))
        )
        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            appleWebAuthenticator: authenticator,
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        defer { service.signOut() }

        await service.signInWithApple(commercialLicenseProof: nil)
        XCTAssertTrue(service.isSignedIn)
        XCTAssertFalse(service.hasPremiumEntitlement)

        await service.linkCommercialLicense(
            CommercialLicenseLinkProof(
                key: "polar-license",
                activationId: "polar-activation"
            )
        )

        XCTAssertEqual(service.entitlement, entitlement)
        XCTAssertTrue(service.hasPremiumEntitlement)
        XCTAssertNil(service.errorMessage)
        let requests = await recorder.recordedRequests()
        XCTAssertEqual(
            requests.compactMap(\.url?.path),
            [
                "/v1/auth/apple/web/start",
                "/v1/auth/apple/web/exchange",
                "/v1/entitlements/current",
                "/v1/entitlements/polar/device/attach",
            ]
        )
    }

    @MainActor
    func testAuthorizationFailureClearsSignedEntitlementButTransientFailureDoesNot() throws {
        let suiteName = "PremiumEntitlementAuthorization-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        defaults.set(
            try Self.entitlementEncoder.encode(entitlement),
            forKey: "premium.account.cachedEntitlement"
        )

        let service = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )

        service.clearAuthorizationForHTTPStatus(503)
        XCTAssertTrue(service.isSignedIn)
        XCTAssertEqual(service.entitlement, entitlement)

        service.clearAuthorizationForHTTPStatus(401)
        XCTAssertFalse(service.isSignedIn)
        XCTAssertNil(service.entitlement)
        XCTAssertNil(defaults.data(forKey: "premium.account.cachedEntitlement"))
    }

    @MainActor
    func testPremiumAccountUsesAppleWebAuthWithStatePKCEAndAttachesExistingPolarActivation() async throws {
        let suiteName = "PremiumAppleWebAuth-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/auth/apple/web/start": """
            {
              "authorizationURL": "https://appleid.apple.com/auth/authorize?state=server-state",
              "state": "server-state",
              "expiresAt": "2099-07-19T12:10:00.000Z"
            }
            """,
            "/v1/auth/apple/web/exchange": """
            {"accessToken": "account-token", "entitlement": null}
            """,
            "/v1/entitlements/polar/device/attach": """
            {"entitlement": null}
            """,
            "/v1/entitlements/polar/device/current": """
            {"ok": true, "released": false}
            """,
        ])
        let authenticator = PremiumAppleWebAuthenticator(
            callbackURL: try XCTUnwrap(URL(
                string: "typewhisper://premium-auth/callback?state=server-state&code=exchange-code"
            ))
        )
        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            appleWebAuthenticator: authenticator,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        defer { service.signOut() }

        await service.signInWithApple(
            commercialLicenseProof: CommercialLicenseLinkProof(
                key: "polar-license",
                activationId: "polar-activation"
            )
        )

        XCTAssertTrue(service.isSignedIn)
        XCTAssertNil(service.errorMessage)
        XCTAssertEqual(
            authenticator.authorizationURLs.map(\.host),
            ["appleid.apple.com"]
        )
        let requests = await recorder.recordedRequests()
        XCTAssertEqual(
            requests.compactMap(\.url?.path),
            [
                "/v1/auth/apple/web/start",
                "/v1/auth/apple/web/exchange",
                "/v1/entitlements/polar/device/attach",
            ]
        )

        let startRequest = try XCTUnwrap(
            requests.first { $0.url?.path == "/v1/auth/apple/web/start" }
        )
        let exchangeRequest = try XCTUnwrap(
            requests.first { $0.url?.path == "/v1/auth/apple/web/exchange" }
        )
        let attachRequest = try XCTUnwrap(
            requests.first {
                $0.url?.path == "/v1/entitlements/polar/device/attach"
            }
        )

        let startBody = try XCTUnwrap(startRequest.httpBody)
        let startJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: startBody) as? [String: String]
        )
        XCTAssertEqual(startJSON["nonceHash"]?.count, 64)
        XCTAssertTrue(startJSON["nonceHash"]?.allSatisfy(\.isHexDigit) == true)

        let exchangeBody = try XCTUnwrap(exchangeRequest.httpBody)
        let exchangeJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: exchangeBody) as? [String: String]
        )
        XCTAssertEqual(exchangeJSON["state"], "server-state")
        XCTAssertEqual(exchangeJSON["code"], "exchange-code")
        let verifier = try XCTUnwrap(exchangeJSON["codeVerifier"])
        let expectedChallenge = Data(SHA256.hash(data: Data(verifier.utf8)))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(startJSON["codeChallenge"], expectedChallenge)
        XCTAssertEqual(
            attachRequest.value(forHTTPHeaderField: "Authorization"),
            "Bearer account-token"
        )
        XCTAssertEqual(
            attachRequest.value(
                forHTTPHeaderField: "X-TypeWhisper-Entitlement-Version"
            ),
            "2"
        )
        let attachBody = try XCTUnwrap(attachRequest.httpBody)
        let attachJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: attachBody)
                as? [String: String]
        )
        XCTAssertEqual(attachJSON["licenseKey"], "polar-license")
        XCTAssertEqual(attachJSON["activationId"], "polar-activation")

        await service.signOutFromAccount()
        XCTAssertFalse(service.isSignedIn)
        let finalRequests = await recorder.recordedRequests()
        XCTAssertEqual(
            finalRequests.last?.url?.path,
            "/v1/entitlements/polar/device/current"
        )
        XCTAssertEqual(finalRequests.last?.httpMethod, "DELETE")
    }

    @MainActor
    func testPremiumAccountRollsBackSessionWhenPolarAttachmentFails() async throws {
        let suiteName = "PremiumAppleWebAuthAttachFailure-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = PremiumAccountHTTPRecorder(
            responses: [
                "/v1/auth/apple/web/start": """
                {
                  "authorizationURL": "https://appleid.apple.com/auth/authorize?state=server-state",
                  "state": "server-state",
                  "expiresAt": "2099-07-19T12:10:00.000Z"
                }
                """,
                "/v1/auth/apple/web/exchange": """
                {"accessToken": "account-token", "entitlement": null}
                """,
                "/v1/entitlements/polar/device/attach": """
                {"error": "Polar activation could not be attached."}
                """,
            ],
            statusCodes: [
                "/v1/entitlements/polar/device/attach": 503,
            ]
        )
        let authenticator = PremiumAppleWebAuthenticator(
            callbackURL: try XCTUnwrap(URL(
                string: "typewhisper://premium-auth/callback?state=server-state&code=exchange-code"
            ))
        )
        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            appleWebAuthenticator: authenticator,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        defer { service.signOut() }

        await service.signInWithApple(
            commercialLicenseProof: CommercialLicenseLinkProof(
                key: "polar-license",
                activationId: "polar-activation"
            )
        )

        XCTAssertFalse(service.isSignedIn)
        XCTAssertNil(service.entitlement)
        XCTAssertEqual(
            service.errorMessage,
            "Polar activation could not be attached."
        )
        let requests = await recorder.recordedRequests()
        XCTAssertEqual(
            requests.compactMap(\.url?.path),
            [
                "/v1/auth/apple/web/start",
                "/v1/auth/apple/web/exchange",
                "/v1/entitlements/polar/device/attach",
            ]
        )
    }

    @MainActor
    func testPremiumAccountKeepsAppleCancellationSilent() async throws {
        let suiteName = "PremiumAppleWebAuthCancel-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/auth/apple/web/start": """
            {
              "authorizationURL": "https://appleid.apple.com/auth/authorize?state=server-state",
              "state": "server-state",
              "expiresAt": "2099-07-19T12:10:00.000Z"
            }
            """,
        ])
        let authenticator = PremiumAppleWebAuthenticator(
            callbackURL: try XCTUnwrap(URL(
                string: "typewhisper://premium-auth/callback?state=server-state&error=user_cancelled_authorize"
            ))
        )
        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            appleWebAuthenticator: authenticator,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )

        await service.signInWithApple(commercialLicenseProof: nil)

        XCTAssertFalse(service.isSignedIn)
        XCTAssertNil(service.errorMessage)
        let requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.count, 1)
    }

    @MainActor
    func testPremiumAccountRejectsMismatchedAppleCallbackState() async throws {
        let suiteName = "PremiumAppleWebAuthStateMismatch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/auth/apple/web/start": """
            {
              "authorizationURL": "https://appleid.apple.com/auth/authorize?state=server-state",
              "state": "server-state",
              "expiresAt": "2099-07-19T12:10:00.000Z"
            }
            """,
        ])
        let authenticator = PremiumAppleWebAuthenticator(
            callbackURL: try XCTUnwrap(URL(
                string: "typewhisper://premium-auth/callback?state=wrong-state&code=exchange-code"
            ))
        )
        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            appleWebAuthenticator: authenticator,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )

        await service.signInWithApple(commercialLicenseProof: nil)

        XCTAssertFalse(service.isSignedIn)
        XCTAssertNotNil(service.errorMessage)
        let requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.compactMap(\.url?.path), ["/v1/auth/apple/web/start"])
    }

    @MainActor
    func testPremiumAccountRejectsExpiredAppleWebStart() async throws {
        let suiteName = "PremiumAppleWebAuthExpired-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recorder = PremiumAccountHTTPRecorder(responses: [
            "/v1/auth/apple/web/start": """
            {
              "authorizationURL": "https://appleid.apple.com/auth/authorize?state=server-state",
              "state": "server-state",
              "expiresAt": "2020-07-19T12:10:00.000Z"
            }
            """,
        ])
        let authenticator = PremiumAppleWebAuthenticator(
            callbackURL: try XCTUnwrap(URL(
                string: "typewhisper://premium-auth/callback?state=server-state&code=exchange-code"
            ))
        )
        let service = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://app.typewhisper.com"),
            requestExecutor: { request in try await recorder.execute(request) },
            appleWebAuthenticator: authenticator,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )

        await service.signInWithApple(commercialLicenseProof: nil)

        XCTAssertFalse(service.isSignedIn)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertTrue(authenticator.authorizationURLs.isEmpty)
        let requests = await recorder.recordedRequests()
        XCTAssertEqual(requests.compactMap(\.url?.path), ["/v1/auth/apple/web/start"])
    }

    @MainActor
    func testAutomaticSyncStateSurvivesModeToggle() async throws {
        let suiteName = "PremiumSyncModeState-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let expectedState = CloudFolderSyncState(
            deviceId: "mac-existing",
            knownLocalItemIDs: ["dictionary:term:typewhisper"],
            exportedItemVersions: ["dictionary:term:typewhisper": "v1"],
            appliedOperationIDs: ["remote-operation"],
            lastSyncAt: Self.date(20)
        )
        defaults.set(
            try Self.stateEncoder.encode(expectedState),
            forKey: "premiumSync.iCloudState"
        )
        defaults.set(PremiumSyncMode.off.rawValue, forKey: "premiumSync.mode")

        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        let store = InMemoryUserDataSyncStore()
        let controller = CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: store,
            defaults: defaults
        )
        defer { controller.deactivate() }

        await controller.setMode(.automaticICloud)

        let persistedData = try XCTUnwrap(defaults.data(forKey: "premiumSync.iCloudState"))
        XCTAssertEqual(try Self.stateDecoder.decode(CloudFolderSyncState.self, from: persistedData), expectedState)
    }

    @MainActor
    func testAutomaticSyncMirrorsThroughBridgeBeforeAndAfterEngine() async throws {
        let suiteName = "PremiumSyncBridge-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncBridge")
        defer { TestSupport.remove(folder) }

        let privateKey = P256.Signing.PrivateKey()
        let entitlement = try Self.signedEntitlement(privateKey: privateKey)
        defaults.set(
            try Self.entitlementEncoder.encode(entitlement),
            forKey: "premium.account.cachedEntitlement"
        )
        defaults.set(PremiumSyncMode.off.rawValue, forKey: "premiumSync.mode")

        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            UserDataSyncDictionaryEntry(
                entryType: .term,
                original: "bridge-test",
                replacement: "Bridge Test",
                caseSensitive: false,
                isEnabled: true,
                source: .manual,
                ctcMinSimilarity: nil,
                createdAt: Self.date(10),
                updatedAt: Self.date(10)
            ),
        ])
        let bridge = RecordingPremiumICloudBridge(localFolderURL: folder)
        let controller = CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: store,
            defaults: defaults,
            automaticICloudBridge: bridge,
            automaticICloudAvailable: true
        )
        defer { controller.deactivate() }

        await controller.setMode(.automaticICloud)

        XCTAssertEqual(bridge.synchronizeCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: CloudFolderSyncEngine.packageURL(for: folder).path
        ))
        XCTAssertNil(controller.errorMessage)
    }

    @MainActor
    func testAutomaticSyncCompletesAndReportsFullICloudStorage() async throws {
        let suiteName = "PremiumSyncICloudFull-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncICloudFull")
        defer { TestSupport.remove(folder) }
        let bridge = RecordingPremiumICloudBridge(localFolderURL: folder)
        bridge.report = PremiumICloudBridgeReport(iCloudStorageFull: true)
        let controller = try Self.makeAutomaticSyncController(
            suiteName: suiteName,
            defaults: defaults,
            folder: folder,
            store: InMemoryUserDataSyncStore(dictionaryEntries: [
                Self.dictionaryEntry(original: "Full", updatedAt: Self.date(10)),
            ]),
            bridge: bridge
        )
        defer { controller.deactivate() }
        try await XCTUnwrap(controller.initialSyncTask).value

        // The pass completed; only the upload waits for space in iCloud.
        XCTAssertEqual(bridge.synchronizeCount, 2)
        XCTAssertNotNil(controller.lastSyncDate)
        XCTAssertEqual(controller.deviceCount, 1)
        XCTAssertEqual(
            controller.errorMessage,
            PremiumICloudBridgeError.iCloudStorageFull.localizedDescription
        )

        bridge.report = PremiumICloudBridgeReport()
        await controller.syncIfNeeded()

        XCTAssertNil(controller.errorMessage)
    }

    @MainActor
    func testFullICloudReportDoesNotReturnAfterThePrivateFolderWasDeleted() async throws {
        let suiteName = "PremiumSyncICloudFullDelete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncICloudFullDelete")
        defer { TestSupport.remove(folder) }
        let bridge = RecordingPremiumICloudBridge(localFolderURL: folder)
        let controller = try Self.makeAutomaticSyncController(
            suiteName: suiteName,
            defaults: defaults,
            folder: folder,
            store: InMemoryUserDataSyncStore(),
            bridge: bridge
        )
        defer { controller.deactivate() }
        try await XCTUnwrap(controller.initialSyncTask).value
        // Nothing changed, so the next check only mirrors and compares.
        let checkedOnly = await controller.syncIfNeeded()
        XCTAssertFalse(checkedOnly)

        // The idle check waits for the helper while the user deletes the sync folder.
        let gate = RemovalGate()
        bridge.synchronizeGate = gate
        bridge.report = PremiumICloudBridgeReport(iCloudStorageFull: true)
        let passesBefore = bridge.synchronizeCount
        let check = Task { await controller.syncIfNeeded() }
        var yields = 0
        while bridge.synchronizeCount == passesBefore, yields < 10_000 {
            await Task.yield()
            yields += 1
        }
        XCTAssertGreaterThan(bridge.synchronizeCount, passesBefore)
        bridge.synchronizeGate = nil
        await controller.deletePrivateSyncFolder()
        await gate.open()
        _ = await check.value

        XCTAssertEqual(controller.mode, .off)
        XCTAssertNil(controller.errorMessage)
    }

    @MainActor
    func testSwitchingTheSyncLocationClearsTheDevicesOfThePreviousOne() async throws {
        let suiteName = "PremiumSyncSwitchDevices-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloudFolder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncSwitchCloud")
        let mirror = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncSwitchMirror")
        defer {
            TestSupport.remove(cloudFolder)
            TestSupport.remove(mirror)
        }
        defaults.set(
            try cloudFolder.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ),
            forKey: "cloudFolderSync.folderBookmark"
        )
        let bridge = RecordingPremiumICloudBridge(localFolderURL: mirror)
        bridge.synchronizeError = .iCloudFolderNotReady
        let controller = try Self.makeAutomaticSyncController(
            suiteName: suiteName,
            defaults: defaults,
            folder: mirror,
            store: InMemoryUserDataSyncStore(),
            mode: .cloudFolder,
            bridge: bridge
        )
        defer { controller.deactivate() }
        try await XCTUnwrap(controller.initialSyncTask).value
        XCTAssertEqual(controller.deviceCount, 1)

        await controller.setMode(.automaticICloud)

        // The first automatic sync failed, so no device has been read from iCloud yet.
        XCTAssertEqual(controller.mode, .automaticICloud)
        XCTAssertEqual(controller.deviceCount, 0)
        XCTAssertTrue(controller.devices.isEmpty)
        XCTAssertEqual(
            controller.errorMessage,
            PremiumICloudBridgeError.iCloudFolderNotReady.localizedDescription
        )
    }

    func testDeviceRemovalRemovesTheRecordsOfOneInstallationOnly() throws {
        let package = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncDeviceRemoval")
        defer { TestSupport.remove(package) }
        try Self.writeDeviceRecord("phone-new", origin: "phone-origin", in: package)
        try Self.writeDeviceRecord("phone-old", origin: " phone-origin ", in: package)
        try Self.writeDeviceRecord("ipad", origin: "ipad-origin", in: package)
        try Self.writeDeviceRecord("mac", origin: nil, in: package)

        try PremiumSyncDeviceRemoval.removeRecords(of: "phone-new", inPackages: [package])
        XCTAssertEqual(try Self.deviceRecordNames(in: package), ["ipad.json", "mac.json"])

        try PremiumSyncDeviceRemoval.removeRecords(of: "mac", inPackages: [package])
        XCTAssertEqual(try Self.deviceRecordNames(in: package), ["ipad.json"])

        XCTAssertThrowsError(try PremiumSyncDeviceRemoval.removeRecords(of: "../ipad", inPackages: [package]))
        // An unreadable or missing record fails instead of reporting a removal.
        XCTAssertThrowsError(try PremiumSyncDeviceRemoval.removeRecords(of: "unknown", inPackages: [package])) {
            XCTAssertEqual($0 as? PremiumSyncDeviceRemoval.Failure, .recordUnreadable)
        }
        XCTAssertEqual(try Self.deviceRecordNames(in: package), ["ipad.json"])
    }

    func testDeviceRemovalUsesTheInstallationFromEitherSide() throws {
        let mirror = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncDeviceRemovalMirror")
        let cloud = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncDeviceRemovalCloud")
        defer {
            TestSupport.remove(mirror)
            TestSupport.remove(cloud)
        }
        // The record is only in the mirror; iCloud has an older record of the same installation.
        try Self.writeDeviceRecord("phone-new", origin: "phone-origin", in: mirror)
        try Self.writeDeviceRecord("phone-old", origin: "phone-origin", in: cloud)
        try Self.writeDeviceRecord("mac", origin: "mac-origin", in: cloud)

        try PremiumSyncDeviceRemoval.removeRecords(of: "phone-new", inPackages: [mirror, cloud])

        XCTAssertEqual(try Self.deviceRecordNames(in: mirror), [])
        XCTAssertEqual(try Self.deviceRecordNames(in: cloud), ["mac.json"])
    }

    func testDeviceRemovalPreparesICloudFoldersWithoutAListing() throws {
        let root = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncDeviceRemovalICloud")
        defer {
            Self.unlockTree(root)
            TestSupport.remove(root)
        }
        let package = root.appendingPathComponent("typewhisper-sync", isDirectory: true)
        try Self.writeDeviceRecord("phone", origin: "phone-origin", in: package)
        try Self.writeDeviceRecord("mac", origin: "mac-origin", in: package)
        try Self.lock([package.appendingPathComponent("devices", isDirectory: true), package, root])

        try PremiumSyncDeviceRemoval.removeRecords(
            of: "phone",
            inPackages: [package],
            access: LockedFolderAccess().access()
        )

        XCTAssertEqual(try Self.deviceRecordNames(in: package), ["mac.json"])
    }

    private static func writeDeviceRecord(_ deviceID: String, origin: String?, in package: URL) throws {
        let devices = package.appendingPathComponent("devices", isDirectory: true)
        try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
        var record: [String: Any] = ["deviceId": deviceID, "platform": "iOS", "appVersion": "1.2"]
        if let origin { record["historyOriginDeviceID"] = origin }
        try JSONSerialization.data(withJSONObject: record)
            .write(to: devices.appendingPathComponent("\(deviceID).json"))
    }

    private static func deviceRecordNames(in package: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(
            atPath: package.appendingPathComponent("devices", isDirectory: true).path
        ))
    }

    @MainActor
    func testAutomaticSyncRemovesOtherDevicesThroughTheBridge() async throws {
        let suiteName = "PremiumSyncRemoveDevice-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncRemoveDevice")
        defer { TestSupport.remove(folder) }

        let privateKey = P256.Signing.PrivateKey()
        defaults.set(
            try Self.entitlementEncoder.encode(Self.signedEntitlement(privateKey: privateKey)),
            forKey: "premium.account.cachedEntitlement"
        )
        defaults.set(PremiumSyncMode.off.rawValue, forKey: "premiumSync.mode")
        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )
        let bridge = RecordingPremiumICloudBridge(localFolderURL: folder)
        let controller = CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: InMemoryUserDataSyncStore(),
            defaults: defaults,
            automaticICloudBridge: bridge,
            automaticICloudAvailable: true
        )
        defer { controller.deactivate() }
        await controller.setMode(.automaticICloud)

        let phone = CloudFolderSyncDeviceRecord(
            deviceId: "phone",
            historyOriginDeviceID: "phone-origin",
            platform: "iOS",
            appVersion: "1.2",
            updatedAt: Self.date(20),
            name: "iPhone"
        )
        let devicesURL = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("devices", isDirectory: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(phone).write(to: devicesURL.appendingPathComponent("phone.json"))
        await controller.syncNow()

        let mac = try XCTUnwrap(controller.devices.first { $0.platform == "macOS" })
        XCTAssertTrue(controller.isCurrentDevice(mac))
        XCTAssertFalse(controller.isCurrentDevice(phone))

        await controller.removeDevice(mac)
        XCTAssertEqual(bridge.removedDeviceIDs, [])

        await controller.removeDevice(phone)
        XCTAssertEqual(bridge.removedDeviceIDs, ["phone"])
        XCTAssertNil(controller.errorMessage)
        XCTAssertFalse(controller.isSyncing)

        // A sync requested while a removal runs is not lost.
        let gate = RemovalGate()
        bridge.removalGate = gate
        let synchronizationsBefore = bridge.synchronizeCount
        let removal = Task { await controller.removeDevice(phone) }
        while bridge.removedDeviceIDs.count < 2 { await Task.yield() }
        await controller.syncNow()
        XCTAssertEqual(bridge.synchronizeCount, synchronizationsBefore)
        await gate.open()
        await removal.value
        for _ in 0..<200 where bridge.synchronizeCount == synchronizationsBefore {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(bridge.synchronizeCount, synchronizationsBefore)
    }

    @MainActor
    func testLaunchSyncsOnceAndIdlePollsOnlySyncAfterChanges() async throws {
        let suiteName = "PremiumSyncIdlePoll-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncIdlePoll")
        defer { TestSupport.remove(folder) }

        let privateKey = P256.Signing.PrivateKey()
        defaults.set(
            try Self.entitlementEncoder.encode(Self.signedEntitlement(privateKey: privateKey)),
            forKey: "premium.account.cachedEntitlement"
        )
        defaults.set(PremiumSyncMode.automaticICloud.rawValue, forKey: "premiumSync.mode")
        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Launch", updatedAt: Self.date(10)),
        ])
        let bridge = RecordingPremiumICloudBridge(localFolderURL: folder)
        let controller = CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: store,
            defaults: defaults,
            automaticICloudBridge: bridge,
            automaticICloudAvailable: true
        )
        defer { controller.deactivate() }

        // The controller's launch sync, then the app delegate's launch and activation hooks.
        let initialSync = try XCTUnwrap(controller.initialSyncTask)
        await initialSync.value
        await controller.syncIfNeeded()
        await controller.handleApplicationDidBecomeActive()

        XCTAssertEqual(store.snapshotCount, 1)
        XCTAssertEqual(bridge.synchronizeCount, 4)
        XCTAssertNil(controller.errorMessage)

        // Idle polls only mirror and list the package.
        await controller.automaticPollTick()
        await controller.automaticPollTick()
        XCTAssertEqual(bridge.synchronizeCount, 6)
        XCTAssertEqual(store.snapshotCount, 1)

        // Another Mac's operation reaches the package and the next poll imports it.
        let remoteStore = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Remote", updatedAt: Self.date(20)),
        ])
        var remoteState = CloudFolderSyncState(deviceId: "mac-remote")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: remoteStore,
            state: &remoteState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(200)
        )
        await controller.automaticPollTick()
        XCTAssertEqual(store.dictionaryEntries.map(\.original).sorted(), ["Launch", "Remote"])
        XCTAssertEqual(store.snapshotCount, 3)

        // The unchanged package is not synced again.
        await controller.automaticPollTick()
        XCTAssertEqual(store.snapshotCount, 3)

        // A local edit is synced by the next check even though the package is unchanged.
        store.notifyLocalChange()
        await controller.syncIfNeeded()
        XCTAssertEqual(store.snapshotCount, 4)
    }

    @MainActor
    func testChosenFolderIsCheckedRegularlyUntilItIsRemoved() async throws {
        let suiteName = "PremiumSyncFolderPoll-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncFolderPoll")
        defer { TestSupport.remove(folder) }
        defaults.set(
            try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil),
            forKey: "cloudFolderSync.folderBookmark"
        )
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Launch", updatedAt: Self.date(10)),
        ])
        let controller = try Self.makeAutomaticSyncController(
            suiteName: suiteName, defaults: defaults, folder: folder, store: store, mode: .off,
            automaticPollInterval: .milliseconds(50)
        )
        defer { controller.deactivate() }
        await controller.setMode(.cloudFolder)
        XCTAssertEqual(store.snapshotCount, 1)

        // An unchanged folder is only listed.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(store.snapshotCount, 1)

        // Nothing but the regular check can find what another device wrote.
        var remoteState = CloudFolderSyncState(deviceId: "phone-remote")
        func addOnOtherDevice(_ original: String, at seconds: TimeInterval) async throws {
            _ = try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: InMemoryUserDataSyncStore(dictionaryEntries: [
                    Self.dictionaryEntry(original: original, updatedAt: Self.date(seconds)),
                ]),
                state: &remoteState,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(200 + seconds)
            )
        }
        try await addOnOtherDevice("Remote", at: 20)
        for _ in 0..<100 where store.dictionaryEntries.count < 2 || controller.isSyncing {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(store.dictionaryEntries.map(\.original).sorted(), ["Launch", "Remote"])
        XCTAssertNil(controller.errorMessage)

        controller.clearFolder()
        let snapshotCount = store.snapshotCount
        try await addOnOtherDevice("Later", at: 30)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(controller.mode, .off)
        XCTAssertEqual(store.snapshotCount, snapshotCount)
        XCTAssertFalse(store.dictionaryEntries.contains { $0.original == "Later" })
    }

    @MainActor
    func testIdlePollRetriesPackageAfterTransientReadFailure() async throws {
        let suiteName = "PremiumSyncTransientRead-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncTransientRead")
        defer { TestSupport.remove(folder) }
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Launch", updatedAt: Self.date(10)),
        ])
        let controller = try Self.makeAutomaticSyncController(
            suiteName: suiteName,
            defaults: defaults,
            folder: folder,
            store: store
        )
        defer { controller.deactivate() }
        try await XCTUnwrap(controller.initialSyncTask).value

        let remoteStore = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Remote", updatedAt: Self.date(20)),
        ])
        var remoteState = CloudFolderSyncState(deviceId: "mac-remote")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: remoteStore,
            state: &remoteState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(200)
        )
        let remoteFiles = try FileManager.default.contentsOfDirectory(
            at: CloudFolderSyncEngine.packageURL(for: folder)
                .appendingPathComponent("ops/mac-remote", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertFalse(remoteFiles.isEmpty)
        func setPermissions(_ permissions: Int) throws {
            for file in remoteFiles {
                try FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: permissions)],
                    ofItemAtPath: file.path
                )
            }
        }
        defer { try? setPermissions(0o600) }

        // The remote operation is not readable yet, so the poll cannot import it.
        try setPermissions(0)
        await controller.automaticPollTick()
        XCTAssertEqual(store.dictionaryEntries.map(\.original), ["Launch"])

        // Restoring access keeps size and modification date, so only a retry imports it.
        try setPermissions(0o600)
        await controller.automaticPollTick()
        XCTAssertEqual(store.dictionaryEntries.map(\.original).sorted(), ["Launch", "Remote"])
    }

    @MainActor
    func testIdlePollRunsRequestedLegacyDictionaryRepublish() async throws {
        let suiteName = "PremiumSyncLegacyRepublish-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncLegacyRepublish")
        defer { TestSupport.remove(folder) }
        let itemID = UserDataSyncIdentity.dictionaryItemID(
            entryType: UserDataSyncDictionaryEntryType.term,
            original: "TypeWhisper"
        )
        try Self.writeLegacyOperation(
            CloudFolderSyncOperation.upsertDictionary(
                Self.dictionaryEntry(
                    original: "TypeWhisper",
                    updatedAt: Self.date(20),
                    ctcMinSimilarityFieldPresent: false
                ),
                itemID: itemID,
                deviceId: "legacy-ios",
                operationId: "legacy"
            ),
            to: folder
        )
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(
                original: "TypeWhisper",
                updatedAt: Self.date(10),
                ctcMinSimilarity: 0.8
            ),
        ])
        let controller = try Self.makeAutomaticSyncController(
            suiteName: suiteName,
            defaults: defaults,
            folder: folder,
            store: store
        )
        defer { controller.deactivate() }
        func exportedVersion() throws -> String? {
            let data = try XCTUnwrap(defaults.data(forKey: "premiumSync.iCloudState"))
            return try Self.stateDecoder.decode(CloudFolderSyncState.self, from: data)
                .exportedItemVersions[itemID]
        }

        // The launch sync applies the legacy operation and asks for a republish.
        try await XCTUnwrap(controller.initialSyncTask).value
        XCTAssertEqual(store.dictionaryEntries.first?.ctcMinSimilarity, 0.8)
        XCTAssertNil(try exportedVersion())

        // The package is unchanged, but the next poll still publishes the explicit field.
        await controller.automaticPollTick()
        XCTAssertNotNil(try exportedVersion())
    }

    @MainActor
    func testIdlePollRefreshesRewrittenDeviceRecords() async throws {
        let suiteName = "PremiumSyncDeviceRefresh-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncDeviceRefresh")
        defer { TestSupport.remove(folder) }
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Launch", updatedAt: Self.date(10)),
        ])
        let controller = try Self.makeAutomaticSyncController(
            suiteName: suiteName,
            defaults: defaults,
            folder: folder,
            store: store
        )
        defer { controller.deactivate() }
        try await XCTUnwrap(controller.initialSyncTask).value

        var remoteState = CloudFolderSyncState(deviceId: "mac-remote")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: InMemoryUserDataSyncStore(),
            state: &remoteState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(200)
        )
        await controller.automaticPollTick()
        XCTAssertTrue(controller.devices.contains { $0.deviceId == "mac-remote" })
        let snapshotCount = store.snapshotCount

        // The other Mac rewrites its device file in place without publishing an operation.
        try Self.entitlementEncoder.encode(CloudFolderSyncDeviceRecord(
            deviceId: "mac-remote",
            platform: "macOS",
            appVersion: "1.7.0",
            updatedAt: Self.date(300),
            name: "Renamed Mac"
        )).write(to: CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("devices/mac-remote.json"))
        await controller.automaticPollTick()

        XCTAssertEqual(store.snapshotCount, snapshotCount)
        XCTAssertEqual(
            controller.devices.first { $0.deviceId == "mac-remote" }?.name,
            "Renamed Mac"
        )
    }

    @MainActor
    func testNoICloudBuildHidesAutomaticModeWithoutOverwritingStoredChoice() async throws {
        let suiteName = "PremiumSyncNoICloud-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(PremiumSyncMode.automaticICloud.rawValue, forKey: "premiumSync.mode")

        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        let controller = CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: InMemoryUserDataSyncStore(),
            defaults: defaults,
            automaticICloudAvailable: false
        )
        defer { controller.deactivate() }

        XCTAssertEqual(controller.availableModes, [.off, .cloudFolder])
        XCTAssertEqual(controller.mode, .off)
        XCTAssertEqual(defaults.string(forKey: "premiumSync.mode"), PremiumSyncMode.automaticICloud.rawValue)

        await controller.setMode(.automaticICloud)

        XCTAssertEqual(controller.mode, .off)
        XCTAssertEqual(defaults.string(forKey: "premiumSync.mode"), PremiumSyncMode.automaticICloud.rawValue)
    }

    @MainActor
    func testDeletingPrivateFolderStopsSyncBeforeRemovingPackage() async throws {
        let suiteName = "PremiumSyncDelete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "PremiumSyncDelete")
        defer { TestSupport.remove(folder) }

        let bookmark = try folder.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(bookmark, forKey: "cloudFolderSync.folderBookmark")
        defaults.set(PremiumSyncMode.cloudFolder.rawValue, forKey: "premiumSync.mode")
        let packageURL = CloudFolderSyncEngine.packageURL(for: folder)
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)

        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        let store = InMemoryUserDataSyncStore()
        let controller = CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: store,
            defaults: defaults
        )
        defer { controller.deactivate() }
        controller.errorMessage = "The last sync failed."

        await controller.deletePrivateSyncFolder()
        store.notifyLocalChange()
        await Task.yield()

        XCTAssertEqual(controller.mode, .off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: packageURL.path))
        // The earlier error no longer applies, so the deletion result is shown and announced.
        XCTAssertNil(controller.errorMessage)
        XCTAssertNotNil(controller.statusMessage)
    }

    func testICloudBridgeMirrorCopiesBothDirectionsAndKeepsNewestContent() throws {
        let localRoot = try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeLocal")
        let remoteRoot = try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeRemote")
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }

        let localPackage = localRoot.appendingPathComponent("typewhisper-sync", isDirectory: true)
        let remotePackage = remoteRoot.appendingPathComponent("typewhisper-sync", isDirectory: true)
        let localOnly = localPackage.appendingPathComponent("ops/mac/local.json")
        let remoteOnly = remotePackage.appendingPathComponent("ops/ios/remote.json")
        let localManifest = localPackage.appendingPathComponent("manifest.json")
        let remoteManifest = remotePackage.appendingPathComponent("manifest.json")

        for file in [localOnly, remoteOnly, localManifest, remoteManifest] {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }
        try Data("local-operation".utf8).write(to: localOnly)
        try Data("remote-operation".utf8).write(to: remoteOnly)
        try Data("old-local".utf8).write(to: localManifest)
        try Data("new-remote".utf8).write(to: remoteManifest)
        try FileManager.default.setAttributes(
            [.modificationDate: Self.date(10)],
            ofItemAtPath: localManifest.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Self.date(20)],
            ofItemAtPath: remoteManifest.path
        )

        try PremiumICloudBridgeFileMirror.synchronize(
            localRoot: localRoot,
            remoteRoot: remoteRoot
        )

        XCTAssertEqual(try Data(contentsOf: remotePackage.appendingPathComponent("ops/mac/local.json")), Data("local-operation".utf8))
        XCTAssertEqual(try Data(contentsOf: localPackage.appendingPathComponent("ops/ios/remote.json")), Data("remote-operation".utf8))
        XCTAssertEqual(try Data(contentsOf: localManifest), Data("new-remote".utf8))
        XCTAssertEqual(try Data(contentsOf: remoteManifest), Data("new-remote".utf8))

        try Data("newest-local".utf8).write(to: localManifest)
        try FileManager.default.setAttributes(
            [.modificationDate: Self.date(30)],
            ofItemAtPath: localManifest.path
        )
        try PremiumICloudBridgeFileMirror.synchronize(
            localRoot: localRoot,
            remoteRoot: remoteRoot
        )

        XCTAssertEqual(try Data(contentsOf: remoteManifest), Data("newest-local".utf8))
    }

    func testICloudBridgeComparesMetadataBeforeReadingFiles() throws {
        let localRoot = try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeMetadataLocal")
        let remoteRoot = try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeMetadataRemote")
        let localFile = localRoot.appendingPathComponent("typewhisper-sync/ops/mac/operation.json")
        let remoteFile = remoteRoot.appendingPathComponent("typewhisper-sync/ops/mac/operation.json")
        defer {
            for file in [localFile, remoteFile] {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o600)],
                    ofItemAtPath: file.path
                )
            }
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }

        try FileManager.default.createDirectory(
            at: localFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("operation-v1".utf8).write(to: localFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Self.date(10)],
            ofItemAtPath: localFile.path
        )
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        XCTAssertEqual(try Data(contentsOf: remoteFile), Data("operation-v1".utf8))

        // Unreadable copies prove that an already mirrored pair is not read again.
        for file in [localFile, remoteFile] {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0)],
                ofItemAtPath: file.path
            )
        }
        XCTAssertNoThrow(
            try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        )
        for file in [localFile, remoteFile] {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: file.path
            )
        }

        // Equal sizes with a newer source fall back to comparing and copying the contents.
        try Data("operation-v2".utf8).write(to: localFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Self.date(20)],
            ofItemAtPath: localFile.path
        )
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        XCTAssertEqual(try Data(contentsOf: remoteFile), Data("operation-v2".utf8))
        XCTAssertEqual(try Data(contentsOf: localFile), Data("operation-v2".utf8))
    }

    func testICloudBridgeComparesContentsOfRewrittenMetadata() throws {
        let localRoot = try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeRewrittenLocal")
        let remoteRoot = try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeRewrittenRemote")
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }

        // Manifest and device files are rewritten in place, so equal size and date do not
        // prove equal contents.
        for relativePath in ["typewhisper-sync/manifest.json", "typewhisper-sync/devices/mac.json"] {
            let localFile = localRoot.appendingPathComponent(relativePath)
            let remoteFile = remoteRoot.appendingPathComponent(relativePath)
            for (file, contents) in [(localFile, "metadata-a"), (remoteFile, "metadata-b")] {
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(contents.utf8).write(to: file)
                try FileManager.default.setAttributes(
                    [.modificationDate: Self.date(10)],
                    ofItemAtPath: file.path
                )
            }
        }

        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        for relativePath in ["typewhisper-sync/manifest.json", "typewhisper-sync/devices/mac.json"] {
            XCTAssertEqual(
                try Data(contentsOf: localRoot.appendingPathComponent(relativePath)),
                try Data(contentsOf: remoteRoot.appendingPathComponent(relativePath)),
                relativePath
            )
        }
    }

    func testICloudBridgeFirstSyncWithoutBaseOnlyMergesAndRecordsBase() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("ops/mac/local.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("ops/ios/remote.json", in: remoteRoot, seconds: 10)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: PremiumICloudBridgeFileMirror.mirrorStateURL(localRoot: localRoot).path
        ))

        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        for root in [localRoot, remoteRoot] {
            XCTAssertTrue(Self.bridgeFileExists("ops/mac/local.json", in: root))
            XCTAssertTrue(Self.bridgeFileExists("ops/ios/remote.json", in: root))
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: PremiumICloudBridgeFileMirror.mirrorStateURL(localRoot: localRoot).path
        ))
        // The hidden state file stays out of both packages.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: remoteRoot.appendingPathComponent(PremiumICloudBridgeConstants.mirrorStateFileName).path
        ))
        XCTAssertFalse(Self.bridgeFileExists(PremiumICloudBridgeConstants.mirrorStateFileName, in: remoteRoot))
    }

    func testICloudBridgePropagatesRemoteDeletionToLocalMirror() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("ops/ios/expired.json", in: remoteRoot, seconds: 10)
        try Self.writeBridgeFile("devices/iphone.json", in: remoteRoot, seconds: 10)
        try Self.writeBridgeFile("manifest.json", in: remoteRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        XCTAssertTrue(Self.bridgeFileExists("ops/ios/expired.json", in: localRoot))

        for path in ["ops/ios/expired.json", "devices/iphone.json"] {
            try FileManager.default.removeItem(at: Self.bridgeFileURL(path, in: remoteRoot))
        }
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        for root in [localRoot, remoteRoot] {
            XCTAssertFalse(Self.bridgeFileExists("ops/ios/expired.json", in: root))
            XCTAssertFalse(Self.bridgeFileExists("devices/iphone.json", in: root))
            XCTAssertTrue(Self.bridgeFileExists("manifest.json", in: root))
        }
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        XCTAssertFalse(Self.bridgeFileExists("devices/iphone.json", in: remoteRoot))
    }

    func testICloudBridgePropagatesLocalDeletionToICloud() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("devices/iphone.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("ops/mac/expired.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        XCTAssertTrue(Self.bridgeFileExists("devices/iphone.json", in: remoteRoot))

        for path in ["devices/iphone.json", "ops/mac/expired.json"] {
            try FileManager.default.removeItem(at: Self.bridgeFileURL(path, in: localRoot))
        }
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        for root in [localRoot, remoteRoot] {
            XCTAssertFalse(Self.bridgeFileExists("devices/iphone.json", in: root))
            XCTAssertFalse(Self.bridgeFileExists("ops/mac/expired.json", in: root))
            XCTAssertTrue(Self.bridgeFileExists("manifest.json", in: root))
        }
    }

    func testICloudBridgeRestoresFilesRewrittenAfterTheirDeletionOnTheOtherSide() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("devices/iphone.json", in: localRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        // Deleted remotely, rewritten locally.
        try FileManager.default.removeItem(at: Self.bridgeFileURL("manifest.json", in: remoteRoot))
        try Self.writeBridgeFile("manifest.json", in: localRoot, contents: "local-v2", seconds: 20)
        // Deleted locally, rewritten remotely.
        try FileManager.default.removeItem(at: Self.bridgeFileURL("devices/iphone.json", in: localRoot))
        try Self.writeBridgeFile("devices/iphone.json", in: remoteRoot, contents: "remote-v2", seconds: 20)

        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        for root in [localRoot, remoteRoot] {
            XCTAssertEqual(
                try Data(contentsOf: Self.bridgeFileURL("manifest.json", in: root)),
                Data("local-v2".utf8)
            )
            XCTAssertEqual(
                try Data(contentsOf: Self.bridgeFileURL("devices/iphone.json", in: root)),
                Data("remote-v2".utf8)
            )
        }
    }

    func testICloudBridgeDeletedRemotePackageRemovesOnlyMirroredLocalFiles() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: remoteRoot, seconds: 10)
        try Self.writeBridgeFile("ops/ios/operation.json", in: remoteRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        XCTAssertTrue(Self.bridgeFileExists("ops/ios/operation.json", in: localRoot))

        try FileManager.default.removeItem(
            at: remoteRoot.appendingPathComponent("typewhisper-sync", isDirectory: true)
        )
        try Self.writeBridgeFile("ops/mac/new.json", in: localRoot, seconds: 20)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        for root in [localRoot, remoteRoot] {
            XCTAssertFalse(Self.bridgeFileExists("manifest.json", in: root))
            XCTAssertFalse(Self.bridgeFileExists("ops/ios/operation.json", in: root))
            XCTAssertTrue(Self.bridgeFileExists("ops/mac/new.json", in: root))
        }
        // The emptied ops/ios directory is not recreated as an empty skeleton in iCloud.
        XCTAssertFalse(Self.bridgeFileExists("ops/ios", in: remoteRoot))
    }

    func testICloudBridgeResetLocalMirrorDoesNotEmptyICloud() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: remoteRoot, seconds: 10)
        try Self.writeBridgeFile("ops/ios/operation.json", in: remoteRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        // Erasing all data removes the local package; other devices' data must survive.
        try FileManager.default.removeItem(
            at: localRoot.appendingPathComponent("typewhisper-sync", isDirectory: true)
        )
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        for root in [localRoot, remoteRoot] {
            XCTAssertTrue(Self.bridgeFileExists("manifest.json", in: root))
            XCTAssertTrue(Self.bridgeFileExists("ops/ios/operation.json", in: root))
        }
    }

    func testICloudBridgeCopiesNewFilesOnBothSidesAfterBaseIsRecorded() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        try Self.writeBridgeFile("ops/mac/new.json", in: localRoot, seconds: 20)
        try Self.writeBridgeFile("ops/ios/new.json", in: remoteRoot, seconds: 20)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        for root in [localRoot, remoteRoot] {
            XCTAssertTrue(Self.bridgeFileExists("manifest.json", in: root))
            XCTAssertTrue(Self.bridgeFileExists("ops/mac/new.json", in: root))
            XCTAssertTrue(Self.bridgeFileExists("ops/ios/new.json", in: root))
        }
    }

    func testICloudBridgeNamesTheCauseOfFileErrors() throws {
        func error(_ domain: String, _ code: Int, underlying: NSError? = nil) -> NSError {
            NSError(domain: domain, code: code, userInfo: underlying.map { [NSUnderlyingErrorKey: $0] } ?? [:])
        }
        let posix = { (code: Int32) in error(NSPOSIXErrorDomain, Int(code)) }
        let classify = PremiumICloudBridgeError.classify

        // Creating the package in a container folder iCloud Drive has not fetched yet.
        let datalessFolder = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
            NSFilePathErrorKey: "/Users/me/Library/Mobile Documents/iCloud~com~typewhisper~sync/Documents/typewhisper-sync",
            NSUnderlyingErrorKey: posix(EDEADLK),
        ])
        XCTAssertEqual(classify(datalessFolder), .iCloudFolderNotReady)
        XCTAssertEqual(classify(POSIXError(.EDEADLK)), .iCloudFolderNotReady)
        XCTAssertEqual(classify(error(NSCocoaErrorDomain, NSUbiquitousFileUbiquityServerNotAvailable)), .iCloudFolderNotReady)
        XCTAssertEqual(classify(error(NSCocoaErrorDomain, NSUbiquitousFileNotUploadedDueToQuotaError)), .iCloudStorageFull)
        XCTAssertEqual(classify(error("NSFileProviderErrorDomain", -1003)), .iCloudStorageFull)
        XCTAssertEqual(classify(error(NSCocoaErrorDomain, NSFileWriteOutOfSpaceError, underlying: posix(EDQUOT))), .iCloudStorageFull)
        XCTAssertEqual(classify(error(NSCocoaErrorDomain, NSFileWriteOutOfSpaceError, underlying: posix(ENOSPC))), .macStorageFull)
        XCTAssertEqual(classify(error(NSCocoaErrorDomain, NSFileWriteOutOfSpaceError)), .macStorageFull)
        XCTAssertEqual(classify(error("NSFileProviderErrorDomain", -1000)), .iCloudUnavailable)
        XCTAssertEqual(classify(PremiumICloudBridgeError.appGroupUnavailable), .appGroupUnavailable)
        XCTAssertEqual(
            classify(PremiumSyncDeviceRemoval.Failure.recordUnreadable),
            .operationFailed(PremiumSyncDeviceRemoval.Failure.recordUnreadable.localizedDescription)
        )

        // Other errors keep their description and gain their codes.
        let unknown = classify(error(NSCocoaErrorDomain, NSFileReadNoPermissionError, underlying: posix(EACCES)))
        guard case let .operationFailed(message) = unknown else {
            return XCTFail("Unexpected cause \(unknown)")
        }
        XCTAssertTrue(message.hasSuffix("(NSCocoaErrorDomain 257, NSPOSIXErrorDomain 13)"), message)
    }

    func testICloudBridgeReplyCarriesTheCauseAndTheReport() {
        let replies = [
            PremiumICloudBridgeReply(),
            PremiumICloudBridgeReply(failure: .iCloudFolderNotReady),
            PremiumICloudBridgeReply(failure: .operationFailed("The disk failed. (NSCocoaErrorDomain 512)")),
            PremiumICloudBridgeReply(report: PremiumICloudBridgeReport(iCloudStorageFull: true)),
        ]
        for reply in replies {
            XCTAssertEqual(PremiumICloudBridgeReply.decoded(from: reply.encoded()), reply)
        }
        XCTAssertEqual(PremiumICloudBridgeReply.decoded(from: Data("not json".utf8)).failure, .serviceUnavailable)
    }

    func testICloudBridgePreparesICloudFoldersBeforeLookingIntoThem() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            Self.unlockTree(remoteRoot)
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("devices/mac.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("ops/mac/1700000010000-op.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("devices/iphone.json", in: remoteRoot, seconds: 20)
        try Self.writeBridgeFile("ops/iphone/1700000020000-op.json", in: remoteRoot, seconds: 20)
        // The iPhone created the package; on this Mac none of its folders has a listing yet.
        let remotePackage = remoteRoot.appendingPathComponent("typewhisper-sync", isDirectory: true)
        let fetchedFolders = [
            remotePackage.appendingPathComponent("ops/iphone", isDirectory: true),
            remotePackage.appendingPathComponent("ops", isDirectory: true),
            remotePackage.appendingPathComponent("devices", isDirectory: true),
            remotePackage,
            remoteRoot,
        ]
        try Self.lock(fetchedFolders)
        let folders = LockedFolderAccess()

        try PremiumICloudBridgeFileMirror.synchronize(
            localRoot: localRoot,
            remoteRoot: remoteRoot,
            remoteAccess: folders.access()
        )

        XCTAssertTrue(folders.prepared.isSuperset(of: fetchedFolders.map(\.standardizedFileURL.path)))
        XCTAssertTrue(Self.bridgeFileExists("devices/mac.json", in: remoteRoot))
        XCTAssertTrue(Self.bridgeFileExists("ops/mac/1700000010000-op.json", in: remoteRoot))
        XCTAssertTrue(Self.bridgeFileExists("devices/iphone.json", in: localRoot))
        XCTAssertTrue(Self.bridgeFileExists("ops/iphone/1700000020000-op.json", in: localRoot))
    }

    func testICloudBridgeKeepsLocalFilesWhenICloudCannotListItsFolder() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            Self.unlockTree(remoteRoot)
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("devices/iphone.json", in: remoteRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        // iCloud Drive cannot provide the container folder's listing, for example while the
        // Mac is offline. The package in it must not count as deleted.
        try Self.lock([remoteRoot])
        XCTAssertThrowsError(try PremiumICloudBridgeFileMirror.synchronize(
            localRoot: localRoot,
            remoteRoot: remoteRoot,
            remoteAccess: LockedFolderAccess().access(unlocks: false)
        ))

        for path in ["manifest.json", "devices/iphone.json"] {
            XCTAssertTrue(Self.bridgeFileExists(path, in: localRoot), path)
        }
    }

    func testICloudBridgeReportsUploadsRefusedBecauseICloudIsFull() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("devices/mac.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("assets/history/history-v1/record/audio.m4a", in: localRoot, seconds: 10)
        let folders = LockedFolderAccess()
        func synchronize(_ uploadStatus: @escaping @Sendable (URL) -> PremiumICloudBridgeUploadStatus) throws -> Bool {
            try PremiumICloudBridgeFileMirror.synchronize(
                localRoot: localRoot,
                remoteRoot: remoteRoot,
                remoteAccess: folders.access(uploadStatus: uploadStatus)
            ).iCloudStorageFull
        }
        // Only the large audio file no longer fits; the small records upload.
        let audioRefused: @Sendable (URL) -> PremiumICloudBridgeUploadStatus = { file in
            file.pathExtension == "m4a"
                ? .waiting(lastError: NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileNotUploadedDueToQuotaError))
                : .uploaded
        }

        XCTAssertTrue(try synchronize(audioRefused))
        XCTAssertTrue(Self.bridgeFileExists("assets/history/history-v1/record/audio.m4a", in: remoteRoot))
        // A later pass copies nothing and still checks the waiting file.
        XCTAssertTrue(try synchronize(audioRefused))
        // An unreadable status keeps the file listed with its known refusal.
        XCTAssertTrue(try synchronize { _ in .unknown })
        XCTAssertTrue(try synchronize(audioRefused))
        // Offline, iCloud also keeps files back, but its storage is not full.
        XCTAssertFalse(try synchronize { _ in
            .waiting(lastError: NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileUbiquityServerNotAvailable))
        })
        // Once uploaded, the file is no longer checked.
        XCTAssertFalse(try synchronize { _ in .uploaded })
        XCTAssertFalse(try synchronize(audioRefused))
    }

    func testICloudBridgeKeepsUncheckedUploadsForTheNextPass() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("devices/mac.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        // Both files wait for an upload; only the manifest is refused for quota.
        let uploads = UploadedFlag()
        let access = LockedFolderAccess().access(uploadStatus: { file in
            if uploads.isUploaded { return .uploaded }
            return file.lastPathComponent == "manifest.json"
                ? .waiting(lastError: NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileNotUploadedDueToQuotaError))
                : .waiting(lastError: nil)
        })
        func synchronize() throws -> Bool {
            try PremiumICloudBridgeFileMirror.synchronize(
                localRoot: localRoot,
                remoteRoot: remoteRoot,
                remoteAccess: access,
                uploadChecksPerPass: 1
            ).iCloudStorageFull
        }

        // One check per pass: the first pass looks at the device record only.
        XCTAssertFalse(try synchronize())
        // The manifest stayed listed although nothing is copied again.
        XCTAssertTrue(try synchronize())
        // A pass that checks only the device record keeps the known refusal.
        XCTAssertTrue(try synchronize())

        uploads.isUploaded = true
        // Checked again, the manifest uploaded; the device record still waits for its check.
        XCTAssertFalse(try synchronize())
        XCTAssertFalse(try synchronize())
    }

    func testICloudBridgeTracksUploadsOfAPassThatFailedLater() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            Self.unlockTree(remoteRoot)
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        let audio = "assets/history/history-v1/record/audio.m4a"
        try Self.writeBridgeFile(audio, in: localRoot, seconds: 10)
        try Self.writeBridgeFile("ops/iphone/1700000010000-op.json", in: remoteRoot, seconds: 10)
        // The audio file is copied into iCloud, then reading the iPhone's folder fails.
        let iPhoneOperations = remoteRoot.appendingPathComponent("typewhisper-sync/ops/iphone", isDirectory: true)
        try Self.lock([iPhoneOperations])
        let folders = LockedFolderAccess()
        XCTAssertThrowsError(try PremiumICloudBridgeFileMirror.synchronize(
            localRoot: localRoot,
            remoteRoot: remoteRoot,
            remoteAccess: folders.access(unlocks: false)
        ))
        XCTAssertTrue(Self.bridgeFileExists(audio, in: remoteRoot))

        // The next pass does not copy the audio file again but still checks its upload.
        Self.unlockTree(remoteRoot)
        let report = try PremiumICloudBridgeFileMirror.synchronize(
            localRoot: localRoot,
            remoteRoot: remoteRoot,
            remoteAccess: folders.access(uploadStatus: { file in
                file.pathExtension == "m4a"
                    ? .waiting(lastError: NSError(domain: NSCocoaErrorDomain, code: NSUbiquitousFileNotUploadedDueToQuotaError))
                    : .uploaded
            })
        )
        XCTAssertTrue(report.iCloudStorageFull)
    }

    func testICloudBridgeDeletesAPackageWhoseFoldersHaveNoListingYet() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            Self.unlockTree(remoteRoot)
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("devices/iphone.json", in: remoteRoot, seconds: 10)
        try Self.writeBridgeFile("ops/iphone/1700000010000-op.json", in: remoteRoot, seconds: 10)
        let remotePackage = remoteRoot.appendingPathComponent("typewhisper-sync", isDirectory: true)
        try Self.lock([
            remotePackage.appendingPathComponent("ops/iphone", isDirectory: true),
            remotePackage.appendingPathComponent("ops", isDirectory: true),
            remotePackage.appendingPathComponent("devices", isDirectory: true),
            remotePackage,
            remoteRoot,
        ])

        try PremiumICloudBridgeFileMirror.deletePackages(
            localRoot: localRoot,
            remoteRoot: remoteRoot,
            remoteAccess: LockedFolderAccess().access()
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: remotePackage.path))
    }

    func testICloudBridgeMirrorCarriesFoldersOfNewerClients() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        try Self.writeBridgeFile("ops/mac-main/1700000010000-op.json", in: localRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        // A newer client adds a folder of its own after the base was recorded: a phone in
        // iCloud, and a Mac in the local mirror.
        let phoneFiles = [
            "newer/v1/devices/ios-phone.json",
            "newer/v1/ops/ios-phone/1700000020000-phone-op.json",
            "newer/v1/ops/ios-phone/nested/deeper/extra.json",
        ]
        let macFiles = [
            "newer/v1/devices/mac-main.json",
            "newer/v1/ops/mac-main/1700000021000-mac-op.json",
        ]
        for path in phoneFiles {
            try Self.writeBridgeFile(path, in: remoteRoot, seconds: 20)
        }
        for path in macFiles {
            try Self.writeBridgeFile(path, in: localRoot, seconds: 21)
        }
        // The second pass compares against a base that includes the new files.
        for _ in 0..<2 {
            try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        }

        for path in phoneFiles + macFiles {
            for root in [localRoot, remoteRoot] {
                XCTAssertEqual(try Data(contentsOf: Self.bridgeFileURL(path, in: root)), Data(path.utf8), path)
            }
        }

        // Pruned operations and rewritten device files follow the phone, as in ops/ and devices/.
        try FileManager.default.removeItem(
            at: Self.bridgeFileURL("newer/v1/ops/ios-phone/nested/deeper/extra.json", in: remoteRoot)
        )
        try Self.writeBridgeFile("newer/v1/devices/ios-phone.json", in: remoteRoot, contents: "phone-v2", seconds: 30)
        for _ in 0..<2 {
            try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        }

        for root in [localRoot, remoteRoot] {
            XCTAssertFalse(Self.bridgeFileExists("newer/v1/ops/ios-phone/nested/deeper/extra.json", in: root))
            XCTAssertEqual(
                try Data(contentsOf: Self.bridgeFileURL("newer/v1/devices/ios-phone.json", in: root)),
                Data("phone-v2".utf8)
            )
            XCTAssertTrue(Self.bridgeFileExists("newer/v1/ops/ios-phone/1700000020000-phone-op.json", in: root))
        }
    }

    func testICloudBridgeDeletesNothingWhenICloudCannotBeListed() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        let unreadable = Self.bridgeFileURL("devices", in: remoteRoot)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o755)],
                ofItemAtPath: unreadable.path
            )
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("ops/ios/operation.json", in: remoteRoot, seconds: 10)
        try Self.writeBridgeFile("devices/iphone.json", in: remoteRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)

        try FileManager.default.removeItem(at: Self.bridgeFileURL("ops/ios/operation.json", in: remoteRoot))
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0)],
            ofItemAtPath: unreadable.path
        )
        XCTAssertThrowsError(
            try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        )
        XCTAssertTrue(Self.bridgeFileExists("ops/ios/operation.json", in: localRoot))
    }

    func testICloudBridgeDeletingPackagesClearsMirrorState() throws {
        let (localRoot, remoteRoot) = try Self.makeBridgeRoots()
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        try Self.writeBridgeFile("manifest.json", in: localRoot, seconds: 10)
        try PremiumICloudBridgeFileMirror.synchronize(localRoot: localRoot, remoteRoot: remoteRoot)
        let stateURL = PremiumICloudBridgeFileMirror.mirrorStateURL(localRoot: localRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))

        try PremiumICloudBridgeFileMirror.deletePackages(localRoot: localRoot, remoteRoot: remoteRoot)

        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    func testICloudBridgeUsesConfiguredContainerIdentifier() {
        XCTAssertEqual(
            PremiumICloudBridgeConstants.containerIdentifier(
                infoDictionary: [
                    PremiumICloudBridgeConstants.containerIdentifierInfoKey:
                        "iCloud.com.typewhisper.sync.dev"
                ]
            ),
            "iCloud.com.typewhisper.sync.dev"
        )
        XCTAssertEqual(
            PremiumICloudBridgeConstants.containerIdentifier(
                infoDictionary: [
                    PremiumICloudBridgeConstants.containerIdentifierInfoKey:
                        "$(ICLOUD_CONTAINER_ID)"
                ]
            ),
            PremiumICloudBridgeConstants.productionContainerIdentifier
        )
        XCTAssertEqual(
            PremiumICloudBridgeConstants.containerIdentifier(
                infoDictionary: nil
            ),
            PremiumICloudBridgeConstants.productionContainerIdentifier
        )
        XCTAssertEqual(
            PremiumICloudBridgeConstants.serviceBundleIdentifier(
                infoDictionary: [
                    PremiumICloudBridgeConstants
                        .serviceBundleIdentifierInfoKey:
                        "com.typewhisper.mac.dev.icloudbridge"
                ]
            ),
            "com.typewhisper.mac.dev.icloudbridge"
        )
        XCTAssertEqual(
            PremiumICloudBridgeConstants.serviceBundleIdentifier(
                infoDictionary: nil
            ),
            PremiumICloudBridgeConstants.productionServiceBundleIdentifier
        )
    }

    func testICloudBridgeSeparatesNonProductionLocalMirror() {
        XCTAssertNil(
            PremiumICloudBridgeConstants.localMirrorNamespace(
                infoDictionary: [
                    PremiumICloudBridgeConstants.containerIdentifierInfoKey:
                        PremiumICloudBridgeConstants.productionContainerIdentifier,
                ]
            )
        )
        XCTAssertEqual(
            PremiumICloudBridgeConstants.localMirrorNamespace(
                infoDictionary: [
                    PremiumICloudBridgeConstants.containerIdentifierInfoKey:
                        "iCloud.com.typewhisper.sync.dev",
                ]
            ),
            "iCloud.com.typewhisper.sync.dev"
        )
        for invalidIdentifier in [".", "..", "nested/container", "nested\\container"] {
            XCTAssertNil(
                PremiumICloudBridgeConstants.localMirrorNamespace(
                    infoDictionary: [
                        PremiumICloudBridgeConstants.containerIdentifierInfoKey:
                            invalidIdentifier,
                    ]
                )
            )
        }
    }

    func testICloudBridgeDeletionRemovesOnlySyncPackages() throws {
        let localRoot = try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeDeleteLocal")
        let remoteRoot = try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeDeleteRemote")
        defer {
            TestSupport.remove(localRoot)
            TestSupport.remove(remoteRoot)
        }
        let unrelated = remoteRoot.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        for root in [localRoot, remoteRoot] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("typewhisper-sync", isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        try PremiumICloudBridgeFileMirror.deletePackages(
            localRoot: localRoot,
            remoteRoot: remoteRoot
        )

        XCTAssertFalse(FileManager.default.fileExists(
            atPath: localRoot.appendingPathComponent("typewhisper-sync").path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: remoteRoot.appendingPathComponent("typewhisper-sync").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    func testCrossPlatformGoldenFixturesDecode() throws {
        let upsert: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-v1")
        XCTAssertEqual(upsert.dictionary?.source, .autoLearned)

        let deletion: CloudFolderSyncOperation = try Self.decodeFixture("delete-snippet-v1")
        XCTAssertEqual(deletion.kind, .delete)
        XCTAssertEqual(deletion.deviceId, "fixture-iphone")

        let device: CloudFolderSyncDeviceRecord = try Self.decodeFixture("device-v1")
        XCTAssertEqual(device.platform, "macOS")
        XCTAssertNil(device.historyOriginDeviceID)

        let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-snippet-legacy-v1")
        XCTAssertEqual(legacy.snippet?.tags, [])

        let ctc: CloudFolderSyncOperation = try Self.decodeFixture(
            "upsert-dictionary-ctc-v1"
        )
        XCTAssertEqual(ctc.dictionary?.ctcMinSimilarity, 0.65)
        XCTAssertEqual(
            ctc.dictionary?.ctcMinSimilarityFieldPresent,
            true
        )

        let unknown: CloudFolderSyncOperation = try Self.decodeFixture("unknown-schema")
        XCTAssertEqual(unknown.schemaVersion, 2)
        XCTAssertTrue(CloudFolderSyncEngine.winningOperations(from: [unknown]).isEmpty)
    }

    @MainActor
    func testDeviceMetadataKeepsTransportAndHistoryOriginIDsSeparate() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeviceIdentity")
        defer { TestSupport.remove(folder) }
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac-transport")

        let result = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            historyOriginDeviceID: "mac-history-origin",
            now: Self.date(20)
        )

        let device = try XCTUnwrap(result.devices.first)
        XCTAssertEqual(device.deviceId, "mac-transport")
        XCTAssertEqual(device.historyOriginDeviceID, "mac-history-origin")
        XCTAssertEqual(device.platform, "macOS")
    }

    func testDeviceCatalogDeduplicatesHistoryIdentityAndSkipsMalformedFiles() throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeviceCatalog")
        defer { TestSupport.remove(folder) }
        let devicesURL = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("devices", isDirectory: true)
        try FileManager.default.createDirectory(at: devicesURL, withIntermediateDirectories: true)
        let older = CloudFolderSyncDeviceRecord(
            deviceId: "transport-old",
            historyOriginDeviceID: "history-device",
            platform: "iOS",
            appVersion: "1",
            updatedAt: Self.date(10),
            name: "Old Name"
        )
        let newer = CloudFolderSyncDeviceRecord(
            deviceId: "transport-new",
            historyOriginDeviceID: "history-device",
            platform: "iOS",
            appVersion: "2",
            updatedAt: Self.date(20),
            name: "Marco's iPhone"
        )
        try Self.entitlementEncoder.encode(older).write(
            to: devicesURL.appendingPathComponent("old.json")
        )
        try Self.entitlementEncoder.encode(newer).write(
            to: devicesURL.appendingPathComponent("new.json")
        )
        try Data("not-json".utf8).write(
            to: devicesURL.appendingPathComponent("broken.json")
        )

        let result = try CloudFolderSyncEngine.readDevices(from: devicesURL)

        XCTAssertEqual(result.devices, [newer])
        XCTAssertEqual(result.diagnostics, [
            .init(kind: .malformedDevice, fileName: "broken.json"),
        ])
    }

    @MainActor
    func testDeterministicItemIDsUseNaturalKeys() {
        XCTAssertEqual(
            UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: " TypeWhisper "),
            UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: "typewhisper")
        )
        XCTAssertEqual(
            UserDataSyncIdentity.snippetItemID(trigger: "Résumé"),
            UserDataSyncIdentity.snippetItemID(trigger: "resume")
        )
        XCTAssertNotEqual(
            UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: "same"),
            UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: "same")
        )
    }

    @MainActor
    func testProviderDetectionFromFolderPath() {
        XCTAssertEqual(
            CloudFolderSyncProvider.detect(folderURL: URL(fileURLWithPath: "/Users/marco/Library/Mobile Documents/com~apple~CloudDocs")),
            .iCloudDrive
        )
        XCTAssertEqual(
            CloudFolderSyncProvider.detect(folderURL: URL(fileURLWithPath: "/Users/marco/OneDrive - Example")),
            .oneDrive
        )
        XCTAssertEqual(
            CloudFolderSyncProvider.detect(folderURL: URL(fileURLWithPath: "/Users/marco/Dropbox/TypeWhisper")),
            .dropbox
        )
        XCTAssertEqual(
            CloudFolderSyncProvider.detect(folderURL: URL(fileURLWithPath: "/Volumes/Sync")),
            .custom
        )
    }

    @MainActor
    func testSnippetPlaceholderCompatibilityKeepsBothDialects() {
        let currentYear = Calendar.current.component(.year, from: Date()).description
        let snippet = Snippet(
            trigger: ";date",
            replacement: "{{DATE:yyyy}}|{date:yyyy}|{year}|{day}"
        )

        let output = snippet.processedReplacement()
        let parts = output.split(separator: "|").map(String.init)

        XCTAssertEqual(parts[0], currentYear)
        XCTAssertEqual(parts[1], currentYear)
        XCTAssertEqual(parts[2], currentYear)
        XCTAssertFalse(output.contains("{{DATE"))
        XCTAssertFalse(output.contains("{date"))
        XCTAssertFalse(output.contains("{day}"))
    }

    @MainActor
    func testUnpaidSyncDoesNotCreateFiles() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncUnpaid")
        defer { TestSupport.remove(folder) }

        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(10))
        ])
        var state = CloudFolderSyncState(deviceId: "mac-a")

        do {
            _ = try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: store,
                state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: false),
                now: Self.date(20)
            )
            XCTFail("Expected unpaid sync to throw")
        } catch CloudFolderSyncError.notEntitled {
            XCTAssertFalse(FileManager.default.fileExists(atPath: CloudFolderSyncEngine.packageURL(for: folder).path))
        }
    }

    @MainActor
    func testExportCollapsesDuplicateNaturalKeysToNewestRecord() {
        let older = Self.snippet(trigger: ";SIG", replacement: "Old", updatedAt: Self.date(10))
        let newer = Self.snippet(trigger: ";sig", replacement: "New", updatedAt: Self.date(20))

        let records = CloudFolderSyncEngine.records(
            from: UserDataSyncSnapshot(snippets: [older, newer])
        )

        let itemID = UserDataSyncIdentity.snippetItemID(trigger: ";sig")
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[itemID]?.snippet?.replacement, "New")
    }

    @MainActor
    func testOperationEncodingPreservesFractionalSeconds() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncFractional")
        defer { TestSupport.remove(folder) }

        let updatedAt = Date(timeIntervalSince1970: 1_700_000_010.456)
        let deviceAStore = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "TypeWhisper", updatedAt: updatedAt)
        ])
        let deviceBStore = InMemoryUserDataSyncStore()
        var deviceAState = CloudFolderSyncState(deviceId: "mac-a")
        var deviceBState = CloudFolderSyncState(deviceId: "mac-b")

        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceAStore,
            state: &deviceAState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        let operationFile = try XCTUnwrap(Self.operationFiles(folder: folder, deviceId: "mac-a").first)
        let operationJSON = try String(contentsOf: operationFile, encoding: .utf8)
        XCTAssertTrue(operationJSON.contains(".456"))

        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceBStore,
            state: &deviceBState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )

        let syncedUpdatedAt = try XCTUnwrap(deviceBStore.dictionaryEntries.first?.updatedAt)
        XCTAssertEqual(syncedUpdatedAt.timeIntervalSince1970, updatedAt.timeIntervalSince1970, accuracy: 0.001)
    }

    @MainActor
    func testMalformedOperationFileIsSkipped() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMalformed")
        defer { TestSupport.remove(folder) }

        let remoteDirectory = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("ops/remote-device", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteDirectory, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: remoteDirectory.appendingPathComponent("bad.json"))

        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac-a")

        let result = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )

        XCTAssertEqual(result.mutationsApplied, 0)
        XCTAssertEqual(result.diagnostics.map(\.kind), [.malformedOperation])
    }

    @MainActor
    func testHistoryComponentFromANewerClientIsIgnoredWithoutDiagnostic() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncNewComponent")
        defer { TestSupport.remove(folder) }

        let remoteDirectory = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("ops/remote-device", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteDirectory, withIntermediateDirectories: true)
        let recordID = UUID().uuidString
        let operation = """
        {"schemaVersion":1,"operationId":"op-1","deviceId":"remote-device","collection":"history",
         "itemId":"history:\(recordID)","kind":"upsert","updatedAt":"2026-09-26T14:02:11Z",
         "historyPayloadVersion":1,"historyGeneration":"g1","historyComponent":"summary",
         "historySummary":{"recordID":"\(recordID)","text":"A summary"}}
        """
        try Data(operation.utf8).write(to: remoteDirectory.appendingPathComponent("summary.json"))

        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac-a")

        let result = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )

        XCTAssertEqual(result.mutationsApplied, 0)
        XCTAssertTrue(result.diagnostics.isEmpty)
    }

    @MainActor
    func testSyncLeavesFoldersOfNewerClientsAloneWithoutDiagnostics() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncNewerFolder")
        defer { TestSupport.remove(folder) }

        // A phone that syncs an ordinary snippet next to a folder of its own.
        let package = CloudFolderSyncEngine.packageURL(for: folder)
        let devicesURL = package.appendingPathComponent("devices", isDirectory: true)
        let phoneOperations = package.appendingPathComponent("ops/ios-phone", isDirectory: true)
        for directory in [devicesURL, phoneOperations] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Self.entitlementEncoder.encode(CloudFolderSyncDeviceRecord(
            deviceId: "ios-phone",
            platform: "iOS",
            appVersion: "1.3.0",
            updatedAt: Self.date(15),
            capabilities: [CloudFolderSyncDeviceRecord.speakerTranscriptCapability]
        )).write(to: devicesURL.appendingPathComponent("ios-phone.json"))
        let snippet = Self.snippet(trigger: ";addr", replacement: "Example Street 1", updatedAt: Self.date(10))
        let snippetOperation = CloudFolderSyncOperation.upsertSnippet(
            snippet,
            itemID: UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger),
            deviceId: "ios-phone"
        )
        try Self.entitlementEncoder.encode(snippetOperation).write(
            to: phoneOperations.appendingPathComponent("1700000010000-\(snippetOperation.operationId).json")
        )

        // A newer client keeps its own versioned folder beside devices/ and ops/.
        let newerURL = package.appendingPathComponent("newer", isDirectory: true)
        let newerV1 = newerURL.appendingPathComponent("v1", isDirectory: true)
        try Self.writeDeviceRecord("ios-phone", origin: "ios-phone-origin", in: newerV1)
        let itemID = UUID().uuidString.lowercased()
        let newerOperationID = UUID().uuidString.lowercased()
        let newerFiles = [
            "ops/ios-phone/1700000012000-\(newerOperationID).json": """
            {"schemaVersion":1,"operationId":"\(newerOperationID)","deviceId":"ios-phone",
             "itemId":"newerItem:\(itemID)","collection":"newerItems",
             "kind":"upsertItem","updatedAt":"2023-11-14T22:13:32.000Z",
             "payload":{"title":"Example","values":["one","two"]}}
            """,
            // Partially downloaded, as a cloud provider can leave a file.
            "ops/ios-phone/1700000013000-\(UUID().uuidString.lowercased()).json": #"{"schemaVersion":1,"operationId":"#,
            "ops/ios-phone/nested/deeper/extra.json": #"{"nested":true}"#,
        ]
        for (path, contents) in newerFiles {
            let file = newerV1.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(contents.utf8).write(to: file)
        }

        // Every file and folder under newer/, with the bytes and modification date of each.
        struct FolderEntry: Equatable {
            let contents: Data?
            let modificationDate: Date?
        }
        func newerEntries() throws -> [String: FolderEntry] {
            var entries: [String: FolderEntry] = [:]
            for path in try FileManager.default.subpathsOfDirectory(atPath: newerURL.path) {
                let url = newerURL.appendingPathComponent(path)
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                entries[path] = FolderEntry(
                    contents: try values.isDirectory == true ? nil : Data(contentsOf: url),
                    modificationDate: values.contentModificationDate
                )
            }
            return entries
        }
        let newerBefore = try newerEntries()
        XCTAssertEqual(newerBefore.values.filter { $0.contents != nil }.count, 4)

        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac-main")
        func syncMac(at seconds: TimeInterval) async throws -> CloudFolderSyncResult {
            try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: store,
                state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(seconds)
            )
        }

        let first = try await syncMac(at: 20)
        XCTAssertEqual(try newerEntries(), newerBefore)
        let second = try await syncMac(at: 30)
        XCTAssertEqual(try newerEntries(), newerBefore)

        XCTAssertEqual(first.diagnostics, [])
        XCTAssertEqual(second.diagnostics, [])
        XCTAssertEqual(first.operationsRead, 1)
        XCTAssertEqual(first.mutationsApplied, 1)
        XCTAssertEqual(second.mutationsApplied, 0)
        XCTAssertEqual(store.snippets.map(\.replacement), ["Example Street 1"])
        XCTAssertEqual(first.devices.map(\.deviceId).sorted(), ["ios-phone", "mac-main"])
        // Files under newer/ are not part of the fingerprint, so changing them never starts a sync.
        let fingerprint = try XCTUnwrap(second.packageFingerprint)
        XCTAssertFalse(fingerprint.files.keys.contains { $0.contains("/typewhisper-sync/newer/") })
    }

    @MainActor
    func testIncompleteSchemaEnvelopeIsDiagnosedAsMalformed() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncFutureSchema")
        defer { TestSupport.remove(folder) }

        let remoteDirectory = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("ops/remote-device", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteDirectory, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":2}"#.utf8)
            .write(to: remoteDirectory.appendingPathComponent("future.json"))

        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac-a")

        let result = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )

        XCTAssertEqual(result.diagnostics.map(\.kind), [.malformedOperation])
    }

    func testMissingOperationsDirectoryThrowsInsteadOfReportingEmptySync() throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMissingOperations")
        defer { TestSupport.remove(folder) }

        XCTAssertThrowsError(
            try CloudFolderSyncEngine.readOperations(
                from: folder.appendingPathComponent("missing", isDirectory: true)
            )
        )
    }

    func testUnreadableDeviceDirectoryProducesDiagnostic() throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncUnreadableDevice")
        defer { TestSupport.remove(folder) }
        let deviceDirectory = folder.appendingPathComponent("remote-device", isDirectory: true)
        try FileManager.default.createDirectory(at: deviceDirectory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0)],
            ofItemAtPath: deviceDirectory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o700)],
                ofItemAtPath: deviceDirectory.path
            )
        }

        let result = try CloudFolderSyncEngine.readOperations(from: folder)

        XCTAssertEqual(
            result.diagnostics,
            [.init(kind: .unreadableFile, fileName: "remote-device")]
        )
    }

    @MainActor
    func testConcurrentLocalEditRemainsPendingForNextSync() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncConcurrentEdit")
        defer { TestSupport.remove(folder) }

        let original = Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(10))
        let edited = Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(30))
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [original])
        let editDuringFileIO: @Sendable () async -> Void = {
            await MainActor.run {
                store.dictionaryEntries = [edited]
            }
        }
        var state = CloudFolderSyncState(deviceId: "mac-a")

        let firstResult = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20),
            afterFileIO: editDuringFileIO
        )
        let secondResult = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(40)
        )

        XCTAssertEqual(firstResult.operationsWritten, 1)
        XCTAssertEqual(secondResult.operationsWritten, 1)
        XCTAssertEqual(
            state.exportedItemVersions[
                UserDataSyncIdentity.dictionaryItemID(
                    entryType: UserDataSyncDictionaryEntryType.term,
                    original: "TypeWhisper"
                )
            ],
            CloudFolderSyncEngine.records(from: store.snapshot()).values.first?.version
        )
    }

    @MainActor
    func testConcurrentLocalChangesRemainPendingWhenRemoteChangesAreApplied() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncConcurrentMerge")
        defer { TestSupport.remove(folder) }

        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Edited", updatedAt: Self.date(10)),
            Self.dictionaryEntry(original: "Deleted", updatedAt: Self.date(10)),
        ])
        var state = CloudFolderSyncState(deviceId: "mac-a")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        let remoteStore = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Remote", updatedAt: Self.date(30)),
        ])
        var remoteState = CloudFolderSyncState(deviceId: "mac-b")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: remoteStore,
            state: &remoteState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(40)
        )

        // Unrelated local edits land while the remote entry is being read.
        let editDuringFileIO: @Sendable () async -> Void = {
            await MainActor.run {
                store.dictionaryEntries = [
                    Self.dictionaryEntry(original: "Edited", updatedAt: Self.date(50)),
                ]
            }
        }
        let merged = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(60),
            afterFileIO: editDuringFileIO
        )
        let followUp = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(70)
        )

        XCTAssertEqual(merged.mutationsApplied, 1)
        XCTAssertEqual(store.dictionaryEntries.map(\.original).sorted(), ["Edited", "Remote"])
        XCTAssertEqual(followUp.operationsWritten, 2)
        let published = try CloudFolderSyncEngine.readOperations(
            from: CloudFolderSyncEngine.packageURL(for: folder)
                .appendingPathComponent("ops", isDirectory: true)
        ).operations.filter { $0.deviceId == "mac-a" }
        XCTAssertTrue(published.contains {
            $0.kind == .upsert && $0.dictionary?.updatedAt == Self.date(50)
        })
        XCTAssertTrue(published.contains {
            $0.kind == .delete && $0.itemId == UserDataSyncIdentity.dictionaryItemID(
                entryType: UserDataSyncDictionaryEntryType.term,
                original: "Deleted"
            )
        })
    }

    // MARK: - Interrupted passes

    /// A Mac on which the app is launched and quit. Only the sync state the app saved reaches
    /// the next launch.
    @MainActor
    private final class RelaunchedMac {
        let folder: URL
        let store: InMemoryUserDataSyncStore
        private let suiteName = "CloudFolderSyncRelaunch-\(UUID().uuidString)"
        private let defaults: UserDefaults

        init(folder: URL, store: InMemoryUserDataSyncStore) throws {
            self.folder = folder
            self.store = store
            defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        }

        func removeDefaults() {
            defaults.removePersistentDomain(forName: suiteName)
        }

        /// Launches the app, waits for the pass it starts with and quits it again.
        func syncOnce() async throws -> String? {
            let controller = try CloudFolderSyncTests.makeAutomaticSyncController(
                suiteName: suiteName, defaults: defaults, folder: folder, store: store
            )
            defer { controller.deactivate() }
            await controller.initialSyncTask?.value
            return controller.errorMessage
        }

        /// The pass writes this Mac's changes and then fails to read the folder.
        func syncOnceWithoutReading() async throws {
            let devices = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("devices")
            try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
            func setPermissions(_ permissions: Int) throws {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: devices.path)
            }
            try setPermissions(0o300)
            defer { try? setPermissions(0o755) }
            let errorMessage = try await syncOnce()
            XCTAssertNotNil(errorMessage, "The pass must not complete")
        }
    }

    /// A device that syncs through the engine and always completes its passes.
    @MainActor
    private final class PeerDevice {
        let store = InMemoryUserDataSyncStore()
        private let folder: URL
        private var state = CloudFolderSyncState(deviceId: "peer")

        init(folder: URL) {
            self.folder = folder
        }

        func sync() async throws {
            var state = state
            _ = try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: store,
                state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true)
            )
            self.state = state
        }
    }

    /// Recent, so no operation in these tests is old enough to be removed.
    private static func minutesAgo(_ minutes: Double) -> Date {
        Date().addingTimeInterval(-minutes * 60)
    }

    private static func publishedOperations(in folder: URL) throws -> [CloudFolderSyncOperation] {
        try CloudFolderSyncEngine.readOperations(
            from: CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops", isDirectory: true)
        ).operations
    }

    @MainActor
    func testEntriesDeletedAfterAnInterruptedPassStayDeleted() async throws {
        for peerSawTheEntries in [false, true] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncInterruptedDelete")
            defer { TestSupport.remove(folder) }
            let keep = Self.dictionaryEntry(original: "Keep", updatedAt: Self.minutesAgo(20))
            let store = InMemoryUserDataSyncStore(dictionaryEntries: [keep])
            let mac = try RelaunchedMac(folder: folder, store: store)
            defer { mac.removeDefaults() }
            let peer = PeerDevice(folder: folder)
            let firstError = try await mac.syncOnce()
            XCTAssertNil(firstError)

            store.dictionaryEntries.append(Self.dictionaryEntry(original: "Gone", updatedAt: Self.minutesAgo(10)))
            store.snippets = [Self.snippet(trigger: ";gone", replacement: "Gone", updatedAt: Self.minutesAgo(10))]
            try await mac.syncOnceWithoutReading()
            if peerSawTheEntries {
                try await peer.sync()
                XCTAssertEqual(peer.store.dictionaryEntries.map(\.original).sorted(), ["Gone", "Keep"])
                XCTAssertEqual(peer.store.snippets.map(\.trigger), [";gone"])
            }

            store.dictionaryEntries = [keep]
            store.snippets = []
            let error = try await mac.syncOnce()
            try await peer.sync()

            let context = "peer saw the entries: \(peerSawTheEntries)"
            XCTAssertNil(error, context)
            XCTAssertEqual(store.dictionaryEntries.map(\.original), ["Keep"], context)
            XCTAssertEqual(store.snippets.map(\.trigger), [], context)
            XCTAssertEqual(peer.store.dictionaryEntries.map(\.original), ["Keep"], context)
            XCTAssertEqual(peer.store.snippets.map(\.trigger), [], context)
        }
    }

    @MainActor
    func testRepeatedlyInterruptedFirstPassWritesEachChangeOnce() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncInterruptedFirst")
        defer { TestSupport.remove(folder) }
        let store = InMemoryUserDataSyncStore(
            dictionaryEntries: [Self.dictionaryEntry(original: "Term", updatedAt: Self.minutesAgo(20))],
            snippets: [Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.minutesAgo(20))],
            historyRecords: [Self.historyRecord(
                recordID: UUID(), finalText: "Hello", contentUpdatedAt: Self.minutesAgo(20),
                inboxState: "none", inboxUpdatedAt: Self.minutesAgo(20)
            )],
            deletedHistoryRecords: [.init(recordID: UUID(), deletedAt: Self.minutesAgo(20))]
        )
        let mac = try RelaunchedMac(folder: folder, store: store)
        defer { mac.removeDefaults() }

        for pass in 1...3 {
            try await mac.syncOnceWithoutReading()
            XCTAssertEqual(try Self.publishedOperations(in: folder).count, 5, "pass \(pass)")
        }
        let error = try await mac.syncOnce()

        XCTAssertNil(error)
        let operations = try Self.publishedOperations(in: folder)
        XCTAssertEqual(operations.count, 5)
        XCTAssertEqual(Set(operations.map(\.deviceId)).count, 1)
    }

    @MainActor
    func testPassInterruptedWhileWritingLosesNothing() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncInterruptedWrite")
        defer { TestSupport.remove(folder) }
        let gone = Self.dictionaryEntry(original: "Gone", updatedAt: Self.minutesAgo(20))
        let keep = Self.dictionaryEntry(original: "Keep", updatedAt: Self.minutesAgo(20))
        let zebra = Self.dictionaryEntry(original: "Zebra", updatedAt: Self.minutesAgo(20))
        let store = InMemoryUserDataSyncStore(
            dictionaryEntries: [gone, keep, zebra],
            snippets: [Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.minutesAgo(20))],
            historyRecords: [Self.historyRecord(
                recordID: UUID(), finalText: "Hello", contentUpdatedAt: Self.minutesAgo(20),
                inboxState: "none", inboxUpdatedAt: Self.minutesAgo(20)
            )]
        )
        let mac = try RelaunchedMac(folder: folder, store: store)
        defer { mac.removeDefaults() }
        try await mac.syncOnceWithoutReading()
        // The app was quit after the first two of its files.
        let operations = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops")
        let device = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: operations.path).first)
        let written = try Self.publishedOperations(in: folder)
            .filter { ["Gone", "Keep"].contains($0.dictionary?.original) }.map(\.operationId)
        XCTAssertEqual(written.count, 2)
        for file in Self.operationFiles(folder: folder, deviceId: device)
        where !written.contains(where: file.lastPathComponent.contains) {
            try FileManager.default.removeItem(at: file)
        }

        store.dictionaryEntries = [keep, zebra]
        let error = try await mac.syncOnce()
        let peer = PeerDevice(folder: folder)
        try await peer.sync()

        XCTAssertNil(error)
        XCTAssertEqual(store.dictionaryEntries.map(\.original), ["Keep", "Zebra"])
        XCTAssertEqual(peer.store.dictionaryEntries.map(\.original).sorted(), ["Keep", "Zebra"])
        XCTAssertEqual(peer.store.snippets.map(\.trigger), [";sig"])
        XCTAssertEqual(peer.store.historyRecords.map(\.content.finalText), ["Hello"])
        // Three terms, one deletion, one snippet, the text and the inbox state of the record.
        XCTAssertEqual(try Self.publishedOperations(in: folder).count, 7)
    }

    @MainActor
    func testInterruptedPassesKeepOneDeviceID() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncInterruptedDevice")
        defer { TestSupport.remove(folder) }
        // Without anything to write, only the device itself shows up in the folder.
        let mac = try RelaunchedMac(folder: folder, store: InMemoryUserDataSyncStore())
        defer { mac.removeDefaults() }

        for _ in 1...3 { try await mac.syncOnceWithoutReading() }
        let error = try await mac.syncOnce()

        XCTAssertNil(error)
        let devices = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("devices")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: devices.path).count, 1)
    }

    /// An entry dated ahead of the clock waits for its date, also when it was published by a
    /// pass that did not complete.
    @MainActor
    func testFutureDatedEntryOfAnInterruptedPassIsWrittenOnce() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncInterruptedFuture")
        defer { TestSupport.remove(folder) }
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Later", updatedAt: Self.minutesAgo(-60)),
        ])
        let mac = try RelaunchedMac(folder: folder, store: store)
        defer { mac.removeDefaults() }

        try await mac.syncOnceWithoutReading()
        for _ in 1...2 {
            let error = try await mac.syncOnce()
            XCTAssertNil(error)
        }

        XCTAssertEqual(try Self.publishedOperations(in: folder).count, 1)
        XCTAssertEqual(store.dictionaryEntries.map(\.original), ["Later"])
        XCTAssertEqual(store.appliedMutations, [])
    }

    /// The files of an interrupted pass tell what it published. While one of them cannot be read,
    /// a deletion could be missed, so the sync waits.
    @MainActor
    func testUnreadableFileOfAnInterruptedPassStopsTheSync() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncInterruptedUnreadable")
        defer { TestSupport.remove(folder) }
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Gone", updatedAt: Self.minutesAgo(20)),
        ])
        let mac = try RelaunchedMac(folder: folder, store: store)
        defer { mac.removeDefaults() }
        try await mac.syncOnceWithoutReading()
        let operations = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops")
        let device = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: operations.path).first)
        let file = try XCTUnwrap(Self.operationFiles(folder: folder, deviceId: device).first)
        func setPermissions(_ permissions: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
        }

        store.dictionaryEntries = []
        try setPermissions(0o000)
        let firstError = try await mac.syncOnce()
        try setPermissions(0o644)
        XCTAssertNotNil(firstError)
        XCTAssertEqual(try Self.publishedOperations(in: folder).map(\.kind), [.upsert])

        let error = try await mac.syncOnce()
        let peer = PeerDevice(folder: folder)
        try await peer.sync()
        XCTAssertNil(error)
        XCTAssertEqual(store.dictionaryEntries, [])
        XCTAssertEqual(peer.store.dictionaryEntries, [])
        XCTAssertEqual(try Self.publishedOperations(in: folder).count, 2)
    }

    func testStateSavedByEarlierVersionsStillDecodes() throws {
        let saved = Data("""
        {"deviceId":"mac","knownLocalItemIDs":["snippet:a"],"exportedItemVersions":{"snippet:a":"1"},
        "appliedOperationIDs":["one"],"lastSyncAt":0,"historyGeneration":"history-v1"}
        """.utf8)

        let state = try JSONDecoder().decode(CloudFolderSyncState.self, from: saved)

        XCTAssertEqual(state, CloudFolderSyncState(
            deviceId: "mac", knownLocalItemIDs: ["snippet:a"], exportedItemVersions: ["snippet:a": "1"],
            appliedOperationIDs: ["one"], lastSyncAt: Date(timeIntervalSinceReferenceDate: 0)
        ))
    }

    @MainActor
    func testKnownEntryDeletedBeforeInterruptedPassesIsDeletedOnce() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncInterruptedKnownDelete")
        defer { TestSupport.remove(folder) }
        let keep = Self.dictionaryEntry(original: "Keep", updatedAt: Self.minutesAgo(20))
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            keep, Self.dictionaryEntry(original: "Gone", updatedAt: Self.minutesAgo(20)),
        ])
        let mac = try RelaunchedMac(folder: folder, store: store)
        defer { mac.removeDefaults() }
        let peer = PeerDevice(folder: folder)
        _ = try await mac.syncOnce()
        try await peer.sync()

        store.dictionaryEntries = [keep]
        try await mac.syncOnceWithoutReading()
        try await mac.syncOnceWithoutReading()
        _ = try await mac.syncOnce()
        try await peer.sync()

        XCTAssertEqual(store.dictionaryEntries.map(\.original), ["Keep"])
        XCTAssertEqual(peer.store.dictionaryEntries.map(\.original), ["Keep"])
        XCTAssertEqual(try Self.publishedOperations(in: folder).filter { $0.kind == .delete }.count, 1)
    }

    @MainActor
    func testDictionaryEntriesDeletedTogetherStayDeletedOnEveryDevice() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncBatchDelete")
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncBatchDeleteStore")
        defer {
            TestSupport.remove(folder)
            TestSupport.remove(appSupportDirectory)
        }
        let suiteName = "CloudFolderSyncBatchDelete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "Keep")
        for index in 0..<20 {
            service.addEntry(type: .term, original: "Gone\(index)")
        }
        let viewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        let store = TypeWhisperUserDataSyncStore(
            dictionaryService: service,
            snippetService: SnippetService(appSupportDirectory: appSupportDirectory),
            defaults: defaults
        )
        var state = CloudFolderSyncState(deviceId: "mac-a")
        let peerStore = InMemoryUserDataSyncStore()
        var peerState = CloudFolderSyncState(deviceId: "mac-b")
        func syncBoth() async throws {
            for _ in 0..<2 {
                _ = try await CloudFolderSyncEngine.sync(
                    folderURL: folder, store: store, state: &state,
                    entitlements: PaidEntitlements(canUseCloudFolderSync: true)
                )
                _ = try await CloudFolderSyncEngine.sync(
                    folderURL: folder, store: peerStore, state: &peerState,
                    entitlements: PaidEntitlements(canUseCloudFolderSync: true)
                )
            }
        }
        try await syncBoth()
        XCTAssertEqual(peerStore.dictionaryEntries.count, 21)

        var localChanges = 0
        store.observeLocalChanges { localChanges += 1 }
        viewModel.searchQuery = "gone"
        viewModel.requestDeletion(of: Set(viewModel.visibleListRows.map(\.id)))
        viewModel.confirmDeletion()
        XCTAssertEqual(localChanges, 1)

        try await syncBoth()
        XCTAssertEqual(service.entries.map(\.original), ["Keep"])
        XCTAssertEqual(peerStore.dictionaryEntries.map(\.original), ["Keep"])
        XCTAssertEqual(try Self.publishedOperations(in: folder).filter { $0.kind == .delete }.count, 20)
    }

    @MainActor
    func testHistoryChangesOfInterruptedPassesArriveOnce() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncInterruptedHistory")
        defer { TestSupport.remove(folder) }
        let knownID = UUID()
        let newID = UUID()
        func record(_ recordID: UUID, minutesAgo: Double) -> UserDataSyncHistoryRecord {
            Self.historyRecord(
                recordID: recordID, finalText: "Hello", contentUpdatedAt: Self.minutesAgo(minutesAgo),
                inboxState: "none", inboxUpdatedAt: Self.minutesAgo(minutesAgo)
            )
        }
        let store = InMemoryUserDataSyncStore(historyRecords: [record(knownID, minutesAgo: 20)])
        let mac = try RelaunchedMac(folder: folder, store: store)
        defer { mac.removeDefaults() }
        let peer = PeerDevice(folder: folder)
        _ = try await mac.syncOnce()
        try await peer.sync()
        XCTAssertEqual(peer.store.historyRecords.map(\.content.recordID), [knownID])

        // One record is new and one deleted when the pass is interrupted.
        store.historyRecords = [record(newID, minutesAgo: 10)]
        store.deletedHistoryRecords = [.init(recordID: knownID, deletedAt: Self.minutesAgo(9))]
        try await mac.syncOnceWithoutReading()
        try await mac.syncOnceWithoutReading()
        XCTAssertEqual(try Self.publishedOperations(in: folder).count, 5)
        try await peer.sync()
        XCTAssertEqual(peer.store.historyRecords.map(\.content.recordID), [newID])

        store.historyRecords = []
        store.deletedHistoryRecords.append(.init(recordID: newID, deletedAt: Self.minutesAgo(5)))
        _ = try await mac.syncOnce()
        try await peer.sync()

        XCTAssertEqual(store.historyRecords.map(\.content.recordID), [])
        XCTAssertEqual(peer.store.historyRecords.map(\.content.recordID), [])
        XCTAssertEqual(try Self.publishedOperations(in: folder).count, 6)
    }

    @MainActor
    func testEntryDeletedWhileACompletePassRunsStaysDeleted() async throws {
        for receivesRemoteChange in [false, true] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeleteWhileRunning")
            defer { TestSupport.remove(folder) }
            // Written to the file, this date rounds up to the next millisecond.
            let date = Date(timeIntervalSince1970: Self.minutesAgo(10).timeIntervalSince1970.rounded() + 0.0006)
            let store = InMemoryUserDataSyncStore(dictionaryEntries: [
                Self.dictionaryEntry(original: "Gone", updatedAt: date),
            ])
            let peer = PeerDevice(folder: folder)
            if receivesRemoteChange {
                peer.store.dictionaryEntries = [Self.dictionaryEntry(original: "Remote", updatedAt: Self.minutesAgo(10))]
                try await peer.sync()
            }
            var state = CloudFolderSyncState(deviceId: "mac")
            for deletes in [true, false] {
                let deleteDuringFileIO: @Sendable () async -> Void = {
                    guard deletes else { return }
                    await MainActor.run { store.dictionaryEntries = [] }
                }
                _ = try await CloudFolderSyncEngine.sync(
                    folderURL: folder, store: store, state: &state,
                    entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                    afterFileIO: deleteDuringFileIO
                )
            }
            try await peer.sync()

            let expected = receivesRemoteChange ? ["Remote"] : []
            XCTAssertEqual(store.dictionaryEntries.map(\.original), expected)
            XCTAssertEqual(peer.store.dictionaryEntries.map(\.original), expected)
        }
    }

    @MainActor
    func testEntryReceivedBeforeApplyingFailedCanBeDeleted() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncPartialApply")
        defer { TestSupport.remove(folder) }
        let peer = PeerDevice(folder: folder)
        peer.store.dictionaryEntries = [Self.dictionaryEntry(original: "Remote", updatedAt: Self.minutesAgo(10))]
        peer.store.snippets = [Self.snippet(trigger: ";remote", replacement: "Remote", updatedAt: Self.minutesAgo(10))]
        try await peer.sync()
        let store = InMemoryUserDataSyncStore()
        store.errorAfterDictionary = CocoaError(.fileWriteOutOfSpace)
        let mac = try RelaunchedMac(folder: folder, store: store)
        defer { mac.removeDefaults() }
        let applyError = try await mac.syncOnce()
        XCTAssertNotNil(applyError)
        XCTAssertEqual(store.dictionaryEntries.map(\.original), ["Remote"])
        XCTAssertEqual(store.snippets.map(\.trigger), [])

        store.dictionaryEntries = []
        let error = try await mac.syncOnce()
        try await peer.sync()

        XCTAssertNil(error)
        XCTAssertEqual(store.dictionaryEntries.map(\.original), [])
        XCTAssertEqual(store.snippets.map(\.trigger), [";remote"])
        XCTAssertEqual(peer.store.dictionaryEntries.map(\.original), [])
        XCTAssertEqual(peer.store.snippets.map(\.trigger), [";remote"])
    }

    @MainActor
    func testDeletionReceivedBeforeApplyingFailedDoesNotRemoveANewerEntry() async throws {
        // An older change of this Mac can go out in the same pass or in an interrupted one before.
        for olderChange in ["none", "same pass", "interrupted pass"] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncPartialDelete")
            defer { TestSupport.remove(folder) }
            let store = InMemoryUserDataSyncStore(dictionaryEntries: [
                Self.dictionaryEntry(original: "Term", updatedAt: Self.minutesAgo(20)),
            ])
            let mac = try RelaunchedMac(folder: folder, store: store)
            defer { mac.removeDefaults() }
            let peer = PeerDevice(folder: folder)
            _ = try await mac.syncOnce()
            try await peer.sync()

            if olderChange != "none" {
                store.dictionaryEntries = [Self.dictionaryEntry(original: "Term", updatedAt: Self.minutesAgo(10))]
            }
            if olderChange == "interrupted pass" { try await mac.syncOnceWithoutReading() }
            peer.store.dictionaryEntries = []
            try await peer.sync()
            store.errorAfterDictionary = CocoaError(.fileWriteOutOfSpace)
            let applyError = try await mac.syncOnce()
            XCTAssertNotNil(applyError, olderChange)
            XCTAssertEqual(store.dictionaryEntries.map(\.original), [], olderChange)

            // The entry is added again on the other device.
            peer.store.dictionaryEntries = [Self.dictionaryEntry(original: "Term", updatedAt: Date())]
            try await peer.sync()
            _ = try await mac.syncOnce()
            try await peer.sync()

            XCTAssertEqual(store.dictionaryEntries.map(\.original), ["Term"], olderChange)
            XCTAssertEqual(peer.store.dictionaryEntries.map(\.original), ["Term"], olderChange)
        }
    }

    /// The entry is still here after the failed deletion, so deleting it here is a change of this
    /// Mac and has to reach the other device, also if it was added again there.
    @MainActor
    func testEntryWhoseReceivedDeletionFailedCanBeDeletedHere() async throws {
        for isAddedAgain in [false, true] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncFailedDelete")
            defer { TestSupport.remove(folder) }
            let store = InMemoryUserDataSyncStore(dictionaryEntries: [
                Self.dictionaryEntry(original: "Term", updatedAt: Self.minutesAgo(20)),
            ])
            let mac = try RelaunchedMac(folder: folder, store: store)
            defer { mac.removeDefaults() }
            let peer = PeerDevice(folder: folder)
            _ = try await mac.syncOnce()
            try await peer.sync()
            peer.store.dictionaryEntries = []
            try await peer.sync()

            store.errorBeforeDictionary = CocoaError(.fileWriteOutOfSpace)
            let applyError = try await mac.syncOnce()
            XCTAssertNotNil(applyError)
            XCTAssertEqual(store.dictionaryEntries.map(\.original), ["Term"])
            if isAddedAgain {
                peer.store.dictionaryEntries = [Self.dictionaryEntry(original: "Term", updatedAt: Date())]
                try await peer.sync()
            }
            store.dictionaryEntries = []
            for _ in 1...2 {
                let error = try await mac.syncOnce()
                XCTAssertNil(error)
                try await peer.sync()
            }

            XCTAssertEqual(store.dictionaryEntries.map(\.original), [], "added again \(isAddedAgain)")
            XCTAssertEqual(peer.store.dictionaryEntries.map(\.original), [], "added again \(isAddedAgain)")
            XCTAssertEqual(try Self.publishedOperations(in: folder).filter {
                $0.deviceId != "peer" && $0.kind == .delete
            }.count, 1, "added again \(isAddedAgain)")
        }
    }

    // MARK: - Changes sent and received in the same pass

    /// A device with a term, a correction and a snippet, or also a regex correction. All times are
    /// seconds.
    @MainActor
    private final class EntriesDevice {
        /// Where the app ends during a pass. The next one starts from the last state it saved.
        enum Ending { case afterWritingFiles, beforeStoring, afterStoring }

        let store = InMemoryUserDataSyncStore()
        private let hasRegex: Bool
        private var state: CloudFolderSyncState
        private var savedStates: [CloudFolderSyncState] = []
        private(set) var requiresFollowUpSync = false

        init(_ deviceId: String, hasRegex: Bool = false) {
            self.hasRegex = hasRegex
            state = CloudFolderSyncState(deviceId: deviceId)
        }

        /// Counts everything in the folder as applied without changing anything here.
        func ignoreOperations(in folder: URL) throws {
            state.appliedOperationIDs.formUnion(
                try CloudFolderSyncTests.publishedOperations(in: folder).map(\.operationId)
            )
        }

        /// Deletes the entries as version 1.9.0 did, also for a deletion dated ahead. Its state only
        /// tells that everything in the folder was applied.
        func deleteLikeVersion190(in folder: URL) throws {
            set(nil)
            state = CloudFolderSyncState(deviceId: state.deviceId, lastSyncAt: CloudFolderSyncTests.date(40))
            try ignoreOperations(in: folder)
        }

        /// Adds or changes all three entries at that time, or deletes them.
        func set(_ seconds: TimeInterval?, text: String? = nil) {
            let date = seconds.map(CloudFolderSyncTests.date)
            store.dictionaryEntries = date.map { [
                CloudFolderSyncTests.dictionaryEntry(original: "Term", updatedAt: $0),
                CloudFolderSyncTests.dictionaryEntry(
                    entryType: .correction, original: "teh", replacement: text ?? "the", updatedAt: $0
                ),
            ] + (hasRegex ? [
                CloudFolderSyncTests.dictionaryEntry(
                    entryType: .correction, original: #"\d+"#, replacement: text ?? "#", updatedAt: $0, isRegex: true
                ),
            ] : []) } ?? []
            store.snippets = date.map {
                [CloudFolderSyncTests.snippet(trigger: ";sig", replacement: text ?? "Regards", updatedAt: $0)]
            } ?? []
        }

        /// The texts of the corrections and the snippet.
        var texts: [String] { store.dictionaryEntries.compactMap(\.replacement) + store.snippets.map(\.replacement) }

        /// Opens the app again with the state as it saves it.
        func relaunch() throws {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            state = try stateDecoder.decode(CloudFolderSyncState.self, from: encoder.encode(state))
        }

        /// When the entries here were changed.
        var times: [TimeInterval] {
            (store.dictionaryEntries.map(\.updatedAt) + store.snippets.map(\.updatedAt))
                .map { $0.timeIntervalSince(CloudFolderSyncTests.date(0)) }
        }

        /// - Returns: How many operations this device has written.
        @discardableResult
        func sync(
            _ folder: URL, at seconds: TimeInterval, endingEarly ending: Ending? = nil,
            afterFileIO: (@Sendable () async -> Void)? = nil
        ) async throws -> Int {
            var state = state
            savedStates = [state]
            let (entries, snippets) = (store.dictionaryEntries, store.snippets)
            let result = try await CloudFolderSyncEngine.sync(
                folderURL: folder, store: store, state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: CloudFolderSyncTests.date(seconds),
                saveState: { [weak self] in self?.savedStates.append($0) }, afterFileIO: afterFileIO
            )
            requiresFollowUpSync = result.requiresFollowUpSync
            switch ending {
            case nil: self.state = state
            case .afterWritingFiles: self.state = try XCTUnwrap(savedStates.first { !$0.unfinishedPasses.isEmpty })
            case .beforeStoring, .afterStoring: self.state = try XCTUnwrap(savedStates.last)
            }
            if ending == .afterWritingFiles || ending == .beforeStoring {
                (store.dictionaryEntries, store.snippets) = (entries, snippets)
            }
            return result.operationsWritten
        }
    }

    /// Two devices that share entries last changed at 10 seconds.
    @MainActor
    private static func devicesSharingEntries(
        in folder: URL, hasRegex: Bool = false
    ) async throws -> (EntriesDevice, EntriesDevice) {
        let devices = (EntriesDevice("mac-a", hasRegex: hasRegex), EntriesDevice("mac-b", hasRegex: hasRegex))
        devices.0.set(10)
        try await devices.0.sync(folder, at: 20)
        try await devices.1.sync(folder, at: 30)
        XCTAssertEqual(devices.1.times, Array(repeating: 10, count: hasRegex ? 4 : 3))
        return devices
    }

    /// The deletion is newer than the change sent in the same pass. It was made on the other
    /// device, so this Mac must not send one of its own, which would remove the new entries.
    @MainActor
    func testEntriesDeletedByThePassThatSentAnOlderChangeCanBeAddedAgain() async throws {
        for syncsInBetween in [false, true] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletedWhileSending")
            defer { TestSupport.remove(folder) }
            let (mac, other) = try await Self.devicesSharingEntries(in: folder)
            other.set(nil)
            try await other.sync(folder, at: 95)

            mac.set(90)
            let sent = try await mac.sync(folder, at: 100)
            XCTAssertEqual(sent, 3)
            XCTAssertEqual(mac.times, [])
            if syncsInBetween {
                let sentAfterwards = try await mac.sync(folder, at: 100.5)
                XCTAssertEqual(sentAfterwards, 0)
            }
            other.set(101)
            try await other.sync(folder, at: 101)
            for seconds: TimeInterval in [102, 103] {
                for device in [mac, other] {
                    let sent = try await device.sync(folder, at: seconds)
                    XCTAssertEqual(sent, 0, "syncs in between \(syncsInBetween)")
                }
            }

            for device in [mac, other] {
                XCTAssertEqual(device.times, [101, 101, 101], "syncs in between \(syncsInBetween)")
            }
            XCTAssertFalse(try Self.publishedOperations(in: folder).contains {
                $0.deviceId == "mac-a" && $0.kind == .delete
            })
        }
    }

    /// The app ends before the pass that received the deletion has saved its state.
    @MainActor
    func testEntriesDeletedByAPassThatDidNotCompleteCanBeAddedAgain() async throws {
        for olderChange in ["none", "same pass", "interrupted pass"] {
            for ending in [EntriesDevice.Ending.beforeStoring, .afterStoring] {
                for isAddedAgain in [false, true] {
                    let context = "older change \(olderChange), \(ending), added again \(isAddedAgain)"
                    let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletedWhileEnding")
                    defer { TestSupport.remove(folder) }
                    let (mac, other) = try await Self.devicesSharingEntries(in: folder)
                    if olderChange != "none" { mac.set(90) }
                    if olderChange == "interrupted pass" {
                        try await mac.sync(folder, at: 91, endingEarly: .afterWritingFiles)
                    }
                    other.set(nil)
                    try await other.sync(folder, at: 95)

                    let sent = try await mac.sync(folder, at: 100, endingEarly: ending)
                    XCTAssertEqual(sent, olderChange == "same pass" ? 3 : 0, context)
                    let time: TimeInterval = olderChange == "none" ? 10 : 90
                    XCTAssertEqual(mac.times, ending == .afterStoring ? [] : [time, time, time], context)
                    if isAddedAgain {
                        other.set(101)
                        try await other.sync(folder, at: 101)
                    }
                    for seconds: TimeInterval in [102, 103] {
                        for device in [mac, other] {
                            let sent = try await device.sync(folder, at: seconds)
                            XCTAssertEqual(sent, 0, context)
                        }
                    }

                    for device in [mac, other] {
                        XCTAssertEqual(device.times, isAddedAgain ? [101, 101, 101] : [], context)
                    }
                }
            }
        }
    }

    /// The other direction: deleted here during the pass, the entries still count as known.
    @MainActor
    func testEntriesDeletedWhileTheirChangeIsSentAreDeletedEverywhere() async throws {
        for received in ["nothing", "deletion", "change"] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletedHereWhileSending")
            defer { TestSupport.remove(folder) }
            let (mac, other) = try await Self.devicesSharingEntries(in: folder)
            if received != "nothing" {
                other.set(received == "change" ? 95 : nil)
                try await other.sync(folder, at: 95)
            }

            mac.set(90)
            try await mac.sync(folder, at: 100) { await MainActor.run { mac.set(nil) } }
            let sent = try await mac.sync(folder, at: 102)
            try await other.sync(folder, at: 103)

            XCTAssertEqual(sent, 3, received)
            XCTAssertEqual(try Self.publishedOperations(in: folder).filter {
                $0.deviceId == "mac-a" && $0.kind == .delete
            }.count, 3, received)
            for device in [mac, other] { XCTAssertEqual(device.times, [], received) }
        }
    }

    /// The other device's clock is ahead. What is changed here next has to be newer than the
    /// version received, not only newer than what this Mac sent in the same pass.
    @MainActor
    func testChangeAfterSendingAndReceivingInOnePassReachesOtherDevices() async throws {
        for (sent, received) in [(90, 280), (nil, 280), (90, nil), (nil, nil)] as [(TimeInterval?, TimeInterval?)] {
            let context = "sent \(String(describing: sent)), received \(String(describing: received))"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAheadWhileSending")
            defer { TestSupport.remove(folder) }
            let (mac, other) = try await Self.devicesSharingEntries(in: folder)
            other.set(received)
            try await other.sync(folder, at: 280)

            mac.set(sent)
            try await mac.sync(folder, at: 100)
            XCTAssertEqual(mac.times, received.map { [$0, $0, $0] } ?? [], context)
            // Received entries are deleted here, and deleted ones are added again.
            mac.set(received == nil ? 101 : nil)
            try await mac.sync(folder, at: 102)
            try await other.sync(folder, at: 290)
            for device in [mac, other] {
                let sent = try await device.sync(folder, at: 291)
                XCTAssertEqual(sent, 0, context)
            }

            XCTAssertEqual(mac.times.count, received == nil ? 3 : 0, context)
            XCTAssertEqual(other.times, mac.times, context)
        }
    }

    // MARK: - History deletions and late changes

    private struct HistoryParts: Equatable {
        var text: String
        var inbox: String
        var audio: Data?
        var transcript: [String]?
        var speaker: String?
    }

    /// A Mac with the app's own History, which keeps a journal of deletions.
    @MainActor
    private final class HistoryMac {
        private(set) var historyService: HistoryService
        private(set) var preferences: HistorySyncPreferences
        let dictionaryService: DictionaryService
        let snippetService: SnippetService
        let directory: URL
        let defaults: UserDefaults
        private(set) var store: TypeWhisperUserDataSyncStore
        let suiteName = "CloudFolderSyncHistoryMac-\(UUID().uuidString)"
        private var state: CloudFolderSyncState

        init(deviceId: String) throws {
            directory = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryMac")
            defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            preferences = HistorySyncPreferences(defaults: defaults)
            preferences.isEnabled = true
            preferences.isAudioEnabled = true
            historyService = HistoryService(appSupportDirectory: directory, historySyncPreferences: preferences)
            dictionaryService = DictionaryService(appSupportDirectory: directory)
            snippetService = SnippetService(appSupportDirectory: directory)
            store = TypeWhisperUserDataSyncStore(
                dictionaryService: dictionaryService,
                snippetService: snippetService,
                historyService: historyService,
                historySyncPreferences: preferences,
                defaults: defaults
            )
            state = CloudFolderSyncState(deviceId: deviceId)
        }

        func remove() {
            TestSupport.remove(directory)
            defaults.removePersistentDomain(forName: suiteName)
        }

        /// Quits the app and opens it again: History, its journal and the sync state come from disk.
        func relaunch() throws {
            preferences = HistorySyncPreferences(defaults: defaults)
            historyService = HistoryService(appSupportDirectory: directory, historySyncPreferences: preferences)
            store = TypeWhisperUserDataSyncStore(
                dictionaryService: dictionaryService,
                snippetService: snippetService,
                historyService: historyService,
                historySyncPreferences: preferences,
                defaults: defaults
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            state = try stateDecoder.decode(CloudFolderSyncState.self, from: encoder.encode(state))
        }

        @discardableResult
        func sync(
            _ folder: URL, savesState: Bool = true, at now: Date = Date(), cache: CloudFolderSyncCache? = nil,
            afterFileIO: (@Sendable () async -> Void)? = nil
        ) async throws -> CloudFolderSyncResult {
            var state = state
            let result = try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: store,
                state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: now,
                cache: cache,
                afterFileIO: afterFileIO
            )
            if savesState { self.state = state }
            return result
        }

        /// Like the app after a pass: copies audio another device sent from the folder.
        func installAudio(from folder: URL) async throws {
            let account = PremiumAccountService(
                defaults: defaults, keychainService: suiteName, isSignedInOverride: false, automaticallyRefresh: false
            )
            let controller = CloudFolderSyncController(
                premiumAccountService: account, syncStore: store, historyService: historyService,
                historySyncPreferences: preferences, defaults: defaults, automaticICloudAvailable: false
            )
            defer { controller.deactivate() }
            let diagnostics = await controller.installPendingSynchronizedAudio(in: folder)
            XCTAssertEqual(diagnostics, [])
        }

        /// The app's own sync with a cloud folder. It also copies the audio another device sent.
        func controller(for folder: URL) throws -> CloudFolderSyncController {
            defaults.set(try folder.bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
            ), forKey: "cloudFolderSync.folderBookmark")
            return try CloudFolderSyncTests.makeAutomaticSyncController(
                suiteName: suiteName, defaults: defaults, folder: folder, store: store, mode: .cloudFolder,
                historyService: historyService, historySyncPreferences: preferences
            )
        }

        /// The names of all files in the folder where History keeps its audio.
        func audioFileNames() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("audio").path)
        }

        func parts(of recordID: UUID) -> HistoryParts? {
            guard let record = historyService.record(withID: recordID) else { return nil }
            return HistoryParts(
                text: record.finalText,
                inbox: record.inboxState.rawValue,
                audio: historyService.audioFileURL(for: record).flatMap { try? Data(contentsOf: $0) },
                transcript: record.speakerTranscript?.segments.map(\.text),
                speaker: record.speakerNames?.displayName(for: "S1")
            )
        }

        /// Takes over a content without a text the way earlier versions did, although the record has one.
        func replaceText(with operation: CloudFolderSyncOperation) throws {
            let content = try XCTUnwrap(operation.historyContent)
            let record = try XCTUnwrap(historyService.record(withID: content.recordID))
            record.rawText = content.rawTranscript
            record.finalText = content.finalText
            record.processingStateRaw = content.processingState
            record.engineUsed = content.engineDisplayName
            record.contentUpdatedAt = content.updatedAt
            state.appliedOperationIDs.insert(operation.operationId)
        }

        /// The empty record of earlier versions, dated like the inbox state that arrived first.
        func addEmptyRecord(
            _ recordID: UUID, from date: Date, appliedOperationIDs: [String], engine: String = "remote",
            processingState: RecordingProcessingState = .importing
        ) throws {
            historyService.addRecord(
                id: recordID, timestamp: date, rawText: "-", finalText: "-", appName: nil, appBundleIdentifier: nil,
                durationSeconds: 0, language: nil, engineUsed: engine, audioFileName: nil
            )
            let record = try XCTUnwrap(historyService.record(withID: recordID))
            record.rawText = ""
            record.finalText = ""
            record.source = .other
            record.processingState = processingState
            record.inboxState = .open
            state.appliedOperationIDs.formUnion(appliedOperationIDs)
        }

        /// As if audio sync had been turned on at the date.
        func allowAudio(since date: Date) throws {
            defaults.set(date, forKey: "premiumSync.historyAudioReceiveSince")
            try relaunch()
        }

        /// Like clearing the folder: the next pass starts over.
        func forgetFolder() {
            state = CloudFolderSyncState(deviceId: state.deviceId)
        }

        /// The recording another device sent, as this Mac would send it again.
        func receivedAudio(of recordID: UUID) throws -> UserDataSyncHistoryAudioV1? {
            historyService.synchronizedAudioDescriptor(
                for: try XCTUnwrap(historyService.record(withID: recordID))
            )
        }

        func delete(_ recordID: UUID) throws {
            historyService.deleteRecord(try XCTUnwrap(historyService.record(withID: recordID)))
        }

        /// Leaves the record behind the way earlier versions did when an older change arrived
        /// after its deletion. Both are in the folder and count as applied.
        func bringBack(_ recordID: UUID, from date: Date) throws -> TranscriptionRecord {
            let transcript = SpeakerTranscript(source: .localDiarizer, segments: [
                SpeakerTranscriptSegment(text: "Original", start: 0, end: 1, speakerID: "S1"),
            ])
            historyService.addRecord(
                id: recordID, timestamp: date, rawText: "Original", finalText: "Original", appName: nil,
                appBundleIdentifier: nil, durationSeconds: 1, language: "en", engineUsed: "remote",
                audioFileName: historyService.writeAudioFile([0, 0.1, 0], forRecordID: recordID)
            )
            let record = try XCTUnwrap(historyService.record(withID: recordID))
            record.inboxState = .open
            record.speakerTranscript = transcript
            record.speakerTranscriptState = .ready
            record.speakerTranscriptUpdatedAt = date
            // The deleting Mac did not count such a record as exported, other devices did.
            let snapshot = UserDataSyncSnapshot(historyRecords: historyService.userDataSyncHistoryRecords())
            if historyService.userDataSyncHistoryDeletions().isEmpty {
                for (key, record) in CloudFolderSyncEngine.records(from: snapshot) {
                    state.exportedItemVersions[key] = record.version
                }
            }
            return record
        }
    }

    private static func peerHistoryChange(
        _ component: UserDataSyncHistoryComponent,
        recordID: UUID,
        text: String = "Edited",
        inboxState: String = "open",
        updatedAt: Date,
        deviceId: String = "peer"
    ) -> CloudFolderSyncOperation {
        let base = historyRecord(
            recordID: recordID, finalText: text, contentUpdatedAt: updatedAt,
            inboxState: inboxState, inboxUpdatedAt: updatedAt
        )
        let transcript = SpeakerTranscript(revision: recordID, source: .localDiarizer, segments: [
            SpeakerTranscriptSegment(text: text, start: 0, end: 1, speakerID: "S1"),
        ])
        var names = SpeakerNameTable(transcriptRevision: transcript.revision)
        names.setName("Anna", for: "S1")
        return .upsertHistory(
            itemID: UserDataSyncIdentity.historyItemID(recordID: recordID),
            component: component,
            generation: "history-v1",
            deviceId: deviceId,
            content: component == .content ? base.content : nil,
            inbox: component == .inbox ? base.inbox : nil,
            audio: component == .audio ? UserDataSyncHistoryAudioV1(
                recordID: recordID, updatedAt: updatedAt, relativeAssetPath: "assets/history/recording.wav",
                mediaType: "audio/wav", byteCount: 4, sha256: String(repeating: "a", count: 64),
                createdAt: updatedAt, durationSeconds: 1
            ) : nil,
            transcript: component == .transcript ? .init(
                recordID: recordID, updatedAt: updatedAt, transcript: transcript
            ) : nil,
            speakers: component == .speakers ? .init(
                recordID: recordID, updatedAt: updatedAt, transcriptRevision: transcript.revision, table: names
            ) : nil
        )
    }

    /// Two Macs that both have a record another device published.
    @MainActor
    private static func macsSharingARecord(_ recordID: UUID, in folder: URL) async throws -> [HistoryMac] {
        for component in [UserDataSyncHistoryComponent.content, .inbox] {
            try writeOperation(
                peerHistoryChange(component, recordID: recordID, text: "Original", updatedAt: minutesAgo(20)), to: folder
            )
        }
        let macs = [try HistoryMac(deviceId: "mac-a"), try HistoryMac(deviceId: "mac-b")]
        for mac in macs {
            try await mac.sync(folder)
            XCTAssertEqual(mac.historyService.record(withID: recordID)?.finalText, "Original")
        }
        return macs
    }

    @MainActor
    func testOlderHistoryChangeArrivingAfterTheDeletionDoesNotRestoreTheRecord() async throws {
        for component in UserDataSyncHistoryComponent.allCases {
            for arrivesLate in [false, true] {
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncLateHistoryChange")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let macs = try await Self.macsSharingARecord(recordID, in: folder)
                defer { macs.forEach { $0.remove() } }
                let change = Self.peerHistoryChange(component, recordID: recordID, updatedAt: Self.minutesAgo(10))

                try macs[0].delete(recordID)
                if !arrivesLate { try Self.writeOperation(change, to: folder) }
                for mac in macs { try await mac.sync(folder) }
                XCTAssertNil(macs[0].historyService.record(withID: recordID))
                XCTAssertNil(macs[1].historyService.record(withID: recordID))
                if arrivesLate { try Self.writeOperation(change, to: folder) }
                for mac in macs { try await mac.sync(folder) }

                let context = "\(component.rawValue), late: \(arrivesLate)"
                XCTAssertNil(macs[0].historyService.record(withID: recordID), "Deleting Mac, \(context)")
                XCTAssertNil(macs[1].historyService.record(withID: recordID), "Other Mac, \(context)")
            }
        }
    }

    @MainActor
    func testRecordDeletedWhileAnOlderChangeIsAppliedStaysDeleted() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryDeleteWhileRunning")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let macs = try await Self.macsSharingARecord(recordID, in: folder)
        defer { macs.forEach { $0.remove() } }
        for component in UserDataSyncHistoryComponent.allCases {
            try Self.writeOperation(
                Self.peerHistoryChange(component, recordID: recordID, updatedAt: Self.minutesAgo(10)), to: folder
            )
        }

        let mac = macs[0]
        try await mac.sync(folder) {
            await MainActor.run {
                do { try mac.delete(recordID) } catch { XCTFail("\(error)") }
            }
        }
        XCTAssertNil(mac.historyService.record(withID: recordID))
        for mac in macs { try await mac.sync(folder) }
        XCTAssertNil(macs[0].historyService.record(withID: recordID))
        XCTAssertNil(macs[1].historyService.record(withID: recordID))
    }

    /// Both the deletion and the older change of such a record already count as applied. It stays
    /// until the user deletes it again.
    @MainActor
    func testRecordsThatCameBackAfterTheirDeletionStayUntilDeletedAgain() async throws {
        for edit in [nil, UserDataSyncHistoryComponent.content, .inbox, .speakers] {
            let context = "edited: \(edit?.rawValue ?? "nothing")"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncReturnedRecord")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let macs = try await Self.macsSharingARecord(recordID, in: folder)
            defer { macs.forEach { $0.remove() } }
            try Self.writeOperation(
                Self.peerHistoryChange(.content, recordID: recordID, updatedAt: Self.minutesAgo(10)), to: folder
            )
            try macs[0].delete(recordID)
            for mac in macs + macs { try await mac.sync(folder) }
            for mac in macs {
                XCTAssertNil(mac.historyService.record(withID: recordID), context)
                let record = try mac.bringBack(recordID, from: Self.minutesAgo(10))
                switch edit {
                case .content: mac.historyService.updateRecord(record, finalText: "Edited later")
                case .inbox: mac.historyService.completeInbox(record)
                case .speakers: mac.historyService.setSpeakerName("Anna", for: "S1", inRecordID: recordID)
                default: break
                }
            }

            for pass in 1...3 {
                for mac in macs { try await mac.sync(folder) }
                for mac in macs {
                    let record = mac.historyService.record(withID: recordID)
                    let context = "\(context), pass \(pass)"
                    XCTAssertEqual(record?.finalText, edit == .content ? "Edited later" : "Original", context)
                    XCTAssertEqual(record?.inboxState, edit == .inbox ? .completed : .open, context)
                    XCTAssertEqual(
                        record?.speakerNames?.displayName(for: "S1"), edit == .speakers ? "Anna" : nil, context
                    )
                }
            }

            try macs[0].delete(recordID)
            for mac in macs + macs { try await mac.sync(folder) }
            for mac in macs { XCTAssertNil(mac.historyService.record(withID: recordID), context) }
        }
    }

    @MainActor
    func testDataRestoredFromABackupIsNotDeletedAgain() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncBackupRestore")
        defer { TestSupport.remove(folder) }
        let macs = [try HistoryMac(deviceId: "mac-a"), try HistoryMac(deviceId: "mac-b")]
        defer { macs.forEach { $0.remove() } }
        let mac = macs[0]
        let deletedID = UUID()
        mac.historyService.addRecord(
            id: deletedID, timestamp: Self.minutesAgo(20), rawText: "Restored", finalText: "Restored", appName: "Notes",
            appBundleIdentifier: nil, durationSeconds: 1, language: "en", engineUsed: "test", audioFileName: nil
        )
        mac.dictionaryService.addEntry(type: .term, original: "Term")
        mac.dictionaryService.addEntry(type: .correction, original: "teh", replacement: "the")
        mac.snippetService.addSnippet(trigger: ";sig", replacement: "Regards")
        let workflowService = WorkflowService(appSupportDirectory: mac.directory, userDefaults: mac.defaults)
        let profileService = ProfileService(appSupportDirectory: mac.directory)
        let promptActionService = PromptActionService(appSupportDirectory: mac.directory)
        let pluginManager = PluginManager(appSupportDirectory: mac.directory)
        let backup = try SettingsBackupExporter.buildBackup(
            workflowService: workflowService,
            dictionaryService: mac.dictionaryService,
            snippetService: mac.snippetService,
            profileService: profileService,
            promptActionService: promptActionService,
            pluginManager: pluginManager,
            historyService: mac.historyService,
            userDefaults: mac.defaults
        )
        for mac in macs { try await mac.sync(folder) }
        XCTAssertNotNil(macs[1].historyService.record(withID: deletedID))
        XCTAssertEqual(macs[1].dictionaryService.entries.count, 2)
        XCTAssertEqual(macs[1].snippetService.snippets.count, 1)
        try mac.delete(deletedID)
        mac.dictionaryService.deleteEntries(mac.dictionaryService.entries)
        mac.snippetService.deleteSnippet(try XCTUnwrap(mac.snippetService.snippets.first))
        for mac in macs { try await mac.sync(folder) }
        for mac in macs {
            XCTAssertEqual(mac.historyService.allRecords().count, 0)
            XCTAssertEqual(mac.dictionaryService.entries.count, 0)
            XCTAssertEqual(mac.snippetService.snippets.count, 0)
        }

        let result = await SettingsBackupExporter.importBackup(
            backup,
            workflowService: workflowService,
            dictionaryService: mac.dictionaryService,
            snippetService: mac.snippetService,
            profileService: profileService,
            promptActionService: promptActionService,
            pluginManager: pluginManager,
            pluginRegistryService: PluginRegistryService(
                cacheDirectory: mac.directory.appendingPathComponent("MarketplaceCache", isDirectory: true),
                userDefaults: mac.defaults,
                fetchData: { _ in throw URLError(.notConnectedToInternet) }
            ),
            historyService: mac.historyService,
            usageStatisticsService: UsageStatisticsService(appSupportDirectory: mac.directory),
            userDefaults: mac.defaults
        )
        XCTAssertEqual(result.historyImported, 1)
        let restoredID = try XCTUnwrap(mac.historyService.allRecords().first).id
        // The journal and the folder only know the deleted ID.
        XCTAssertNotEqual(restoredID, deletedID)

        for pass in 1...3 {
            for mac in macs { try await mac.sync(folder) }
            for mac in macs {
                XCTAssertEqual(mac.historyService.allRecords().map(\.id), [restoredID], "pass \(pass)")
                XCTAssertEqual(mac.historyService.allRecords().map(\.finalText), ["Restored"], "pass \(pass)")
                XCTAssertEqual(mac.dictionaryService.entries.map(\.original).sorted(), ["Term", "teh"], "pass \(pass)")
                XCTAssertEqual(mac.snippetService.snippets.map(\.trigger), [";sig"], "pass \(pass)")
            }
        }
    }

    /// A record with all five parts, created on this Mac.
    @MainActor
    private static func addRecordWithAllParts(_ recordID: UUID, to mac: HistoryMac) throws {
        let history = mac.historyService
        history.addRecord(
            id: recordID, timestamp: minutesAgo(3), rawText: "Original", finalText: "Original", appName: nil,
            appBundleIdentifier: nil, durationSeconds: 1, language: "en", engineUsed: "Apple Speech",
            audioFileName: history.writeAudioFile([0, 0.1, 0], forRecordID: recordID)
        )
        history.storeSpeakerTranscript(
            SpeakerTranscript(source: .localDiarizer, segments: [
                SpeakerTranscriptSegment(text: "Original", start: 0, end: 1, speakerID: "S1"),
            ]),
            forRecordID: recordID
        )
        history.setSpeakerName("Anna", for: "S1", inRecordID: recordID)
        let record = try XCTUnwrap(history.record(withID: recordID))
        record.inboxState = .open
        record.inboxUpdatedAt = minutesAgo(2)
    }

    /// Syncs every Mac in turn until nothing changes anymore and returns the number of rounds
    /// that wrote files or changed a Mac.
    @MainActor
    @discardableResult
    private static func syncUntilQuiet(_ macs: [HistoryMac], _ folder: URL, limit: Int = 8) async throws -> Int {
        for round in 0..<limit {
            var changes = 0
            for mac in macs {
                let result = try await mac.sync(folder)
                changes += result.operationsWritten + result.mutationsApplied
                try await mac.installAudio(from: folder)
            }
            if changes == 0 { return round }
        }
        XCTFail("Still changing after \(limit) rounds")
        return limit
    }

    private func retentionContent(
        id: UUID, daysAgo: Int, source: RecordingSource = .textInput, engine: String = "Own Text"
    ) -> UserDataSyncMutation {
        .upsertHistoryContent(UserDataSyncHistoryContentV1(
            recordID: id, createdAt: Self.minutesAgo(120 * 1440), updatedAt: Self.minutesAgo(Double(daysAgo) * 1440),
            originDeviceID: "phone", originPlatform: "iOS", source: source.rawValue,
            processingState: RecordingProcessingState.ready.rawValue, rawTranscript: "Note",
            finalText: "Note \(daysAgo)", durationSeconds: 0, engineDisplayName: engine
        ))
    }

    @MainActor
    func testRetentionKeepsEditedOwnText() throws {
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        let id = UUID()
        try mac.historyService.applyUserDataSyncMutations([retentionContent(id: id, daysAgo: 1)])
        mac.historyService.purgeOldRecords(retentionDays: 30)
        XCTAssertEqual(mac.historyService.record(withID: id)?.finalText, "Note 1")
    }

    @MainActor
    func testRetentionRemovesExpiredOwnTextOnlyLocally() async throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(folder) }
        let mac = try HistoryMac(deviceId: "mac")
        let other = try HistoryMac(deviceId: "other")
        defer {
            mac.remove()
            other.remove()
        }
        let id = UUID()
        try mac.historyService.applyUserDataSyncMutations([retentionContent(id: id, daysAgo: 60)])
        try await mac.sync(folder)
        mac.historyService.purgeOldRecords(retentionDays: 30)
        try await mac.sync(folder)
        try await other.sync(folder)
        XCTAssertNil(mac.historyService.record(withID: id))
        XCTAssertTrue(mac.historyService.userDataSyncHistoryDeletions().isEmpty)
        XCTAssertEqual(other.historyService.record(withID: id)?.finalText, "Note 60")
    }

    @MainActor
    func testRetentionRestoresNewerOwnText() throws {
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        mac.defaults.set(30, forKey: UserDefaultsKeys.historyRetentionDays)
        let id = UUID()
        try mac.historyService.applyUserDataSyncMutations([retentionContent(id: id, daysAgo: 60)])
        mac.historyService.purgeOldRecords(retentionDays: 30)
        try mac.relaunch()
        try mac.historyService.applyUserDataSyncMutations([retentionContent(id: id, daysAgo: 40)])
        XCTAssertNil(mac.historyService.record(withID: id))
        try mac.historyService.applyUserDataSyncMutations([retentionContent(id: id, daysAgo: 1)])
        XCTAssertFalse(mac.preferences.isSuppressed(id))
        mac.historyService.purgeOldRecords(retentionDays: 30)
        XCTAssertEqual(mac.historyService.record(withID: id)?.finalText, "Note 1")
    }

    @MainActor
    func testRetentionRestoresSeveralOwnTextsWithOneJournalUpdate() throws {
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        let ids = (0..<3).map { _ in UUID() }
        try mac.historyService.applyUserDataSyncMutations(ids.map { retentionContent(id: $0, daysAgo: 60) })
        mac.historyService.purgeOldRecords(retentionDays: 30)
        var updates = 0
        let observer = mac.preferences.$suppressedRecordIDs.dropFirst().sink { _ in updates += 1 }
        defer { observer.cancel() }
        try mac.historyService.applyUserDataSyncMutations(ids.map { retentionContent(id: $0, daysAgo: 1) })
        XCTAssertEqual(ids.map { mac.historyService.record(withID: $0)?.finalText }, ["Note 1", "Note 1", "Note 1"])
        XCTAssertEqual(updates, 1)
    }

    @MainActor
    func testRetentionReadsLegacySuppressionDates() throws {
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        let id = UUID()
        let key = "premiumSync.historySuppressedRecordIDs"
        let dates = [id.uuidString.lowercased(): Self.minutesAgo(2 * 1440)]
        mac.defaults.set(try JSONEncoder().encode(dates), forKey: key)
        try mac.relaunch()
        try mac.historyService.applyUserDataSyncMutations([retentionContent(id: id, daysAgo: 3)])
        XCTAssertNil(mac.historyService.record(withID: id))
        try mac.historyService.applyUserDataSyncMutations([retentionContent(id: id, daysAgo: 1)])
        XCTAssertEqual(mac.historyService.record(withID: id)?.finalText, "Note 1")
        mac.historyService.purgeOldRecords(retentionDays: 0)
        let data = try XCTUnwrap(mac.defaults.data(forKey: key))
        let stored = try JSONDecoder().decode([String: Date].self, from: data)
        XCTAssertGreaterThan(try XCTUnwrap(stored[id.uuidString.lowercased()]), Self.minutesAgo(1))
    }

    @MainActor
    func testRetentionRejectsRepeatedOwnText() throws {
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        let id = UUID()
        let original = retentionContent(id: id, daysAgo: 60)
        try mac.historyService.applyUserDataSyncMutations([original])
        mac.historyService.purgeOldRecords(retentionDays: 30)
        try mac.historyService.applyUserDataSyncMutations([original])
        XCTAssertNil(mac.historyService.record(withID: id))
        XCTAssertTrue(mac.preferences.isSuppressed(id))
    }

    @MainActor
    func testRetentionRemovesEditedDictation() throws {
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        let id = UUID()
        let formattedID = UUID()
        try mac.historyService.applyUserDataSyncMutations([
            retentionContent(id: id, daysAgo: 1, source: .iPhone, engine: "Apple Speech"),
            retentionContent(id: formattedID, daysAgo: 1, engine: "Format Text"),
        ])
        mac.historyService.purgeOldRecords(retentionDays: 30)
        XCTAssertNil(mac.historyService.record(withID: id))
        XCTAssertNil(mac.historyService.record(withID: formattedID))
    }

    /// The deletion and an edit made after it, on a device that did not know about it, meet in the
    /// folder. The whole record has to be back everywhere: on the Mac that deleted it, on one that
    /// had already removed it and on one that never had it.
    @MainActor
    func testRecordEditedAfterItsDeletionComesBackCompletely() async throws {
        for (deletes, edits) in [(0, 1), (1, 0)] {
            for editsTranscript in [false, true] {
                let context = "Mac \(deletes) deletes, transcript: \(editsTranscript)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRevivedRecord")
                defer { TestSupport.remove(folder) }
                let macs = try ["origin", "other", "third", "new", "pruned"].map { try HistoryMac(deviceId: $0) }
                defer { macs.forEach { $0.remove() } }
                let (third, new, pruned) = (macs[2], macs[3], macs[4])
                let recordID = UUID()
                try Self.addRecordWithAllParts(recordID, to: macs[0])
                let original = try XCTUnwrap(macs[0].parts(of: recordID))
                XCTAssertNotNil(original.audio)
                try await Self.syncUntilQuiet([macs[0], macs[1], third, pruned], folder)
                for mac in [macs[1], third, pruned] { XCTAssertEqual(mac.parts(of: recordID), original, context) }
                pruned.historyService.purgeOldRecords(retentionDays: 0)
                XCTAssertNil(pruned.parts(of: recordID))

                try macs[deletes].delete(recordID)
                try await macs[deletes].sync(folder)
                try await third.sync(folder)
                XCTAssertNil(third.parts(of: recordID), context)
                try await Task.sleep(for: .milliseconds(5))
                var expected = original
                let editing = macs[edits].historyService
                let record = try XCTUnwrap(editing.record(withID: recordID))
                if editsTranscript {
                    let transcript = try XCTUnwrap(record.speakerTranscript)
                    XCTAssertTrue(editing.updateSpeakerTranscript(
                        SpeakerTranscript(revision: transcript.revision, source: transcript.source, segments: [
                            SpeakerTranscriptSegment(text: "Edited", start: 0, end: 1, speakerID: "S1"),
                        ]),
                        names: record.speakerNames, forRecordID: recordID
                    ))
                    expected.transcript = ["Edited"]
                } else {
                    editing.updateRecord(record, finalText: "Edited")
                    expected.text = "Edited"
                }

                try await Self.syncUntilQuiet(macs, folder)
                for (index, mac) in macs.dropLast().enumerated() {
                    XCTAssertEqual(mac.parts(of: recordID), expected, "\(context), Mac \(index)")
                }
                // Removed by the retention period of that Mac, not deleted.
                XCTAssertNil(pruned.parts(of: recordID), context)

                // Later edits arrive from every side, also from the Mac that deleted the record.
                let fileCount = try Self.publishedOperations(in: folder).count
                for (index, mac) in [macs[deletes], new].enumerated() {
                    expected.text = "Edit \(index)"
                    mac.historyService.updateRecord(
                        try XCTUnwrap(mac.historyService.record(withID: recordID)), finalText: expected.text
                    )
                    try await Self.syncUntilQuiet(macs, folder)
                    for mac in macs.dropLast() { XCTAssertEqual(mac.parts(of: recordID), expected, context) }
                }
                XCTAssertLessThanOrEqual(try Self.publishedOperations(in: folder).count, fileCount + 4, context)

                try new.delete(recordID)
                try await Self.syncUntilQuiet(macs, folder)
                for mac in macs { XCTAssertNil(mac.parts(of: recordID), context) }
            }
        }
    }

    /// The older deletion is first written in the same pass as the edit.
    @MainActor
    func testEditOnTheDeletingMacIsSentTogetherWithTheOlderDeletion() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRevivedHere")
        defer { TestSupport.remove(folder) }
        let macs = try ["deleting", "new"].map { try HistoryMac(deviceId: $0) }
        defer { macs.forEach { $0.remove() } }
        let recordID = UUID()
        try Self.addRecordWithAllParts(recordID, to: macs[0])
        try macs[0].delete(recordID)
        let record = try macs[0].bringBack(recordID, from: Self.minutesAgo(3))
        try await Task.sleep(for: .milliseconds(5))
        macs[0].historyService.updateRecord(record, finalText: "Edited")
        let expected = try XCTUnwrap(macs[0].parts(of: recordID))
        XCTAssertNotNil(expected.audio)

        try await Self.syncUntilQuiet(macs, folder)
        for mac in macs { XCTAssertEqual(mac.parts(of: recordID), expected) }
        XCTAssertEqual(try Self.publishedOperations(in: folder).filter { $0.kind == .delete }.count, 1)
    }

    /// Adds the files each of two copies of a sync folder lacks.
    private static func exchangeFiles(_ first: URL, _ second: URL) throws {
        for (source, target) in [(first, second), (second, first)] {
            let root = CloudFolderSyncEngine.packageURL(for: source).resolvingSymlinksInPath()
            let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path)
            for path in paths where ["json", "wav"].contains((path as NSString).pathExtension) {
                let destination = CloudFolderSyncEngine.packageURL(for: target).appendingPathComponent(path)
                guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try FileManager.default.copyItem(at: root.appendingPathComponent(path), to: destination)
            }
        }
    }

    /// Two Macs have the whole record and edited it after a deletion they learn of at the same
    /// time, before either sees what the other wrote.
    @MainActor
    func testTwoMacsKeepingTheSameDeletedRecordAgree() async throws {
        for deviceIDs in [["mac-a", "mac-b"], ["mac-b", "mac-a"]] {
            for hasDifferentParts in [false, true] {
                let context = "\(deviceIDs), different parts: \(hasDifferentParts)"
                let folders = [
                    try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAgreeA"),
                    try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAgreeB"),
                ]
                let macs = try deviceIDs.map { try HistoryMac(deviceId: $0) }
                defer {
                    folders.forEach { TestSupport.remove($0) }
                    macs.forEach { $0.remove() }
                }
                func exchangeUntilQuiet() async throws {
                    for _ in 0..<8 {
                        var changes = 0
                        for (mac, folder) in zip(macs, folders) {
                            let result = try await mac.sync(folder)
                            changes += result.operationsWritten + result.mutationsApplied
                            try await mac.installAudio(from: folder)
                        }
                        try Self.exchangeFiles(folders[0], folders[1])
                        if changes == 0 { return }
                    }
                    XCTFail("Still changing, \(context)")
                }
                let recordID = UUID()
                try Self.addRecordWithAllParts(recordID, to: macs[0])
                let original = try XCTUnwrap(macs[0].parts(of: recordID))
                try await exchangeUntilQuiet()
                XCTAssertEqual(macs[1].parts(of: recordID), original, context)

                if hasDifferentParts {
                    // Neither knows the other's change yet, and the deletion is newer than both.
                    macs[0].historyService.completeInbox(try XCTUnwrap(macs[0].historyService.record(withID: recordID)))
                    try await Task.sleep(for: .milliseconds(5))
                    let record = try XCTUnwrap(macs[1].historyService.record(withID: recordID))
                    record.inboxState = .open
                    record.inboxUpdatedAt = Date()
                }
                let deletion = CloudFolderSyncOperation.deleteHistory(
                    recordID: recordID, generation: "history-v1", deviceId: "peer", deletedAt: Date()
                )
                for folder in folders { try Self.writeOperation(deletion, to: folder) }
                for (mac, text) in zip(macs, ["Edited", "Edited last"]) {
                    try await Task.sleep(for: .milliseconds(5))
                    mac.historyService.updateRecord(
                        try XCTUnwrap(mac.historyService.record(withID: recordID)), finalText: text
                    )
                }
                // Two passes write everything each Mac has to say.
                for _ in 1...2 {
                    for (mac, folder) in zip(macs, folders) { try await mac.sync(folder) }
                }
                try Self.exchangeFiles(folders[0], folders[1])
                try await exchangeUntilQuiet()

                var expected = original
                expected.text = "Edited last"
                let inboxStates = macs.map { $0.parts(of: recordID)?.inbox }
                XCTAssertEqual(inboxStates[0], inboxStates[1], context)
                if hasDifferentParts { expected.inbox = inboxStates[0] ?? "" }
                for mac in macs { XCTAssertEqual(mac.parts(of: recordID), expected, context) }

                // A change another device made after the deletion wins, however late it arrives.
                try Self.writeOperation(Self.peerHistoryChange(
                    .inbox, recordID: recordID, inboxState: "completed",
                    updatedAt: deletion.updatedAt.addingTimeInterval(0.005)
                ), to: folders[0])
                try await exchangeUntilQuiet()
                expected.inbox = "completed"
                for mac in macs { XCTAssertEqual(mac.parts(of: recordID), expected, context) }
            }
        }
    }

    /// A Mac with an older inbox state than the folder takes that one over before it brings its
    /// parts up to date, instead of sending its own as the newer one.
    @MainActor
    func testRevivedRecordKeepsTheNewerInboxStateFromTheFolder() async throws {
        for deviceId in ["mac", "zmac"] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRevivedInbox")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            for component in [UserDataSyncHistoryComponent.content, .inbox] {
                try Self.writeOperation(Self.peerHistoryChange(
                    component, recordID: recordID, text: "Original", updatedAt: Self.minutesAgo(20)
                ), to: folder)
            }
            let mac = try HistoryMac(deviceId: deviceId)
            defer { mac.remove() }
            try await mac.sync(folder)
            try Self.writeOperation(Self.peerHistoryChange(
                .inbox, recordID: recordID, inboxState: "completed", updatedAt: Self.minutesAgo(10)
            ), to: folder)
            try Self.writeOperation(.deleteHistory(
                recordID: recordID, generation: "history-v1", deviceId: "peer", deletedAt: Self.minutesAgo(5)
            ), to: folder)
            mac.historyService.updateRecord(
                try XCTUnwrap(mac.historyService.record(withID: recordID)), finalText: "Edited"
            )
            let newMac = try HistoryMac(deviceId: "new")
            defer { newMac.remove() }
            try await Self.syncUntilQuiet([mac, newMac], folder)

            for mac in [mac, newMac] {
                XCTAssertEqual(mac.parts(of: recordID)?.text, "Edited", deviceId)
                XCTAssertEqual(mac.parts(of: recordID)?.inbox, "completed", deviceId)
            }
        }
    }

    /// Reading a recording, naming a speaker or renaming a voice profile gives old recordings a
    /// new date. That must not bring back those another device deleted.
    @MainActor
    func testChangesThatAreNoEditDoNotKeepADeletedRecord() async throws {
        for change in ["inbox", "speakers", "voice profile"] {
            for deletionArrivesFirst in [false, true] {
                let context = "\(change), deletion first: \(deletionArrivesFirst)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncNoEdit")
                defer { TestSupport.remove(folder) }
                let macs = try ["deleting", "changing", "third"].map { try HistoryMac(deviceId: $0) }
                let new = try HistoryMac(deviceId: "new")
                defer { (macs + [new]).forEach { $0.remove() } }
                let recordID = UUID()
                try Self.addRecordWithAllParts(recordID, to: macs[0])
                try await Self.syncUntilQuiet(macs, folder)
                let changing = macs[1].historyService
                let profileID = UUID()
                if change == "voice profile" {
                    changing.setSpeakerName("Anna", for: "S1", profileID: profileID, inRecordID: recordID)
                }

                try macs[0].delete(recordID)
                try await Task.sleep(for: .milliseconds(5))
                switch change {
                case "inbox": changing.completeInbox(try XCTUnwrap(changing.record(withID: recordID)))
                case "speakers": changing.setSpeakerName("Bernd", for: "S1", inRecordID: recordID)
                default: changing.renameSpeakers(linkedTo: profileID, to: "Bernd")
                }
                if deletionArrivesFirst {
                    try await macs[0].sync(folder)
                    try await macs[2].sync(folder)
                } else {
                    try await macs[1].sync(folder)
                }

                try await Self.syncUntilQuiet(macs + [new], folder)
                for mac in macs + [new] { XCTAssertEqual(mac.historyService.allRecords().count, 0, context) }
            }
        }
    }

    @MainActor
    func testHistoryChangeNewerThanTheDeletionStillRestoresTheRecord() async throws {
        for component in [UserDataSyncHistoryComponent.content, .transcript] {
            for arrivesLate in [false, true] {
                let context = "\(component.rawValue), late: \(arrivesLate)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncNewerHistoryChange")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let macs = try await Self.macsSharingARecord(recordID, in: folder)
                defer { macs.forEach { $0.remove() } }
                try macs[0].delete(recordID)
                // Within the tolerance for clocks that are ahead.
                let change = Self.peerHistoryChange(component, recordID: recordID, updatedAt: Date().addingTimeInterval(60))
                if arrivesLate { for mac in macs { try await mac.sync(folder) } }
                try Self.writeOperation(change, to: folder)
                try await Self.syncUntilQuiet(macs, folder)

                for (index, mac) in macs.enumerated() {
                    let parts = mac.parts(of: recordID)
                    let context = "\(context), Mac \(index)"
                    switch (component, arrivesLate) {
                    case (.content, false):
                        XCTAssertEqual(parts?.text, "Edited", context)
                        // The Mac that had not deleted the record yet still had its inbox state.
                        XCTAssertEqual(parts?.inbox, "open", context)
                    case (.content, true):
                        XCTAssertEqual(parts?.text, "Edited", context)
                    case (_, false):
                        XCTAssertEqual(parts?.text, "Original", context)
                        XCTAssertEqual(parts?.transcript, ["Edited"], context)
                    default:
                        // No device still has the text.
                        XCTAssertNil(parts, context)
                    }
                }
            }
        }
    }

    /// Two devices can bring a part to the same date. A third one that took over the first of
    /// them has to follow the one that wins, whatever its own ID is.
    @MainActor
    func testPartWithTheSameDateIsReplacedByTheWinningOne() async throws {
        for deviceId in ["a", "z"] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameDate")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let date = Self.minutesAgo(10)
            let mac = try HistoryMac(deviceId: deviceId)
            defer { mac.remove() }
            try Self.writeOperation(Self.peerHistoryChange(
                .content, recordID: recordID, updatedAt: date, deviceId: "m"
            ), to: folder)
            for (sender, state) in [("m", "open"), ("n", "completed")] {
                try Self.writeOperation(Self.peerHistoryChange(
                    .inbox, recordID: recordID, inboxState: state, updatedAt: date, deviceId: sender
                ), to: folder)
                try await mac.sync(folder)
                XCTAssertEqual(mac.parts(of: recordID)?.inbox, state, "Mac \(deviceId)")
            }

            // The same state again under another ID, as two devices send it that both keep a
            // record. There is nothing to apply, now or later.
            try Self.writeOperation(Self.peerHistoryChange(
                .inbox, recordID: recordID, inboxState: "completed", updatedAt: date, deviceId: "zz"
            ), to: folder)
            for pass in 1...2 {
                let result = try await mac.sync(folder)
                XCTAssertEqual(result.mutationsApplied, 0, "Mac \(deviceId), pass \(pass)")
                XCTAssertEqual(result.operationsWritten, 0, "Mac \(deviceId), pass \(pass)")
                XCTAssertFalse(result.requiresFollowUpSync, "Mac \(deviceId), pass \(pass)")
            }
        }
    }

    /// The winner with the same date must not replace a change that is not in the folder yet.
    @MainActor
    func testChangeStillToBeSentIsKeptOverTheWinnerWithTheSameDate() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameDateUnsent")
        defer { TestSupport.remove(folder) }
        let mac = try HistoryMac(deviceId: "z")
        defer { mac.remove() }
        let recordID = UUID()
        let date = Self.minutesAgo(10)
        try Self.writeOperation(Self.peerHistoryChange(.content, recordID: recordID, updatedAt: date), to: folder)
        try await mac.sync(folder)
        let record = try XCTUnwrap(mac.historyService.record(withID: recordID))
        // Read back from a file, the date has lost everything below a millisecond.
        let sentDate = record.contentUpdatedAt

        // An app without speaker transcripts syncs here, so this Mac holds its own back.
        let phone = CloudFolderSyncDeviceRecord(
            deviceId: "phone", platform: "iOS", appVersion: "1.1.0", updatedAt: Self.minutesAgo(1)
        )
        try Self.entitlementEncoder.encode(phone).write(
            to: CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("devices/phone.json")
        )
        record.speakerTranscript = SpeakerTranscript(source: .localDiarizer, segments: [
            SpeakerTranscriptSegment(text: "Not sent", start: 0, end: 1, speakerID: "S1"),
        ])
        record.speakerTranscriptState = .ready
        record.speakerTranscriptUpdatedAt = sentDate
        try Self.writeOperation(
            Self.peerHistoryChange(.transcript, recordID: recordID, text: "Sent", updatedAt: sentDate), to: folder
        )
        try await mac.sync(folder)
        XCTAssertEqual(mac.parts(of: recordID)?.transcript, ["Not sent"])

        // A change made here while the pass runs is newer and stays.
        try Self.writeOperation(Self.peerHistoryChange(
            .inbox, recordID: recordID, inboxState: "completed", updatedAt: Self.minutesAgo(5)
        ), to: folder)
        try await mac.sync(folder) {
            await MainActor.run {
                let record = mac.historyService.record(withID: recordID)
                record?.inboxState = .open
                record?.inboxUpdatedAt = Date()
            }
        }
        XCTAssertEqual(mac.parts(of: recordID)?.inbox, "open")
    }

    /// A transcript another device has reset must not come back when a Mac that still has it
    /// keeps the record.
    @MainActor
    func testRevivedRecordDoesNotBringBackAResetTranscript() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncResetTranscript")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        for component in UserDataSyncHistoryComponent.allCases where component != .audio {
            try Self.writeOperation(Self.peerHistoryChange(
                component, recordID: recordID, text: "Original", updatedAt: Self.minutesAgo(20)
            ), to: folder)
        }
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        try await mac.sync(folder)
        XCTAssertNotNil(mac.parts(of: recordID)?.transcript)
        let base = try XCTUnwrap(Self.peerHistoryChange(.content, recordID: recordID, updatedAt: Self.minutesAgo(10)).historyContent)
        try Self.writeOperation(.upsertHistory(
            itemID: UserDataSyncIdentity.historyItemID(recordID: recordID), component: .content,
            generation: "history-v1", deviceId: "peer",
            content: UserDataSyncHistoryContentV1(
                recordID: recordID, createdAt: base.createdAt, updatedAt: base.updatedAt,
                originDeviceID: base.originDeviceID, originPlatform: base.originPlatform, source: base.source,
                processingState: base.processingState, rawTranscript: "Retranscribed", finalText: "Retranscribed",
                durationSeconds: 4, engineDisplayName: "Apple Speech", alignmentResetAt: base.updatedAt
            )
        ), to: folder)
        try Self.writeOperation(.deleteHistory(
            recordID: recordID, generation: "history-v1", deviceId: "peer", deletedAt: Self.minutesAgo(5)
        ), to: folder)
        mac.historyService.updateRecord(try XCTUnwrap(mac.historyService.record(withID: recordID)), finalText: "Edited")
        let newMac = try HistoryMac(deviceId: "new")
        defer { newMac.remove() }
        try await Self.syncUntilQuiet([mac, newMac], folder)

        XCTAssertEqual(newMac.parts(of: recordID)?.text, "Edited")
        XCTAssertNil(newMac.parts(of: recordID)?.transcript)
        XCTAssertFalse(try Self.publishedOperations(in: folder).contains {
            $0.deviceId == "mac" && $0.historyComponent == .transcript
        })
    }

    /// The folder can lose a recording that no record mentioned for a while. The Mac that keeps
    /// the record sends its own copy again.
    @MainActor
    func testRevivedRecordUploadsAudioTheFolderLacks() async throws {
        for syncsAudio in [true, false] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMissingAsset")
            defer { TestSupport.remove(folder) }
            let macs = try ["origin", "other", "new"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let recordID = UUID()
            try Self.addRecordWithAllParts(recordID, to: macs[0])
            let audio = try XCTUnwrap(macs[0].parts(of: recordID)?.audio)
            try await Self.syncUntilQuiet(Array(macs.prefix(2)), folder)
            XCTAssertEqual(macs[1].parts(of: recordID)?.audio, audio)

            try macs[0].delete(recordID)
            try await macs[0].sync(folder)
            let assets = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("assets")
            try FileManager.default.removeItem(at: assets)
            macs[1].preferences.isAudioEnabled = syncsAudio
            macs[1].historyService.updateRecord(
                try XCTUnwrap(macs[1].historyService.record(withID: recordID)), finalText: "Edited"
            )
            for _ in 1...3 { for mac in macs { try await mac.sync(folder) } }

            let files = try? FileManager.default.subpathsOfDirectory(atPath: assets.path).filter { $0.hasSuffix(".wav") }
            XCTAssertEqual(files?.count ?? 0, syncsAudio ? 1 : 0)
            guard syncsAudio else { continue }
            for mac in macs {
                try await mac.installAudio(from: folder)
                XCTAssertEqual(mac.parts(of: recordID)?.audio, audio)
            }
        }
    }

    /// Why a Mac cannot put a recording it received back into the folder.
    private enum MissingAudio: CaseIterable {
        case fileGone, fileUnreadable, fileChanged, neverInstalled, audioSyncOff

        /// Without a recording of its own, this Mac leaves the file to the other devices.
        var isHeldBack: Bool { self != .neverInstalled && self != .audioSyncOff }

        @MainActor
        func begin(_ recordID: UUID, on mac: HistoryMac) throws {
            let record = try XCTUnwrap(mac.historyService.record(withID: recordID))
            let file = try XCTUnwrap(mac.historyService.audioFileURL(for: record))
            switch self {
            case .fileGone: try FileManager.default.removeItem(at: file)
            case .fileUnreadable:
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            case .fileChanged: try Data("changed".utf8).write(to: file)
            case .neverInstalled:
                try FileManager.default.removeItem(at: file)
                record.audioFileName = nil
            case .audioSyncOff: mac.preferences.isAudioEnabled = false
            }
        }

        @MainActor
        func end(_ recordID: UUID, on mac: HistoryMac, audio: Data) throws {
            mac.preferences.isAudioEnabled = true
            let record = try XCTUnwrap(mac.historyService.record(withID: recordID))
            if let file = mac.historyService.audioFileURL(for: record) { try FileManager.default.removeItem(at: file) }
            let source = mac.directory.appendingPathComponent("source.wav")
            try audio.write(to: source)
            try mac.historyService.installSynchronizedAudio(recordID: recordID, sourceURL: source)
        }
    }

    private static func assetsURL(in folder: URL) -> URL {
        CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("assets")
    }

    private static func assetFiles(in folder: URL) -> [URL] {
        let assets = assetsURL(in: folder)
        return ((try? FileManager.default.subpathsOfDirectory(atPath: assets.path)) ?? [])
            .filter { $0.hasSuffix(".wav") }.map(assets.appendingPathComponent)
    }

    @MainActor
    private static func edit(_ recordID: UUID, on mac: HistoryMac) throws {
        mac.historyService.updateRecord(
            try XCTUnwrap(mac.historyService.record(withID: recordID)), finalText: "Edited"
        )
    }

    /// A recording that is neither in the folder nor, unchanged, on the Mac that keeps the record:
    /// the other devices would wait for its file in every sync. Only the rest of the record goes
    /// out until the file is back.
    @MainActor
    func testRevivedRecordKeepsBackAudioWithoutItsFile() async throws {
        for cause in MissingAudio.allCases {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioWithoutFile")
            defer { TestSupport.remove(folder) }
            let macs = try ["origin", "other", "new"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let (origin, other, new) = (macs[0], macs[1], macs[2])
            let recordID = UUID()
            try Self.addRecordWithAllParts(recordID, to: origin)
            let audio = try XCTUnwrap(origin.parts(of: recordID)?.audio)
            try await Self.syncUntilQuiet([origin, other], folder)
            XCTAssertEqual(other.parts(of: recordID)?.audio, audio, "\(cause)")

            try origin.delete(recordID)
            try await origin.sync(folder)
            let deletedAt = try XCTUnwrap(Self.publishedOperations(in: folder).first { $0.kind == .delete }?.updatedAt)
            try FileManager.default.removeItem(at: Self.assetsURL(in: folder))
            try cause.begin(recordID, on: other)
            let localAudio = other.parts(of: recordID)?.audio
            try Self.edit(recordID, on: other)

            let raising = try await other.sync(folder)
            XCTAssertTrue(raising.requiresFollowUpSync, "\(cause)")
            let raisedDate = try XCTUnwrap(other.receivedAudio(of: recordID)?.updatedAt)
            XCTAssertGreaterThan(raisedDate, deletedAt, "\(cause)")
            // The inbox state, the transcript and the speakers.
            let sending = try await other.sync(folder)
            XCTAssertEqual(sending.operationsWritten, cause.isHeldBack ? 3 : 4, "\(cause)")
            for _ in 1...2 {
                for mac in [origin, new, other] {
                    let result = try await mac.sync(folder)
                    XCTAssertEqual(result.operationsWritten, 0, "\(cause)")
                    XCTAssertFalse(result.requiresFollowUpSync, "\(cause)")
                    XCTAssertEqual(result.diagnostics, [], "\(cause)")
                }
            }

            XCTAssertEqual(try Self.publishedOperations(in: folder).filter {
                $0.deviceId == "other" && $0.historyComponent == .audio
            }.count, cause.isHeldBack ? 0 : 1, "\(cause)")
            XCTAssertEqual(try other.receivedAudio(of: recordID)?.updatedAt, raisedDate, "\(cause)")
            XCTAssertEqual(other.parts(of: recordID)?.audio, localAudio, "\(cause)")
            for mac in [origin, new] {
                let parts = mac.parts(of: recordID)
                XCTAssertEqual(parts?.text, "Edited", "\(cause)")
                XCTAssertEqual(parts?.inbox, "open", "\(cause)")
                XCTAssertEqual(parts?.transcript, ["Original"], "\(cause)")
                XCTAssertEqual(parts?.speaker, "Anna", "\(cause)")
                XCTAssertEqual(try mac.receivedAudio(of: recordID) == nil, cause.isHeldBack, "\(cause)")
            }
            guard cause.isHeldBack else { continue }
            // Nothing to wait for.
            for mac in [origin, new] { try await mac.installAudio(from: folder) }

            try cause.end(recordID, on: other, audio: audio)
            // The file first, then the audio.
            for written in [0, 1] {
                let result = try await other.sync(folder)
                XCTAssertEqual(result.operationsWritten, written, "\(cause)")
                XCTAssertEqual(result.requiresFollowUpSync, written == 0, "\(cause)")
                XCTAssertEqual(Self.assetFiles(in: folder).count, 1, "\(cause)")
            }
            for mac in [origin, new, other] {
                let result = try await mac.sync(folder)
                XCTAssertEqual(result.operationsWritten, 0, "\(cause)")
                try await mac.installAudio(from: folder)
                XCTAssertEqual(mac.parts(of: recordID)?.audio, audio, "\(cause)")
            }
        }
    }

    /// A Mac that starts over in another folder sends everything it has, also what it received.
    @MainActor
    func testReceivedAudioWithoutItsFileIsNotSentToANewFolder() async throws {
        for cause in MissingAudio.allCases where cause.isHeldBack {
            let folders = try (0...1).map { _ in try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncNewFolder") }
            defer { folders.forEach { TestSupport.remove($0) } }
            let macs = try ["origin", "other", "new"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let recordID = UUID()
            try Self.addRecordWithAllParts(recordID, to: macs[0])
            let audio = try XCTUnwrap(macs[0].parts(of: recordID)?.audio)
            try await Self.syncUntilQuiet(Array(macs.prefix(2)), folders[0])

            try cause.begin(recordID, on: macs[1])
            macs[1].forgetFolder()
            for written in [4, 0] {
                let result = try await macs[1].sync(folders[1])
                XCTAssertEqual(result.operationsWritten, written, "\(cause)")
                XCTAssertFalse(result.requiresFollowUpSync, "\(cause)")
            }
            try await macs[2].sync(folders[1])
            XCTAssertEqual(macs[2].parts(of: recordID)?.text, "Original", "\(cause)")
            XCTAssertNil(try macs[2].receivedAudio(of: recordID), "\(cause)")

            try cause.end(recordID, on: macs[1], audio: audio)
            for mac in [macs[1], macs[1], macs[2]] { try await mac.sync(folders[1]) }
            try await macs[2].installAudio(from: folders[1])
            XCTAssertEqual(macs[2].parts(of: recordID)?.audio, audio, "\(cause)")
        }
    }

    /// Audio syncs only for entries made after it was turned on. A recording received before that,
    /// in another folder, stays on this Mac.
    @MainActor
    func testRecordingReceivedBeforeAudioSyncWasTurnedOnStaysOutOfANewFolder() async throws {
        for turnsAudioOn in [false, true] {
            let context = "turns audio on \(turnsAudioOn)"
            let folders = try (0...1).map { _ in try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOldAudio") }
            defer { folders.forEach { TestSupport.remove($0) } }
            let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let recordID = UUID()
            try Self.addRecordWithAllParts(recordID, to: macs[0])
            // Older than the tolerance for clocks that differ.
            let record = try XCTUnwrap(macs[0].historyService.record(withID: recordID))
            record.timestamp = Self.minutesAgo(30)
            record.contentUpdatedAt = Self.minutesAgo(30)
            try macs[1].allowAudio(since: Self.minutesAgo(60))
            try await Self.syncUntilQuiet(macs, folders[0])
            let audio = try XCTUnwrap(macs[1].parts(of: recordID)?.audio)

            macs[1].forgetFolder()
            if turnsAudioOn {
                macs[1].preferences.isAudioEnabled = false
                macs[1].preferences.isAudioEnabled = true
            }
            for _ in 1...2 { try await macs[1].sync(folders[1]) }

            XCTAssertEqual(Self.assetFiles(in: folders[1]).count, turnsAudioOn ? 0 : 1, context)
            XCTAssertEqual(macs[1].parts(of: recordID)?.audio, audio, context)
        }
    }

    /// With audio sync off, no recording made here reaches a folder, also not one made while it was on.
    @MainActor
    func testOwnRecordingStaysOutOfTheFolderWhileAudioSyncIsOff() async throws {
        for changesFolder in [false, true] {
            let context = "changes folder \(changesFolder)"
            let folders = try (0...1).map { _ in try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioOff") }
            defer { folders.forEach { TestSupport.remove($0) } }
            let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let recordID = UUID()
            try Self.addRecordWithAllParts(recordID, to: macs[0])
            let audio = try XCTUnwrap(macs[0].parts(of: recordID)?.audio)
            if changesFolder {
                try await macs[0].sync(folders[0])
                XCTAssertEqual(Self.assetFiles(in: folders[0]).count, 1, context)
                macs[0].forgetFolder()
            }

            macs[0].preferences.isAudioEnabled = false
            for written in [4, 0] {
                let result = try await macs[0].sync(folders[1])
                XCTAssertEqual(result.operationsWritten, written, context)
                XCTAssertFalse(result.requiresFollowUpSync, context)
                XCTAssertEqual(result.diagnostics, [], context)
            }
            XCTAssertEqual(Self.assetFiles(in: folders[1]), [], context)
            try await macs[1].sync(folders[1])
            XCTAssertEqual(macs[1].parts(of: recordID)?.text, "Original", context)
            XCTAssertNil(try macs[1].receivedAudio(of: recordID), context)
            XCTAssertEqual(macs[0].parts(of: recordID)?.audio, audio, context)

            macs[0].preferences.isAudioEnabled = true
            // The file first, then the audio.
            for written in [0, 1] {
                let result = try await macs[0].sync(folders[1])
                XCTAssertEqual(result.operationsWritten, written, context)
                XCTAssertEqual(result.requiresFollowUpSync, written == 0, context)
            }
            try await macs[1].sync(folders[1])
            try await macs[1].installAudio(from: folders[1])
            XCTAssertEqual(macs[1].parts(of: recordID)?.audio, audio, context)
        }
    }

    /// Turning audio sync off and on again changes nothing for a recording that was already sent.
    @MainActor
    func testTurningAudioSyncOffKeepsWhatWasSent() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioOffLater")
        defer { TestSupport.remove(folder) }
        let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
        defer { macs.forEach { $0.remove() } }
        let recordID = UUID()
        try Self.addRecordWithAllParts(recordID, to: macs[0])
        try await Self.syncUntilQuiet(macs, folder)

        for isOn in [false, true] {
            macs[0].preferences.isAudioEnabled = isOn
            for mac in macs {
                let result = try await mac.sync(folder)
                XCTAssertEqual(result.operationsWritten, 0, "audio sync on \(isOn)")
                XCTAssertEqual(result.mutationsApplied, 0, "audio sync on \(isOn)")
            }
            XCTAssertEqual(Self.assetFiles(in: folder).count, 1)
            XCTAssertEqual(macs[0].historyService.record(withID: recordID)?.historySyncAudioEligible, true)
        }

        // A file the folder lost only comes back with audio sync on.
        try FileManager.default.removeItem(at: Self.assetsURL(in: folder))
        for isOn in [false, true] {
            macs[0].preferences.isAudioEnabled = isOn
            for _ in 1...2 {
                let result = try await macs[0].sync(folder)
                XCTAssertEqual(result.operationsWritten, 0, "audio sync on \(isOn)")
            }
            XCTAssertEqual(Self.assetFiles(in: folder).count, isOn ? 1 : 0)
        }
    }

    /// A device without a copy sent the audio again while its file was missing. A Mac that takes
    /// over this version has nothing to send, but it has the recording.
    @MainActor
    func testRecordingMissingForAudioAnotherDeviceSentIsPutBack() async throws {
        for cause in [nil, .fileUnreadable, .fileChanged] as [MissingAudio?] {
            let context = String(describing: cause)
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioOfOthers")
            defer { TestSupport.remove(folder) }
            let macs = try ["origin", "silent", "other"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let (origin, silent, other) = (macs[0], macs[1], macs[2])
            silent.preferences.isAudioEnabled = false
            let recordID = UUID()
            try Self.addRecordWithAllParts(recordID, to: origin)
            let audio = try XCTUnwrap(origin.parts(of: recordID)?.audio)
            try await Self.syncUntilQuiet(macs, folder)

            try origin.delete(recordID)
            try await origin.sync(folder)
            try FileManager.default.removeItem(at: Self.assetsURL(in: folder))
            try cause?.begin(recordID, on: other)
            try Self.edit(recordID, on: silent)
            for _ in 1...2 { try await silent.sync(folder) }
            let received = try XCTUnwrap(Self.publishedOperations(in: folder).last {
                $0.deviceId == "silent" && $0.historyComponent == .audio
            })

            for _ in 1...3 {
                let result = try await other.sync(folder)
                XCTAssertEqual(result.operationsWritten, 0, context)
                XCTAssertFalse(result.requiresFollowUpSync, context)
                XCTAssertEqual(Self.assetFiles(in: folder).count, cause == nil ? 1 : 0, context)
            }
            XCTAssertEqual(try other.receivedAudio(of: recordID)?.updatedAt, received.updatedAt, context)
            if let cause {
                try cause.end(recordID, on: other, audio: audio)
                let result = try await other.sync(folder)
                XCTAssertEqual(result.operationsWritten, 0, context)
            }

            try await origin.sync(folder)
            try await origin.installAudio(from: folder)
            XCTAssertEqual(origin.parts(of: recordID)?.audio, audio, context)
        }
    }

    /// Nobody would remove the file again. The deletion can arrive in the same pass, and earlier
    /// versions could bring a deleted record back on one Mac.
    @MainActor
    func testRecordingOfADeletedRecordIsNotPutBack() async throws {
        for situation in ["unchanged audio", "starts over", "came back"] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletedAudio")
            defer { TestSupport.remove(folder) }
            let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let (origin, other) = (macs[0], macs[1])
            let recordID = UUID()
            try Self.addRecordWithAllParts(recordID, to: origin)
            let audio = try XCTUnwrap(origin.parts(of: recordID)?.audio)
            try await Self.syncUntilQuiet(macs, folder)
            let operations = try Self.publishedOperations(in: folder)

            try origin.delete(recordID)
            try await origin.sync(folder)
            try FileManager.default.removeItem(at: Self.assetsURL(in: folder))
            if situation == "starts over" { other.forgetFolder() }
            if situation == "came back" {
                try await other.sync(folder)
                XCTAssertNil(other.parts(of: recordID))
                try other.store.apply(operations.compactMap { $0.historyContent.map { .upsertHistoryContent($0) } })
                try other.store.apply(operations.compactMap { $0.historyAudio.map { .upsertHistoryAudio($0) } })
                try MissingAudio.neverInstalled.end(recordID, on: other, audio: audio)
            }
            for _ in 1...3 { try await other.sync(folder) }

            XCTAssertEqual(Self.assetFiles(in: folder), [], situation)
            XCTAssertEqual(other.parts(of: recordID)?.audio, situation == "came back" ? audio : nil, situation)
        }
    }

    /// Nobody would remove the file again. The text of the record was sent, so another device can
    /// have deleted it, also with a date that holds the deletion back.
    @MainActor
    func testRecordingMadeHereWaitsForTheDeletionOfItsRecord() async throws {
        for isHeldBack in [false, true] {
            for syncing in ["origin", "other"] {
                let context = "held back \(isHeldBack), \(syncing)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletedOwnAudio")
                defer { TestSupport.remove(folder) }
                let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
                defer { macs.forEach { $0.remove() } }
                let recordID = UUID()
                try Self.addRecordWithAllParts(recordID, to: macs[0])
                try await Self.syncUntilQuiet(macs, folder)
                let mac = syncing == "origin" ? macs[0] : macs[1]

                try FileManager.default.removeItem(at: Self.assetsURL(in: folder))
                let deletedAt = isHeldBack ? Self.minutesAgo(-60) : Date()
                try Self.writeOperation(.deleteHistory(
                    recordID: recordID, generation: "history-v1", deviceId: "peer", deletedAt: deletedAt
                ), to: folder)
                for _ in 1...2 {
                    let result = try await mac.sync(folder)
                    XCTAssertEqual(result.operationsWritten, 0, context)
                    XCTAssertFalse(result.requiresFollowUpSync, context)
                    XCTAssertEqual(mac.parts(of: recordID) == nil, !isHeldBack, context)
                    XCTAssertEqual(Self.assetFiles(in: folder), [], context)
                }
                try await mac.sync(folder, at: deletedAt.addingTimeInterval(1))
                XCTAssertNil(mac.parts(of: recordID), context)
                XCTAssertEqual(Self.assetFiles(in: folder), [], context)
            }
        }
    }

    /// The file alone goes back. What describes it was sent before.
    @MainActor
    func testMissingRecordingMadeHereIsPutBack() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOwnAudio")
        defer { TestSupport.remove(folder) }
        let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
        defer { macs.forEach { $0.remove() } }
        let (origin, other) = (macs[0], macs[1])
        let recordID = UUID()
        try Self.addRecordWithAllParts(recordID, to: origin)
        let audio = try XCTUnwrap(origin.parts(of: recordID)?.audio)

        // A new record is sent at once with its recording.
        let first = try await origin.sync(folder)
        XCTAssertEqual(first.operationsWritten, 5)
        XCTAssertFalse(first.requiresFollowUpSync)
        XCTAssertEqual(Self.assetFiles(in: folder).count, 1)
        try FileManager.default.removeItem(at: Self.assetsURL(in: folder))

        // A copy that fails is reported and tried again.
        try Data().write(to: Self.assetsURL(in: folder))
        let failed = try await origin.sync(folder)
        XCTAssertEqual(failed.diagnostics.map(\.kind), [.audioTransferFailed])
        XCTAssertFalse(failed.requiresFollowUpSync)
        try FileManager.default.removeItem(at: Self.assetsURL(in: folder))
        for _ in 1...2 {
            let result = try await origin.sync(folder)
            XCTAssertEqual(result.operationsWritten, 0)
            XCTAssertFalse(result.requiresFollowUpSync)
            XCTAssertEqual(result.diagnostics, [])
            XCTAssertEqual(Self.assetFiles(in: folder).count, 1)
        }
        try await other.sync(folder)
        try await other.installAudio(from: folder)
        XCTAssertEqual(other.parts(of: recordID)?.audio, audio)
    }

    /// The text was sent while the recording could not be read. The recording follows with its
    /// file, first the file.
    @MainActor
    func testRecordingMadeHereFollowsItsText() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioAfterText")
        defer { TestSupport.remove(folder) }
        let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
        defer { macs.forEach { $0.remove() } }
        let recordID = UUID()
        try Self.addRecordWithAllParts(recordID, to: macs[0])
        let audio = try XCTUnwrap(macs[0].parts(of: recordID)?.audio)
        let record = try XCTUnwrap(macs[0].historyService.record(withID: recordID))
        let file = try XCTUnwrap(macs[0].historyService.audioFileURL(for: record))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let withoutAudio = try await macs[0].sync(folder)
        XCTAssertEqual(withoutAudio.operationsWritten, 4)
        XCTAssertEqual(withoutAudio.diagnostics.map(\.kind), [.audioTransferFailed])

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        for written in [0, 1, 0] {
            let hadFile = !Self.assetFiles(in: folder).isEmpty
            let result = try await macs[0].sync(folder)
            XCTAssertEqual(result.operationsWritten, written)
            XCTAssertEqual(result.requiresFollowUpSync, !hadFile)
            XCTAssertEqual(Self.assetFiles(in: folder).count, 1)
        }
        try await macs[1].sync(folder)
        try await macs[1].installAudio(from: folder)
        XCTAssertEqual(macs[1].parts(of: recordID)?.audio, audio)
    }

    /// While the folder has the recording, the copy here does not matter.
    @MainActor
    func testRecordingInTheFolderIsLeftAlone() async throws {
        for isSentAgain in [false, true] {
            let context = "sent again \(isSentAgain)"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncPresentAudio")
            defer { TestSupport.remove(folder) }
            let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let (origin, other) = (macs[0], macs[1])
            let recordID = UUID()
            try Self.addRecordWithAllParts(recordID, to: origin)
            let audio = try XCTUnwrap(origin.parts(of: recordID)?.audio)
            try await Self.syncUntilQuiet(macs, folder)
            let file = try XCTUnwrap(Self.assetFiles(in: folder).first)
            func fileNumber() throws -> Int? {
                try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
            }
            let number = try fileNumber()

            if isSentAgain {
                try origin.delete(recordID)
                try await origin.sync(folder)
            }
            try MissingAudio.fileChanged.begin(recordID, on: other)
            try Self.edit(recordID, on: other)
            for written in [1, isSentAgain ? 4 : 0, 0] {
                let result = try await other.sync(folder)
                XCTAssertEqual(result.operationsWritten, written, context)
            }

            XCTAssertEqual(Self.assetFiles(in: folder), [file], context)
            XCTAssertEqual(try fileNumber(), number, context)
            XCTAssertEqual(try Data(contentsOf: file), audio, context)
        }
    }

    /// Only the recording of the deleted record goes. Records are changed in the order of their IDs,
    /// so the new one arrives once after and once before the deletion.
    @MainActor
    func testRecordingArrivingWithTheDeletionOfAnotherOneStays() async throws {
        let recordIDs = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        for (deletedID, newID) in [(recordIDs[0], recordIDs[1]), (recordIDs[1], recordIDs[0])] {
            let context = "deletion first \(deletedID == recordIDs[0])"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncArrivingAudio")
            defer { TestSupport.remove(folder) }
            let macs = try ["origin", "unused"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let (origin, receiver) = (macs[0], macs[1])
            let controller = try receiver.controller(for: folder)
            defer { controller.deactivate() }
            await controller.initialSyncTask?.value
            try Self.addRecordWithAllParts(deletedID, to: origin)
            try await origin.sync(folder)
            await controller.syncNow()
            XCTAssertNotNil(receiver.parts(of: deletedID)?.audio, context)

            try origin.delete(deletedID)
            try Self.addRecordWithAllParts(newID, to: origin)
            let audio = try XCTUnwrap(origin.parts(of: newID)?.audio)
            try await origin.sync(folder)
            XCTAssertNotNil(receiver.parts(of: deletedID), context)
            XCTAssertNil(receiver.parts(of: newID), context)
            await controller.syncNow()

            XCTAssertNil(controller.errorMessage, context)
            XCTAssertNil(receiver.parts(of: deletedID), context)
            XCTAssertEqual(receiver.parts(of: newID)?.text, "Original", context)
            XCTAssertEqual(receiver.parts(of: newID)?.audio, audio, context)
            XCTAssertEqual(try receiver.audioFileNames(), ["\(newID.uuidString.lowercased()).wav"], context)
            let record = try XCTUnwrap(receiver.historyService.record(withID: newID))
            let file = try AVAudioFile(forReading: XCTUnwrap(receiver.historyService.audioFileURL(for: record)))
            XCTAssertEqual(file.length, 3, context)
        }
    }

    /// The folder still has the recording. A check for changes skips a folder that has not changed,
    /// so the copy comes back with the next complete pass, which any change here starts too.
    @MainActor
    func testLostCopyOfAReceivedRecordingComesBack() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncLostAudio")
        defer { TestSupport.remove(folder) }
        let macs = try ["origin", "unused"].map { try HistoryMac(deviceId: $0) }
        defer { macs.forEach { $0.remove() } }
        let (origin, receiver) = (macs[0], macs[1])
        let recordID = UUID()
        try Self.addRecordWithAllParts(recordID, to: origin)
        let audio = try XCTUnwrap(origin.parts(of: recordID)?.audio)
        try await origin.sync(folder)
        let controller = try receiver.controller(for: folder)
        defer { controller.deactivate() }
        await controller.initialSyncTask?.value
        for _ in 1...2 { await controller.syncNow() }
        XCTAssertEqual(receiver.parts(of: recordID)?.audio, audio)

        try MissingAudio.fileGone.begin(recordID, on: receiver)
        let foundChanges = await controller.syncIfNeeded()
        XCTAssertFalse(foundChanges)
        XCTAssertEqual(receiver.parts(of: recordID)?.text, "Original")
        XCTAssertNil(receiver.parts(of: recordID)?.audio)

        await controller.syncNow()
        XCTAssertEqual(receiver.parts(of: recordID)?.audio, audio)
    }

    /// The folder can deliver the file after everything else. Until then every check tries again.
    @MainActor
    func testReceivedRecordingFollowsWhenItsFileArrivesLater() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncLateAudio")
        defer { TestSupport.remove(folder) }
        let macs = try ["origin", "unused"].map { try HistoryMac(deviceId: $0) }
        defer { macs.forEach { $0.remove() } }
        let (origin, receiver) = (macs[0], macs[1])
        let recordID = UUID()
        try Self.addRecordWithAllParts(recordID, to: origin)
        let audio = try XCTUnwrap(origin.parts(of: recordID)?.audio)
        try await origin.sync(folder)
        let assets = Self.assetsURL(in: folder)
        let undelivered = folder.appendingPathComponent("undelivered")
        try FileManager.default.moveItem(at: assets, to: undelivered)

        let controller = try receiver.controller(for: folder)
        defer { controller.deactivate() }
        await controller.initialSyncTask?.value
        XCTAssertEqual(receiver.parts(of: recordID)?.text, "Original")
        XCTAssertNil(receiver.parts(of: recordID)?.audio)

        try FileManager.default.moveItem(at: undelivered, to: assets)
        await controller.syncIfNeeded()
        XCTAssertEqual(receiver.parts(of: recordID)?.audio, audio)
    }

    /// A copy that can never be used must not be read in every sync.
    @MainActor
    func testUnusableCopyOfAMissingRecordingIsHashedOnce() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioCopyDigest")
        defer { TestSupport.remove(folder) }
        let macs = try ["origin", "other"].map { try HistoryMac(deviceId: $0) }
        defer { macs.forEach { $0.remove() } }
        let recordID = UUID()
        try Self.addRecordWithAllParts(recordID, to: macs[0])
        let audio = try XCTUnwrap(macs[0].parts(of: recordID)?.audio)
        try await Self.syncUntilQuiet(macs, folder)
        try FileManager.default.removeItem(at: Self.assetsURL(in: folder))
        let record = try XCTUnwrap(macs[1].historyService.record(withID: recordID))
        let copy = try XCTUnwrap(macs[1].historyService.audioFileURL(for: record))
        let date = Self.minutesAgo(5)
        // Size and date stay the same, so only reading the copy could tell the difference.
        func writeCopy(_ data: Data) throws {
            try data.write(to: copy)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: copy.path)
        }
        let cache = CloudFolderSyncCache()

        try writeCopy(Data(count: audio.count))
        try await macs[1].sync(folder, cache: cache)
        try writeCopy(audio)
        try await macs[1].sync(folder, cache: cache)
        XCTAssertEqual(Self.assetFiles(in: folder), [])

        try await macs[1].sync(folder)
        XCTAssertEqual(try Self.assetFiles(in: folder).map { try Data(contentsOf: $0) }, [audio])
    }

    // MARK: - Files in any order

    /// A cloud folder delivers files in any order. The other parts of a record wait for its text.
    @MainActor
    func testPartsOfARecordArriveInAnyOrder() async throws {
        let components: [UserDataSyncHistoryComponent] = [.content, .inbox, .audio]
        for deviceId in ["a", "z"] {
            for inboxOffset: TimeInterval in [0, 60] {
                for first in components {
                    for second in components where second != first {
                        for savesState in [true, false] {
                            let third = try XCTUnwrap(components.first { $0 != first && $0 != second })
                            let order = [first, second, third]
                            let context = "\(order.map(\.rawValue)), Mac \(deviceId), inbox +\(inboxOffset), saved: \(savesState)"
                            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAnyOrder")
                            defer { TestSupport.remove(folder) }
                            let mac = try HistoryMac(deviceId: deviceId)
                            defer { mac.remove() }
                            let recordID = UUID()
                            let date = Self.minutesAgo(10)
                            for (index, component) in order.enumerated() {
                                try Self.writeOperation(Self.peerHistoryChange(
                                    component, recordID: recordID, text: "Text", updatedAt: component == .inbox
                                        ? date.addingTimeInterval(inboxOffset) : date,
                                    deviceId: "m"
                                ), to: folder)
                                // The app can quit after the changes were applied, before the state is saved.
                                let result = try await mac.sync(folder, savesState: savesState)
                                XCTAssertFalse(result.requiresFollowUpSync, context)
                                let hasText = order.prefix(index + 1).contains(.content)
                                XCTAssertEqual(mac.historyService.allRecords().map(\.finalText), hasText ? ["Text"] : [], context)
                            }
                            for _ in 1...2 { try await mac.sync(folder) }

                            let record = mac.historyService.record(withID: recordID)
                            XCTAssertEqual(record?.finalText, "Text", context)
                            XCTAssertEqual(record?.inboxState, .open, context)
                            XCTAssertNotNil(record?.remoteAudioRelativePath, context)
                            XCTAssertFalse(try Self.publishedOperations(in: folder).contains {
                                $0.historyContent?.finalText.isEmpty == true
                            }, context)
                        }
                    }
                }
            }
        }
    }

    /// Earlier versions added an empty record for a part that arrived before its text.
    @MainActor
    func testEmptyRecordOfAnEarlierVersionGetsItsTextAndIsNeverSent() async throws {
        for (hasText, isDeleted) in [(true, false), (false, false), (true, true)] {
            let context = "text: \(hasText), deleted: \(isDeleted)"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncEmptyRecord")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let mac = try HistoryMac(deviceId: "z")
            defer { mac.remove() }
            var changes = [
                Self.peerHistoryChange(.inbox, recordID: recordID, updatedAt: Self.minutesAgo(5)),
                Self.peerHistoryChange(.audio, recordID: recordID, updatedAt: Self.minutesAgo(10)),
            ]
            if hasText {
                changes.append(Self.peerHistoryChange(.content, recordID: recordID, text: "Text", updatedAt: Self.minutesAgo(10)))
            }
            for change in changes { try Self.writeOperation(change, to: folder) }
            try mac.addEmptyRecord(recordID, from: Self.minutesAgo(5), appliedOperationIDs: changes.map(\.operationId))
            if isDeleted {
                try Self.writeOperation(.deleteHistory(
                    recordID: recordID, generation: "history-v1", deviceId: "peer", deletedAt: Self.minutesAgo(1)
                ), to: folder)
            }

            for _ in 1...3 { try await mac.sync(folder) }

            let record = mac.historyService.record(withID: recordID)
            if isDeleted {
                XCTAssertNil(record, context)
            } else {
                XCTAssertEqual(record?.finalText, hasText ? "Text" : "", context)
                XCTAssertEqual(record?.inboxState, .open, context)
                if hasText { XCTAssertNotNil(record?.remoteAudioRelativePath, context) }
            }
            XCTAssertFalse(try Self.publishedOperations(in: folder).contains { $0.deviceId == "z" }, context)
        }
    }

    // MARK: - Recordings without a text

    /// Why a content has no text. Only the first kind is taken over.
    private enum MissingText: CaseIterable { case failed, unfinished, placeholder }

    private static func withoutText(
        _ recordID: UUID, _ kind: MissingText = .failed, at date: Date, renderedDocument: String? = nil,
        deviceId: String = "phone"
    ) -> CloudFolderSyncOperation {
        .upsertHistory(
            itemID: UserDataSyncIdentity.historyItemID(recordID: recordID), component: .content,
            generation: "history-v1", deviceId: deviceId, content: UserDataSyncHistoryContentV1(
                recordID: recordID, createdAt: Self.date(0), updatedAt: date, originDeviceID: "phone-origin",
                originPlatform: "iOS", source: "keyboard",
                processingState: kind == .unfinished ? "transcribing" : "failed", rawTranscript: "", finalText: "",
                renderedDocument: renderedDocument, durationSeconds: 4,
                engineDisplayName: kind == .placeholder ? "remote" : "Apple Speech"
            )
        )
    }

    /// The content on a device that only compares the dates, as earlier versions do.
    private static func newestContent(in folder: URL) throws -> CloudFolderSyncOperation? {
        try publishedOperations(in: folder).filter { $0.historyContent != nil }
            .max { ($0.updatedAt, $0.deviceId) < ($1.updatedAt, $1.deviceId) }
    }

    private static func newestText(in folder: URL) throws -> String? {
        try newestContent(in: folder)?.historyContent?.finalText
    }

    private enum Arrival: CaseIterable { case first, together, last }

    @MainActor
    func testContentWithoutATextNeverReplacesOne() async throws {
        for kind in MissingText.allCases {
            for arrival in Arrival.allCases {
                // With the same date, earlier versions compare the device IDs.
                for (sender, minutesLater) in [("a", 10), ("z", 10), ("a", 0), ("z", 0)] as [(String, Double)] {
                    let context = "\(kind) \(arrival), from \(sender), \(minutesLater) minutes later"
                    let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMissingText")
                    defer { TestSupport.remove(folder) }
                    let recordID = UUID()
                    let date = Self.minutesAgo(20)
                    let text = Self.peerHistoryChange(.content, recordID: recordID, text: "Text", updatedAt: date)
                    let inbox = Self.peerHistoryChange(.inbox, recordID: recordID, updatedAt: date)
                    let newer = Self.withoutText(
                        recordID, kind, at: date.addingTimeInterval(minutesLater * 60), deviceId: sender
                    )
                    // Both Macs learn of it before one of them has reacted.
                    let macs = try ["mac-a", "mac-b"].map(HistoryMac.init)
                    defer { macs.forEach { $0.remove() } }
                    let deliveries = switch arrival {
                    case .first: [[newer, inbox], [text]]
                    case .together: [[text, inbox, newer]]
                    case .last: [[text, inbox], [newer]]
                    }
                    for operations in deliveries {
                        for operation in operations { try Self.writeOperation(operation, to: folder) }
                        for mac in macs { try await mac.sync(folder) }
                    }
                    for mac in macs { XCTAssertEqual(mac.parts(of: recordID)?.text, "Text", context) }
                    try await Self.syncAll(macs, folder)

                    for mac in macs {
                        XCTAssertEqual(mac.parts(of: recordID)?.text, "Text", context)
                        XCTAssertEqual(mac.parts(of: recordID)?.inbox, "open", context)
                    }
                    let newest = try XCTUnwrap(Self.newestContent(in: folder), context)
                    XCTAssertEqual(newest.historyContent?.finalText, "Text", context)
                    let sent = try Self.publishedOperations(in: folder).first { $0.operationId == newer.operationId }
                    let emptyDate = try XCTUnwrap(sent, context).updatedAt
                    XCTAssertEqual(newest.updatedAt.timeIntervalSince(emptyDate), 0.001, accuracy: 0.0001, context)
                }
            }
        }
    }

    /// Earlier versions took the newer content over and counted both as applied.
    @MainActor
    func testTextLostToAContentWithoutOneComesBack() async throws {
        for kind in MissingText.allCases {
            for hasEveryMacLostIt in [false, true] {
                let context = "\(kind), every Mac \(hasEveryMacLostIt)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncLostText")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let macs = try await Self.macsSharingARecord(recordID, in: folder)
                defer { macs.forEach { $0.remove() } }
                let newer = Self.withoutText(recordID, kind, at: Self.minutesAgo(10))
                try Self.writeOperation(newer, to: folder)
                for mac in macs where mac === macs[0] || hasEveryMacLostIt { try mac.replaceText(with: newer) }

                try await Self.syncAll(macs, folder)

                for mac in macs { XCTAssertEqual(mac.parts(of: recordID)?.text, "Original", context) }
                XCTAssertEqual(try Self.newestText(in: folder), "Original", context)
            }
        }
    }

    /// Held back for its date, it does not change anything yet.
    @MainActor
    func testContentWithoutATextDatedAheadWaits() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMissingTextAhead")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let macs = try await Self.macsSharingARecord(recordID, in: folder)
        defer { macs.forEach { $0.remove() } }
        let date = Self.minutesAgo(-60)
        try Self.writeOperation(Self.withoutText(recordID, at: date), to: folder)
        let operations = try Self.publishedOperations(in: folder).count

        try await Self.syncAll(macs, folder)
        XCTAssertEqual(try Self.publishedOperations(in: folder).count, operations)
        try await Self.syncAll(macs, folder, at: date.addingTimeInterval(60))

        for mac in macs { XCTAssertEqual(mac.parts(of: recordID)?.text, "Original") }
        XCTAssertEqual(try Self.newestText(in: folder), "Original")
    }

    /// Somebody can delete the final text. The transcript is still there, so this is an edit.
    @MainActor
    func testRemovedFinalTextReachesOtherDevices() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRemovedFinalText")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let macs = try await Self.macsSharingARecord(recordID, in: folder)
        defer { macs.forEach { $0.remove() } }
        macs[0].historyService.updateRecord(
            try XCTUnwrap(macs[0].historyService.record(withID: recordID)), finalText: ""
        )

        try await Self.syncAll(macs, folder)

        for mac in macs {
            XCTAssertEqual(mac.historyService.record(withID: recordID)?.finalText, "")
            XCTAssertEqual(mac.historyService.record(withID: recordID)?.rawText, "Original")
        }
    }

    /// History shows the rendered document instead of the final text, so it is a text as well.
    @MainActor
    func testRenderedDocumentAloneIsAText() async throws {
        for kind in MissingText.allCases {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRenderedDocument")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let macs = try ["mac-a", "mac-b"].map(HistoryMac.init)
            defer { macs.forEach { $0.remove() } }
            try Self.writeOperation(
                Self.withoutText(recordID, kind, at: Self.minutesAgo(20), renderedDocument: "Rendered"), to: folder
            )
            try await Self.syncAll(macs, folder)
            for operation in [
                Self.withoutText(recordID, at: Self.minutesAgo(10)),
                Self.withoutText(recordID, .unfinished, at: Self.minutesAgo(5), renderedDocument: ""),
            ] { try Self.writeOperation(operation, to: folder) }

            try await Self.syncAll(macs, folder)

            for mac in macs {
                XCTAssertEqual(mac.historyService.record(withID: recordID)?.renderedDocument, "Rendered", "\(kind)")
            }
            let sent = try Self.publishedOperations(in: folder).filter { $0.deviceId.hasPrefix("mac") }
                .compactMap(\.historyContent?.renderedDocument)
            XCTAssertEqual(Set(sent), ["Rendered"], "\(kind)")
        }
    }

    @MainActor
    func testFailedRecordingIsAddedWithItsOtherParts() async throws {
        for textComesLast in [false, true] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncFailedRecording")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let mac = try HistoryMac(deviceId: "mac")
            defer { mac.remove() }
            let date = Self.minutesAgo(10)
            let operations = [Self.withoutText(recordID, at: date)] + [.inbox, .audio].map {
                Self.peerHistoryChange($0, recordID: recordID, updatedAt: date, deviceId: "phone")
            }
            for operation in textComesLast ? operations.reversed() : operations {
                try Self.writeOperation(operation, to: folder)
                try await mac.sync(folder)
            }

            let record = try XCTUnwrap(mac.historyService.record(withID: recordID))
            XCTAssertEqual(record.finalText, "")
            XCTAssertEqual(record.engineUsed, "Apple Speech")
            XCTAssertEqual(record.processingState, .failed)
            XCTAssertEqual(record.inboxState, .open)
            XCTAssertNotNil(record.remoteAudioRelativePath)
            XCTAssertEqual(mac.historyService.allRecords().count, 1)
        }
    }

    /// Earlier iOS versions send recordings they are still transcribing. Earlier Macs added them.
    @MainActor
    func testUnfinishedRecordingWaitsForItsTextOrItsFailure() async throws {
        for isKnownFromBefore in [false, true] {
            for text in ["Text", ""] {
                let context = "known \(isKnownFromBefore), text \(text)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncUnfinished")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let mac = try HistoryMac(deviceId: "mac")
                defer { mac.remove() }
                let date = Self.minutesAgo(20)
                let operations = [Self.withoutText(recordID, .unfinished, at: date)] + [.inbox, .audio].map {
                    Self.peerHistoryChange($0, recordID: recordID, updatedAt: date, deviceId: "phone")
                }
                for operation in operations { try Self.writeOperation(operation, to: folder) }
                if isKnownFromBefore {
                    try mac.addEmptyRecord(
                        recordID, from: date, appliedOperationIDs: operations.map(\.operationId),
                        engine: "Apple Speech", processingState: .transcribing
                    )
                }
                try await Self.syncAll([mac], folder)
                XCTAssertEqual(mac.historyService.allRecords().count, isKnownFromBefore ? 1 : 0, context)

                try Self.writeOperation(
                    text.isEmpty ? Self.withoutText(recordID, at: Self.minutesAgo(10)) : Self.peerHistoryChange(
                        .content, recordID: recordID, text: text, updatedAt: Self.minutesAgo(10), deviceId: "phone"
                    ), to: folder
                )
                try await Self.syncAll([mac], folder)

                let record = try XCTUnwrap(mac.historyService.record(withID: recordID), context)
                XCTAssertEqual(record.finalText, text, context)
                XCTAssertEqual(record.processingState, text.isEmpty ? .failed : .ready, context)
                XCTAssertEqual(record.inboxState, .open, context)
                XCTAssertNotNil(record.remoteAudioRelativePath, context)
                XCTAssertFalse(try Self.publishedOperations(in: folder).contains { $0.deviceId == "mac" }, context)
            }
        }
    }

    /// The text was written before the deletion and the other content after it.
    @MainActor
    func testContentWithoutATextDoesNotKeepADeletedRecord() async throws {
        enum Event { case text, deletion, newer }
        for kind in [MissingText.failed, .unfinished] {
            for (events, expected) in [
                ([[.text], [.deletion], [.newer]], nil),
                ([[.text], [.newer, .deletion]], nil),
                ([[.deletion], [.text], [.newer]], nil),
                ([[.deletion], [.newer], [.text]], nil),
                ([[.newer], [.deletion], [.text]], nil),
                ([[.text, .deletion, .newer]], nil),
                ([[.newer], [.deletion]], nil),
                ([[.deletion], [.newer]], nil),
                // The Macs do not know of the deletion yet when they date the text after the
                // newer content.
                ([[.text], [.newer], [.deletion]], "Text"),
            ] as [([[Event]], String?)] {
                let context = "\(kind) \(events)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMissingTextDeletion")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                try Self.writeOperation(
                    Self.peerHistoryChange(.inbox, recordID: recordID, updatedAt: Self.minutesAgo(30)), to: folder
                )
                let macs = try ["mac-a", "mac-b"].map(HistoryMac.init)
                defer { macs.forEach { $0.remove() } }
                for delivery in events {
                    for event in delivery {
                        let operation: CloudFolderSyncOperation = switch event {
                        case .text:
                            Self.peerHistoryChange(
                                .content, recordID: recordID, text: "Text", updatedAt: Self.minutesAgo(30)
                            )
                        case .deletion:
                            .deleteHistory(
                                recordID: recordID, generation: "history-v1", deviceId: "peer",
                                deletedAt: Self.minutesAgo(20)
                            )
                        case .newer:
                            Self.withoutText(recordID, kind, at: Self.minutesAgo(10))
                        }
                        try Self.writeOperation(operation, to: folder)
                    }
                    for mac in macs { try await mac.sync(folder) }
                }
                let newMac = try HistoryMac(deviceId: "new")
                defer { newMac.remove() }
                try await Self.syncAll(macs + [newMac], folder)

                for mac in macs + [newMac] { XCTAssertEqual(mac.parts(of: recordID)?.text, expected, context) }
            }
        }
    }

    /// A Mac that no longer has the record does not send the text again, so its file has to stay.
    @MainActor
    func testTextIsNotSupersededByAContentWithoutOne() async throws {
        for kind in MissingText.allCases {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMissingTextRetention")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let operations = [
                Self.peerHistoryChange(
                    .content, recordID: recordID, text: "Text", updatedAt: Self.date(10), deviceId: "mac"
                ),
                Self.withoutText(recordID, kind, at: Self.date(20)),
            ]
            for operation in operations { try Self.writeOperation(operation, to: folder) }
            var state = CloudFolderSyncState(deviceId: "mac", appliedOperationIDs: Set(operations.map(\.operationId)))

            for days: TimeInterval in [91, 92] {
                _ = try await Self.sync(folder, InMemoryUserDataSyncStore(), &state, at: days * 24 * 60 * 60)
            }

            XCTAssertEqual(Self.operationFiles(folder: folder, deviceId: "mac").count, 1, "\(kind)")
        }
    }

    /// The record changes here while the pass runs, so the part from the folder waits. The older
    /// one here must not get the later date in the meantime, or it would win.
    @MainActor
    func testDatesAreNotRaisedWhileAPartFromTheFolderWaits() async throws {
        for raisedPart in [UserDataSyncHistoryComponent.content, .inbox] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRaiseWhileRunning")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let macs = try await Self.macsSharingARecord(recordID, in: folder)
            defer { macs.forEach { $0.remove() } }
            if raisedPart == .content {
                try Self.writeOperation(Self.withoutText(recordID, at: Self.minutesAgo(5)), to: folder)
            } else {
                try Self.writeOperation(.deleteHistory(
                    recordID: recordID, generation: "history-v1", deviceId: "peer", deletedAt: Self.minutesAgo(5)
                ), to: folder)
                for mac in macs {
                    mac.historyService.updateRecord(
                        try XCTUnwrap(mac.historyService.record(withID: recordID)), finalText: "Newer"
                    )
                }
            }
            try Self.writeOperation(Self.peerHistoryChange(
                raisedPart, recordID: recordID, text: "Newer", inboxState: "completed", updatedAt: Self.minutesAgo(10)
            ), to: folder)

            let mac = macs[0]
            try await mac.sync(folder) {
                await MainActor.run {
                    guard let record = mac.historyService.record(withID: recordID) else {
                        return XCTFail("The record is missing")
                    }
                    if raisedPart == .content {
                        mac.historyService.completeInbox(record)
                    } else {
                        mac.historyService.updateRecord(record, finalText: "Newer still")
                    }
                }
            }
            try await Self.syncAll(macs, folder)

            for mac in macs {
                XCTAssertEqual(
                    mac.parts(of: recordID)?.text, raisedPart == .content ? "Newer" : "Newer still", raisedPart.rawValue
                )
                XCTAssertEqual(mac.parts(of: recordID)?.inbox, "completed", raisedPart.rawValue)
            }
        }
    }

    @MainActor
    func testTwoSimulatedDevicesShareAppendOnlyOperations() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncTwoDevices")
        defer { TestSupport.remove(folder) }

        let firstEntry = Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(10))
        let deviceAStore = InMemoryUserDataSyncStore(dictionaryEntries: [firstEntry])
        let deviceBStore = InMemoryUserDataSyncStore()
        var deviceAState = CloudFolderSyncState(deviceId: "mac-a")
        var deviceBState = CloudFolderSyncState(deviceId: "mac-b")

        let firstResult = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceAStore,
            state: &deviceAState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        let secondResult = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceBStore,
            state: &deviceBState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )

        XCTAssertEqual(firstResult.operationsWritten, 1)
        XCTAssertEqual(secondResult.mutationsApplied, 1)
        XCTAssertEqual(deviceBStore.dictionaryEntries.map(\.original), ["TypeWhisper"])
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: CloudFolderSyncEngine.packageURL(for: folder)
                    .appendingPathComponent("ops/mac-a", isDirectory: true)
                    .path
            )
        )
    }

    @MainActor
    func testSpeakerSyncGoldenFixturesDecodeAndRoundTrip() throws {
        let recordID = UUID(uuidString: "7F0C2D6E-2B1A-4C59-9B55-0A6F3C1D2E4F")!
        let revision = UUID(uuidString: "C1D9A3B2-5E6F-4A7B-8C9D-0E1F2A3B4C5D")!

        let transcriptOperation: CloudFolderSyncOperation = try Self.decodeFixture("upsert-history-transcript-v1")
        let transcript = try XCTUnwrap(transcriptOperation.historyTranscript)
        XCTAssertEqual(transcriptOperation.historyComponent, .transcript)
        XCTAssertEqual(transcriptOperation.updatedAt, transcript.updatedAt)
        XCTAssertEqual(transcript.recordID, recordID)
        XCTAssertEqual(transcript.revision, revision)
        XCTAssertEqual(transcript.requestedSpeakerCount, 2)
        XCTAssertEqual(transcript.source, .init(kind: "local", engine: "fluidaudio-offline-diarizer", modelVersion: nil))
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S2", nil])
        XCTAssertEqual(transcript.segments.map(\.speakerConfidence), [0.75, nil, nil])
        XCTAssertEqual(transcript.segments.map(\.start), [0, 4.5, 10])
        XCTAssertEqual(transcript.segments[0].text, "Let's start with the budget.")
        XCTAssertTrue(transcript.isValid)
        XCTAssertEqual(CloudFolderSyncEngine.winningOperations(from: [transcriptOperation]).count, 1)

        let speakersOperation: CloudFolderSyncOperation = try Self.decodeFixture("upsert-history-speakers-v1")
        let speakers = try XCTUnwrap(speakersOperation.historySpeakers)
        XCTAssertEqual(speakersOperation.historyComponent, .speakers)
        XCTAssertEqual(speakers.recordID, recordID)
        XCTAssertEqual(speakers.transcriptRevision, revision)
        XCTAssertEqual(speakers.names.map(\.displayName), ["Anna", "Marco"])
        XCTAssertEqual(speakers.names.map(\.speakerID), ["S1", "S2"])
        XCTAssertEqual(speakers.names[0].profileID, UUID(uuidString: "9A8B7C6D-5E4F-4A3B-9C2D-1E0F9A8B7C6D"))
        XCTAssertNil(speakers.names[1].profileID)
        XCTAssertEqual(speakers.names[0].updatedAt, ISO8601DateFormatter().date(from: "2026-09-26T14:10:30Z"))
        // A name without its own date takes the payload's date.
        XCTAssertNil(speakers.names[1].updatedAt)
        XCTAssertEqual(speakers.entries[1].updatedAt, speakers.updatedAt)
        XCTAssertEqual(speakers.cleared, [.init(speakerID: "S3", updatedAt: ISO8601DateFormatter().date(from: "2026-09-26T14:10:35Z")!)])
        XCTAssertTrue(speakers.isValid)
        XCTAssertEqual(CloudFolderSyncEngine.winningOperations(from: [speakersOperation]).count, 1)

        let device: CloudFolderSyncDeviceRecord = try Self.decodeFixture("device-capabilities-v1")
        XCTAssertEqual(device.capabilities, ["history.transcript.v1"])
        XCTAssertTrue(device.syncsSpeakerTranscripts)
        let olderDevice: CloudFolderSyncDeviceRecord = try Self.decodeFixture("device-v1")
        XCTAssertNil(olderDevice.capabilities)
        XCTAssertFalse(olderDevice.syncsSpeakerTranscripts)

        // What this app writes decodes to the same values again.
        for operation in [transcriptOperation, speakersOperation] {
            let data = try Self.entitlementEncoder.encode(operation)
            XCTAssertEqual(try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: data), operation)
        }
        // The local model and the wire payload convert without loss.
        XCTAssertEqual(
            UserDataSyncHistoryTranscriptV1(
                recordID: recordID,
                updatedAt: transcript.updatedAt,
                transcript: transcript.speakerTranscript
            ),
            transcript
        )
        // Converting back writes the payload's date into names that had none.
        let converted = UserDataSyncHistorySpeakersV1(
            recordID: recordID,
            updatedAt: speakers.updatedAt,
            transcriptRevision: revision,
            table: speakers.nameTable(keepingSuggestionsFrom: nil)
        )
        XCTAssertEqual(converted.entries, speakers.entries)
        XCTAssertEqual(converted.cleared, speakers.cleared)
        XCTAssertEqual(converted.updatedAt, speakers.updatedAt)
    }

    func testSpeakerPayloadsWithBadValuesAreNotApplied() throws {
        let transcriptOperation: CloudFolderSyncOperation = try Self.decodeFixture("upsert-history-transcript-v1")
        let speakersOperation: CloudFolderSyncOperation = try Self.decodeFixture("upsert-history-speakers-v1")
        let recordID = try XCTUnwrap(transcriptOperation.historyTranscript?.recordID)
        let revision = try XCTUnwrap(transcriptOperation.historyTranscript?.revision)

        func speakers(_ names: [UserDataSyncHistorySpeakersV1.Name]) throws -> UserDataSyncHistorySpeakersV1 {
            let json = try JSONSerialization.data(withJSONObject: [
                "recordID": recordID.uuidString,
                "updatedAt": "2026-09-26T14:10:40.000Z",
                "transcriptRevision": revision.uuidString,
                "names": names.map { ["speakerID": $0.speakerID, "displayName": $0.displayName] },
            ])
            return try Self.fixtureDecoder.decode(UserDataSyncHistorySpeakersV1.self, from: json)
        }
        XCTAssertFalse(try speakers([.init(speakerID: "X1", displayName: "Anna", profileID: nil)]).isValid)
        XCTAssertFalse(try speakers([.init(speakerID: "S1", displayName: "  ", profileID: nil)]).isValid)
        XCTAssertFalse(try speakers([.init(speakerID: "S1", displayName: String(repeating: "a", count: 101), profileID: nil)]).isValid)
        XCTAssertFalse(try speakers([
            .init(speakerID: "S1", displayName: "Anna", profileID: nil),
            .init(speakerID: "S1", displayName: "Ben", profileID: nil),
        ]).isValid)
        XCTAssertTrue(try speakers([]).isValid)

        // Two payloads in one operation, or a payload for another record, are rejected.
        var mixed = transcriptOperation
        mixed.historySpeakers = speakersOperation.historySpeakers
        XCTAssertTrue(CloudFolderSyncEngine.winningOperations(from: [mixed]).isEmpty)

        let otherItem = try Self.fixtureDecoder.decode(
            CloudFolderSyncOperation.self,
            from: Data(String(
                decoding: try Self.entitlementEncoder.encode(speakersOperation),
                as: UTF8.self
            ).replacingOccurrences(
                of: "history:7f0c2d6e-2b1a-4c59-9b55-0a6f3c1d2e4f",
                with: "history:00000000-0000-4000-8000-000000000001"
            ).utf8)
        )
        XCTAssertTrue(CloudFolderSyncEngine.winningOperations(from: [otherItem]).isEmpty)
    }

    @MainActor
    func testSpeakerTranscriptAndNamesSyncAsIndependentComponents() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSpeakers")
        defer { TestSupport.remove(folder) }

        let recordID = UUID(uuidString: "83600000-0000-4000-8000-0000000000A1")!
        let transcript = UserDataSyncHistoryTranscriptV1(
            recordID: recordID,
            updatedAt: Self.date(10),
            transcript: SpeakerTranscript(source: .localDiarizer, segments: [
                SpeakerTranscriptSegment(text: "Good morning.", start: 0, end: 1, speakerID: "S1"),
                SpeakerTranscriptSegment(text: "Morning.", start: 1, end: 2, speakerID: "S2"),
            ])
        )
        var table = SpeakerNameTable(transcriptRevision: transcript.revision)
        table.setName("Anna", for: "S1")
        table.setName("Guess", for: "S2", profileID: UUID(), isSuggestion: true)
        let base = Self.historyRecord(
            recordID: recordID,
            finalText: "Good morning. Morning.",
            contentUpdatedAt: Self.date(10),
            inboxState: "none",
            inboxUpdatedAt: Self.date(10)
        )
        let phone = InMemoryUserDataSyncStore(historyRecords: [UserDataSyncHistoryRecord(
            content: base.content,
            inbox: base.inbox,
            audio: nil,
            transcript: transcript,
            speakers: UserDataSyncHistorySpeakersV1(
                recordID: recordID,
                updatedAt: Self.date(11),
                transcriptRevision: transcript.revision,
                table: table
            ),
            localAudioFileURL: nil,
            audioEligible: false
        )])
        let mac = InMemoryUserDataSyncStore()
        var phoneState = CloudFolderSyncState(deviceId: "ios-phone")
        var macState = CloudFolderSyncState(deviceId: "mac-main")
        func sync(_ store: InMemoryUserDataSyncStore, _ state: inout CloudFolderSyncState, at seconds: TimeInterval) async throws -> CloudFolderSyncResult {
            try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: store,
                state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(seconds)
            )
        }

        let exported = try await sync(phone, &phoneState, at: 20)
        let imported = try await sync(mac, &macState, at: 30)

        XCTAssertEqual(exported.operationsWritten, 4)
        XCTAssertEqual(imported.mutationsApplied, 4)
        XCTAssertEqual(mac.historyRecords.first?.transcript, transcript)
        // The suggestion stays on the phone; only the confirmed name arrives.
        XCTAssertEqual(mac.historyRecords.first?.speakers?.names.map(\.displayName), ["Anna"])
        XCTAssertEqual(
            mac.appliedMutations.suffix(2).map { mutation -> String in
                switch mutation {
                case .upsertHistoryTranscript: "transcript"
                case .upsertHistorySpeakers: "speakers"
                default: "other"
                }
            },
            ["transcript", "speakers"]
        )
        let idle = try await sync(phone, &phoneState, at: 35)
        XCTAssertEqual(idle.operationsWritten, 0)

        // Renaming on the Mac uploads the names only; the transcript is not written again.
        let received = try XCTUnwrap(mac.historyRecords.first)
        var renamed = SpeakerNameTable(transcriptRevision: transcript.revision)
        renamed.setName("Anna Schmidt", for: "S1")
        renamed.setName("Marco", for: "S2")
        mac.historyRecords = [UserDataSyncHistoryRecord(
            content: received.content,
            inbox: received.inbox,
            audio: nil,
            transcript: received.transcript,
            speakers: UserDataSyncHistorySpeakersV1(
                recordID: recordID,
                updatedAt: Self.date(40),
                transcriptRevision: transcript.revision,
                table: renamed
            ),
            localAudioFileURL: nil,
            audioEligible: false
        )]
        let renameExport = try await sync(mac, &macState, at: 50)
        let renameImport = try await sync(phone, &phoneState, at: 60)

        XCTAssertEqual(renameExport.operationsWritten, 1)
        XCTAssertEqual(renameImport.mutationsApplied, 1)
        XCTAssertEqual(phone.historyRecords.first?.speakers?.names.map(\.displayName), ["Anna Schmidt", "Marco"])
        XCTAssertEqual(phone.historyRecords.first?.transcript, transcript)

        // An older rename from another device loses against the newer one.
        let staleDirectory = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("ops/old-device", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDirectory, withIntermediateDirectories: true)
        var stale = SpeakerNameTable(transcriptRevision: transcript.revision)
        stale.setName("Stale", for: "S1")
        let staleOperation = CloudFolderSyncOperation.upsertHistory(
            itemID: UserDataSyncIdentity.historyItemID(recordID: recordID),
            component: .speakers,
            generation: phoneState.historyGeneration,
            deviceId: "old-device",
            speakers: UserDataSyncHistorySpeakersV1(
                recordID: recordID,
                updatedAt: Self.date(39),
                transcriptRevision: transcript.revision,
                table: stale
            )
        )
        try Self.entitlementEncoder.encode(staleOperation)
            .write(to: staleDirectory.appendingPathComponent("stale.json"))
        let staleImport = try await sync(phone, &phoneState, at: 70)
        XCTAssertEqual(staleImport.mutationsApplied, 0)
        XCTAssertEqual(phone.historyRecords.first?.speakers?.names.map(\.displayName), ["Anna Schmidt", "Marco"])

        // Deleting the record removes it with all of its components.
        mac.historyRecords = []
        mac.deletedHistoryRecords = [UserDataSyncHistoryDeletion(recordID: recordID, deletedAt: Self.date(80))]
        _ = try await sync(mac, &macState, at: 90)
        _ = try await sync(phone, &phoneState, at: 100)
        XCTAssertTrue(phone.historyRecords.isEmpty)
    }

    @MainActor
    func testSpeakerComponentsWaitUntilEveryRecentDeviceUnderstandsThem() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSpeakerGate")
        defer { TestSupport.remove(folder) }

        let recordID = UUID(uuidString: "83600000-0000-4000-8000-0000000000A2")!
        let transcript = UserDataSyncHistoryTranscriptV1(
            recordID: recordID,
            updatedAt: Self.date(10),
            transcript: SpeakerTranscript(source: .localDiarizer, segments: [
                SpeakerTranscriptSegment(text: "Good morning.", start: 0, end: 1, speakerID: "S1"),
            ])
        )
        var table = SpeakerNameTable(transcriptRevision: transcript.revision)
        table.setName("Anna", for: "S1")
        let base = Self.historyRecord(
            recordID: recordID,
            finalText: "Good morning.",
            contentUpdatedAt: Self.date(10),
            inboxState: "none",
            inboxUpdatedAt: Self.date(10)
        )
        let mac = InMemoryUserDataSyncStore(historyRecords: [UserDataSyncHistoryRecord(
            content: base.content,
            inbox: base.inbox,
            audio: nil,
            transcript: transcript,
            speakers: UserDataSyncHistorySpeakersV1(
                recordID: recordID,
                updatedAt: Self.date(11),
                transcriptRevision: transcript.revision,
                table: table
            ),
            localAudioFileURL: nil,
            audioEligible: false
        )])
        var macState = CloudFolderSyncState(deviceId: "mac-main")
        let devicesURL = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("devices", isDirectory: true)
        try FileManager.default.createDirectory(at: devicesURL, withIntermediateDirectories: true)
        func writePhone(capabilities: [String]?, updatedAt: Date) throws {
            try Self.entitlementEncoder.encode(CloudFolderSyncDeviceRecord(
                deviceId: "ios-phone",
                platform: "iOS",
                appVersion: "1.1.0",
                updatedAt: updatedAt,
                capabilities: capabilities
            )).write(to: devicesURL.appendingPathComponent("ios-phone.json"))
        }
        func syncMac(at seconds: TimeInterval) async throws -> CloudFolderSyncResult {
            try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: mac,
                state: &macState,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(seconds)
            )
        }

        // A phone without the capability synced recently: only content and inbox are written.
        try writePhone(capabilities: nil, updatedAt: Self.date(15))
        let withheld = try await syncMac(at: 20)
        XCTAssertEqual(withheld.operationsWritten, 2)
        let again = try await syncMac(at: 30)
        XCTAssertEqual(again.operationsWritten, 0)

        // An edit of the same record's text from the phone does not count as
        // receiving the held-back components.
        let phoneOperations = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("ops/ios-phone", isDirectory: true)
        try FileManager.default.createDirectory(at: phoneOperations, withIntermediateDirectories: true)
        let edited = Self.historyRecord(
            recordID: recordID,
            finalText: "Good morning, Anna.",
            contentUpdatedAt: Self.date(31),
            inboxState: "none",
            inboxUpdatedAt: Self.date(10)
        )
        try Self.entitlementEncoder.encode(CloudFolderSyncOperation.upsertHistory(
            itemID: UserDataSyncIdentity.historyItemID(recordID: recordID),
            component: .content,
            generation: macState.historyGeneration,
            deviceId: "ios-phone",
            content: edited.content
        )).write(to: phoneOperations.appendingPathComponent("edit.json"))
        let phoneEdit = try await syncMac(at: 33)
        XCTAssertEqual(phoneEdit.mutationsApplied, 1)

        // After the phone's update the pending components are uploaded.
        try writePhone(capabilities: [CloudFolderSyncDeviceRecord.speakerTranscriptCapability], updatedAt: Self.date(35))
        let released = try await syncMac(at: 40)
        XCTAssertEqual(released.operationsWritten, 2)

        XCTAssertTrue(CloudFolderSyncEngine.speakerComponentsCanBeWritten(devices: [], ownDeviceId: "mac-main", now: Self.date(0)))
        let stalePhone = CloudFolderSyncDeviceRecord(deviceId: "old", platform: "iOS", appVersion: "1.0", updatedAt: Self.date(0))
        XCTAssertFalse(CloudFolderSyncEngine.speakerComponentsCanBeWritten(
            devices: [stalePhone],
            ownDeviceId: "mac-main",
            now: Self.date(29 * 24 * 60 * 60)
        ))
        XCTAssertTrue(CloudFolderSyncEngine.speakerComponentsCanBeWritten(
            devices: [stalePhone],
            ownDeviceId: "mac-main",
            now: Self.date(31 * 24 * 60 * 60)
        ))
    }

    @MainActor
    func testHistoryContentAndInboxSyncAsIndependentComponents() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryComponents")
        defer { TestSupport.remove(folder) }

        let recordID = UUID(uuidString: "83600000-0000-4000-8000-000000000001")!
        let initial = Self.historyRecord(
            recordID: recordID,
            finalText: "Watch capture",
            contentUpdatedAt: Self.date(10),
            inboxState: "open",
            inboxUpdatedAt: Self.date(10)
        )
        let watch = InMemoryUserDataSyncStore(historyRecords: [initial])
        let mac = InMemoryUserDataSyncStore()
        var watchState = CloudFolderSyncState(deviceId: "ios-watch")
        var macState = CloudFolderSyncState(deviceId: "mac-main")

        let exported = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: watch,
            state: &watchState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        let imported = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: mac,
            state: &macState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )

        XCTAssertEqual(exported.operationsWritten, 2)
        XCTAssertEqual(imported.mutationsApplied, 2)
        XCTAssertEqual(mac.historyRecords.first?.content.finalText, "Watch capture")
        XCTAssertEqual(mac.historyRecords.first?.inbox.state, "open")

        let importedRecord = try XCTUnwrap(mac.historyRecords.first)
        mac.historyRecords = [UserDataSyncHistoryRecord(
            content: importedRecord.content,
            inbox: UserDataSyncHistoryInboxV1(
                recordID: recordID,
                updatedAt: Self.date(40),
                state: "completed",
                kind: "watchRecording",
                completionPolicy: .onOpen,
                completedAt: Self.date(40),
                safeAction: nil
            ),
            audio: importedRecord.audio,
            localAudioFileURL: nil,
            audioEligible: false
        )]

        let completionExport = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: mac,
            state: &macState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(50)
        )
        let completionImport = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: watch,
            state: &watchState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(60)
        )

        XCTAssertEqual(completionExport.operationsWritten, 1)
        XCTAssertEqual(completionImport.mutationsApplied, 1)
        XCTAssertEqual(watch.historyRecords.first?.content.finalText, "Watch capture")
        XCTAssertEqual(watch.historyRecords.first?.inbox.state, "completed")
    }

    @MainActor
    func testHistoryRetentionAbsenceDoesNotDeleteButExplicitJournalDoes() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryDeletion")
        defer { TestSupport.remove(folder) }

        let recordID = UUID(uuidString: "83600000-0000-4000-8000-000000000002")!
        let record = Self.historyRecord(
            recordID: recordID,
            finalText: "Keep on the other device",
            contentUpdatedAt: Self.date(10),
            inboxState: "none",
            inboxUpdatedAt: Self.date(10)
        )
        let first = InMemoryUserDataSyncStore(historyRecords: [record])
        let second = InMemoryUserDataSyncStore()
        var firstState = CloudFolderSyncState(deviceId: "ios-a")
        var secondState = CloudFolderSyncState(deviceId: "mac-b")

        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: first,
            state: &firstState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: second,
            state: &secondState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )
        XCTAssertEqual(second.historyRecords.count, 1)

        first.historyRecords = []
        let retentionPass = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: first,
            state: &firstState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(35)
        )
        XCTAssertEqual(retentionPass.operationsWritten, 0)

        first.deletedHistoryRecords = [
            UserDataSyncHistoryDeletion(recordID: recordID, deletedAt: Self.date(40))
        ]
        let deletionPass = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: first,
            state: &firstState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(45)
        )
        let deletionImport = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: second,
            state: &secondState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(50)
        )

        XCTAssertEqual(deletionPass.operationsWritten, 1)
        XCTAssertEqual(deletionImport.mutationsApplied, 1)
        XCTAssertTrue(second.historyRecords.isEmpty)
    }

    func testHistoryAudioAssetsUseContentAddressingAndVerifyIntegrity() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryAudio")
        defer { TestSupport.remove(folder) }
        let packageURL = CloudFolderSyncEngine.packageURL(for: folder)
        let sourceURL = folder.appendingPathComponent("capture.wav")
        try Data([0x52, 0x49, 0x46, 0x46, 0x01, 0x02, 0x03]).write(to: sourceURL)
        let recordID = UUID(uuidString: "83600000-0000-4000-8000-000000000003")!

        let descriptor = try HistorySyncAssetStore.publish(
            sourceURL: sourceURL,
            packageURL: packageURL,
            generation: "history-v1",
            recordID: recordID,
            updatedAt: Self.date(10),
            durationSeconds: 1.25
        )
        let verified = try await HistorySyncAssetStore.verifiedAssetURL(
            packageURL: packageURL,
            descriptor: descriptor
        )

        XCTAssertTrue(descriptor.isValid)
        XCTAssertEqual(descriptor.byteCount, 7)
        XCTAssertTrue(descriptor.relativeAssetPath.hasSuffix("/\(descriptor.sha256).wav"))
        XCTAssertEqual(try Data(contentsOf: verified), try Data(contentsOf: sourceURL))

        let unsafe = UserDataSyncHistoryAudioV1(
            recordID: recordID,
            updatedAt: Self.date(10),
            relativeAssetPath: "../capture.wav",
            mediaType: "audio/wav",
            byteCount: 7,
            sha256: descriptor.sha256,
            createdAt: Self.date(10),
            durationSeconds: 1.25
        )
        do {
            _ = try await HistorySyncAssetStore.verifiedAssetURL(
                packageURL: packageURL,
                descriptor: unsafe
            )
            XCTFail("Expected an unsafe asset path to be rejected")
        } catch HistorySyncAssetStoreError.invalidDescriptor {
            // Expected.
        }

        let outsideURL = folder.appendingPathComponent("outside.wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: outsideURL)
        let symlinkURL = packageURL
            .appendingPathComponent("assets/history", isDirectory: true)
            .appendingPathComponent("escaped.wav")
        try FileManager.default.createDirectory(
            at: symlinkURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: symlinkURL,
            withDestinationURL: outsideURL
        )
        let outsideDigest = try HistorySyncAssetStore.sha256AndSize(of: outsideURL)
        let symlinkDescriptor = UserDataSyncHistoryAudioV1(
            recordID: recordID,
            updatedAt: Self.date(10),
            relativeAssetPath: "assets/history/escaped.wav",
            mediaType: "audio/wav",
            byteCount: outsideDigest.byteCount,
            sha256: outsideDigest.sha256,
            createdAt: Self.date(10),
            durationSeconds: 1.25
        )
        do {
            _ = try await HistorySyncAssetStore.verifiedAssetURL(
                packageURL: packageURL,
                descriptor: symlinkDescriptor
            )
            XCTFail("Expected a symlink outside the sync package to be rejected")
        } catch HistorySyncAssetStoreError.invalidDescriptor {
            // Expected.
        }
    }

    /// The folder the user picked can be a link, one inside the package must not lead out of it.
    func testRecordingIsNotCopiedOutOfTheSyncPackage() throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioLinks")
        defer { TestSupport.remove(folder) }
        let (outside, package, link) = (
            folder.appendingPathComponent("outside"), folder.appendingPathComponent("package"),
            folder.appendingPathComponent("link")
        )
        for url in [outside, package] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: package)
        let sourceURL = folder.appendingPathComponent("capture.wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: sourceURL)
        let cache = CloudFolderSyncCache()
        let audio = try HistorySyncAssetStore.descriptor(
            of: sourceURL, generation: "history-v1", recordID: UUID(), updatedAt: Self.date(10),
            durationSeconds: 1, digestCache: cache
        )

        for url in [package, link] {
            try HistorySyncAssetStore.publish(audio, from: sourceURL, packageURL: url, digestCache: cache)
            XCTAssertTrue(HistorySyncAssetStore.hasAsset(for: audio, packageURL: package))
            try FileManager.default.removeItem(at: package.appendingPathComponent("assets"))
        }

        try FileManager.default.createDirectory(
            at: package.appendingPathComponent("assets"), withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: package.appendingPathComponent("assets/history"), withDestinationURL: outside
        )
        XCTAssertThrowsError(
            try HistorySyncAssetStore.publish(audio, from: sourceURL, packageURL: package, digestCache: cache)
        )
        XCTAssertThrowsError(
            try HistorySyncAssetStore.restoreIfMissing(audio, from: sourceURL, packageURL: package, digestCache: cache)
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    /// Without the fraction, an entry changed in the second of the last sync looks newer than it.
    func testSyncStateKeepsTheFractionOfTheLastSync() throws {
        let lastSyncAt = Self.date(10.95)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(CloudFolderSyncState(lastSyncAt: lastSyncAt))
        XCTAssertEqual(try Self.stateDecoder.decode(CloudFolderSyncState.self, from: data).lastSyncAt, lastSyncAt)

        // What earlier versions read, and what they write back.
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(state["lastSyncAt"] as? String, "2023-11-14T22:13:30Z")
        state["lastSyncTime"] = nil
        let earlier = try JSONSerialization.data(withJSONObject: state)
        XCTAssertEqual(try Self.stateDecoder.decode(CloudFolderSyncState.self, from: earlier).lastSyncAt, Self.date(10))
    }

    @MainActor
    func testHistoryAudioPublishFailureDoesNotAbortTextSync() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioFailure")
        defer { TestSupport.remove(folder) }
        let record = Self.historyRecord(
            recordID: UUID(),
            finalText: "Text survives missing audio",
            contentUpdatedAt: Self.date(10),
            inboxState: "none",
            inboxUpdatedAt: Self.date(10)
        )
        let missingAudio = folder.appendingPathComponent("missing.wav")
        let store = InMemoryUserDataSyncStore(historyRecords: [
            UserDataSyncHistoryRecord(
                content: record.content,
                inbox: record.inbox,
                audio: nil,
                localAudioFileURL: missingAudio,
                audioEligible: true
            ),
        ])
        var state = CloudFolderSyncState(deviceId: "mac-audio-failure")

        let result = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )

        XCTAssertEqual(result.operationsWritten, 2)
        XCTAssertEqual(
            result.diagnostics,
            [CloudFolderSyncDiagnostic(kind: .audioTransferFailed, fileName: "missing.wav")]
        )
    }

    @MainActor
    func testControllerAutomaticallyInstallsVerifiedSynchronizedAudio() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAutomaticAudio")
        defer { TestSupport.remove(folder) }
        let historyDirectory = folder.appendingPathComponent("history", isDirectory: true)
        let suiteName = "CloudFolderSyncAutomaticAudio-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = HistorySyncPreferences(defaults: defaults)
        preferences.isEnabled = true
        preferences.isAudioEnabled = true
        let historyService = HistoryService(
            appSupportDirectory: historyDirectory,
            historySyncPreferences: preferences
        )
        let recordID = UUID(uuidString: "83600000-0000-4000-8000-000000000030")!
        let sourceURL = folder.appendingPathComponent("capture.wav")
        try Data([0x52, 0x49, 0x46, 0x46, 0x09, 0x08, 0x07]).write(to: sourceURL)
        let descriptor = try HistorySyncAssetStore.publish(
            sourceURL: sourceURL,
            packageURL: CloudFolderSyncEngine.packageURL(for: folder),
            generation: "history-v1",
            recordID: recordID,
            updatedAt: Date(),
            durationSeconds: 1.5
        )
        try historyService.applyUserDataSyncMutations([
            .upsertHistoryContent(UserDataSyncHistoryContentV1(
                recordID: recordID,
                createdAt: Self.date(1),
                updatedAt: Self.date(10),
                originDeviceID: "ios-history-origin",
                originPlatform: "iOS",
                source: RecordingSource.iPhone.rawValue,
                processingState: RecordingProcessingState.ready.rawValue,
                rawTranscript: "Audio note",
                finalText: "Audio note",
                durationSeconds: 1.5,
                detectedLanguage: "en",
                engineDisplayName: "Apple Speech"
            )),
            .upsertHistoryAudio(descriptor),
        ])
        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        let controller = CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: InMemoryUserDataSyncStore(),
            historyService: historyService,
            historySyncPreferences: preferences,
            defaults: defaults,
            automaticICloudAvailable: false
        )
        defer { controller.deactivate() }

        let diagnostics = await controller.installPendingSynchronizedAudio(in: folder)

        XCTAssertTrue(diagnostics.isEmpty)
        let record = try XCTUnwrap(historyService.recentRecords.first { $0.id == recordID })
        let installedURL = try XCTUnwrap(historyService.audioFileURL(for: record))
        XCTAssertEqual(try Data(contentsOf: installedURL), try Data(contentsOf: sourceURL))
    }

    @MainActor
    func testControllerDoesNotBackfillAudioFromBeforeAudioSyncWasEnabled() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncNoAudioBackfill")
        defer { TestSupport.remove(folder) }
        let historyDirectory = folder.appendingPathComponent("history", isDirectory: true)
        let suiteName = "CloudFolderSyncNoAudioBackfill-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = HistorySyncPreferences(defaults: defaults)
        preferences.isEnabled = true
        preferences.isAudioEnabled = false
        let historyService = HistoryService(
            appSupportDirectory: historyDirectory,
            historySyncPreferences: preferences
        )
        let recordID = UUID(uuidString: "83600000-0000-4000-8000-000000000031")!
        let sourceURL = folder.appendingPathComponent("old-capture.wav")
        try Data([0x52, 0x49, 0x46, 0x46, 0x01]).write(to: sourceURL)
        let oldDate = Date().addingTimeInterval(-24 * 60 * 60)
        let descriptor = try HistorySyncAssetStore.publish(
            sourceURL: sourceURL,
            packageURL: CloudFolderSyncEngine.packageURL(for: folder),
            generation: "history-v1",
            recordID: recordID,
            updatedAt: oldDate,
            durationSeconds: 1
        )
        try historyService.applyUserDataSyncMutations([
            .upsertHistoryContent(UserDataSyncHistoryContentV1(
                recordID: recordID,
                createdAt: oldDate,
                updatedAt: oldDate,
                originDeviceID: "ios-history-origin",
                originPlatform: "iOS",
                source: RecordingSource.iPhone.rawValue,
                processingState: RecordingProcessingState.ready.rawValue,
                rawTranscript: "Old audio note",
                finalText: "Old audio note",
                durationSeconds: 1,
                engineDisplayName: "Apple Speech"
            )),
            .upsertHistoryAudio(descriptor),
        ])
        preferences.isAudioEnabled = true
        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        let controller = CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: InMemoryUserDataSyncStore(),
            historyService: historyService,
            historySyncPreferences: preferences,
            defaults: defaults,
            automaticICloudAvailable: false
        )
        defer { controller.deactivate() }

        let diagnostics = await controller.installPendingSynchronizedAudio(in: folder)

        XCTAssertTrue(diagnostics.isEmpty)
        let record = try XCTUnwrap(historyService.recentRecords.first { $0.id == recordID })
        XCTAssertNil(historyService.audioFileURL(for: record))
    }

    @MainActor
    func testDeleteTombstoneWinsOverOlderLocalItem() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDelete")
        defer { TestSupport.remove(folder) }

        let snippet = Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.date(10))
        let deviceAStore = InMemoryUserDataSyncStore(snippets: [snippet])
        var deviceAState = CloudFolderSyncState(deviceId: "mac-a")

        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceAStore,
            state: &deviceAState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )

        deviceAStore.snippets = []
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceAStore,
            state: &deviceAState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )

        let deviceBStore = InMemoryUserDataSyncStore(snippets: [snippet])
        var deviceBState = CloudFolderSyncState(deviceId: "mac-b")
        let result = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceBStore,
            state: &deviceBState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(40)
        )

        XCTAssertEqual(result.mutationsApplied, 1)
        XCTAssertTrue(deviceBStore.snippets.isEmpty)
    }

    @MainActor
    func testSnippetTagsDroppedByAnOlderMacAreRestoredWithoutWritingOperations() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSnippetTags")
        defer { TestSupport.remove(folder) }

        let tagged = UserDataSyncSnippet(
            trigger: ";sig", replacement: "Regards", caseSensitive: false, isEnabled: true,
            tags: ["work", "email"], createdAt: Self.date(1), updatedAt: Self.date(10)
        )
        let windowsStore = InMemoryUserDataSyncStore(snippets: [tagged])
        var windowsState = CloudFolderSyncState(deviceId: "windows-a")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: windowsStore,
            state: &windowsState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )

        let macStore = InMemoryUserDataSyncStore()
        var macState = CloudFolderSyncState(deviceId: "mac-b")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: macStore,
            state: &macState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )
        // A Mac before tag support stored the received snippet without its tags.
        let tagless = Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.date(10))
        macStore.snippets = [tagless]

        let repair = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: macStore,
            state: &macState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(40)
        )

        XCTAssertEqual(macStore.snippets, [tagged])
        XCTAssertEqual(repair.operationsWritten, 0)
        XCTAssertEqual(macStore.appliedMutations.last, .restoreSnippetTags(tagged))

        let followUp = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: macStore,
            state: &macState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(50)
        )
        XCTAssertEqual(followUp.operationsWritten, 0)
        XCTAssertEqual(followUp.mutationsApplied, 0)
    }

    @MainActor
    func testSnippetChangedDuringTagRestorationIsStillPublished() async throws {
        let tagged = UserDataSyncSnippet(
            trigger: ";sig", replacement: "Regards", caseSensitive: false, isEnabled: true,
            tags: ["work"], createdAt: Self.date(1), updatedAt: Self.date(10)
        )
        let edited = Self.snippet(trigger: ";sig", replacement: "Thanks", updatedAt: Self.date(35))
        for change in [[edited], []] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSnippetTagRace")
            defer { TestSupport.remove(folder) }
            var windowsState = CloudFolderSyncState(deviceId: "windows-a")
            _ = try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: InMemoryUserDataSyncStore(snippets: [tagged]),
                state: &windowsState,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(20)
            )
            let macStore = InMemoryUserDataSyncStore()
            var macState = CloudFolderSyncState(deviceId: "mac-b")
            _ = try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: macStore,
                state: &macState,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(30)
            )
            macStore.snippets = [Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.date(10))]

            // The store skips the restoration because the snippet changed meanwhile.
            _ = try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: macStore,
                state: &macState,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(40),
                afterFileIO: { await MainActor.run { macStore.snippets = change } }
            )
            let next = try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: macStore,
                state: &macState,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(50)
            )

            XCTAssertEqual(macStore.snippets, change)
            XCTAssertEqual(next.operationsWritten, 1)
        }
    }

    @MainActor
    func testAlreadyAppliedRemoteOperationIsNotAppliedAgain() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncApplied")
        defer { TestSupport.remove(folder) }

        let entry = Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(10))
        let deviceAStore = InMemoryUserDataSyncStore(dictionaryEntries: [entry])
        let deviceBStore = InMemoryUserDataSyncStore()
        var deviceAState = CloudFolderSyncState(deviceId: "mac-z")
        var deviceBState = CloudFolderSyncState(deviceId: "mac-b")

        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceAStore,
            state: &deviceAState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )

        let firstResult = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceBStore,
            state: &deviceBState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )
        let secondResult = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: deviceBStore,
            state: &deviceBState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(40)
        )

        XCTAssertEqual(firstResult.mutationsApplied, 1)
        XCTAssertEqual(secondResult.mutationsApplied, 0)
        XCTAssertEqual(deviceBStore.appliedMutations.count, 1)
    }

    @MainActor
    func testSyncCacheSkipsRereadingUnchangedOperationFiles() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOperationCache")
        defer { TestSupport.remove(folder) }

        let remoteStore = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(10)),
        ])
        var remoteState = CloudFolderSyncState(deviceId: "mac-remote")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: remoteStore,
            state: &remoteState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        let remoteFile = try XCTUnwrap(Self.operationFiles(folder: folder, deviceId: "mac-remote").first)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: remoteFile.path
            )
        }

        let cache = CloudFolderSyncCache()
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac-local")
        let first = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30),
            cache: cache
        )
        XCTAssertEqual(first.mutationsApplied, 1)

        // An unreadable file with unchanged metadata is served from the cache.
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0)],
            ofItemAtPath: remoteFile.path
        )
        let cached = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(40),
            cache: cache
        )
        XCTAssertEqual(cached.operationsRead, first.operationsRead)
        XCTAssertTrue(cached.diagnostics.isEmpty)

        var uncachedState = state
        let uncached = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &uncachedState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(50)
        )
        XCTAssertEqual(uncached.diagnostics.map(\.kind), [.unreadableFile])

        // A changed modification date invalidates the cached operation.
        try FileManager.default.setAttributes(
            [.modificationDate: Self.date(60)],
            ofItemAtPath: remoteFile.path
        )
        let changed = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(70),
            cache: cache
        )
        XCTAssertEqual(changed.diagnostics.map(\.kind), [.unreadableFile])
    }

    @MainActor
    func testPublishedLocalAudioIsNotRepublishedByLaterSyncs() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioRepublish")
        defer { TestSupport.remove(folder) }
        let audioURL = folder.appendingPathComponent("capture.wav")
        try Data([0x52, 0x49, 0x46, 0x46, 0x0A, 0x0B, 0x0C]).write(to: audioURL)
        let record = Self.historyRecord(
            recordID: UUID(uuidString: "83600000-0000-4000-8000-000000000040")!,
            finalText: "Local audio note",
            contentUpdatedAt: Self.date(10),
            inboxState: "none",
            inboxUpdatedAt: Self.date(10)
        )
        let store = InMemoryUserDataSyncStore(historyRecords: [
            UserDataSyncHistoryRecord(
                content: record.content,
                inbox: record.inbox,
                audio: nil,
                localAudioFileURL: audioURL,
                audioEligible: true
            ),
        ])
        var state = CloudFolderSyncState(deviceId: "mac-audio")

        func sync(_ seconds: TimeInterval) async throws -> CloudFolderSyncResult {
            try await CloudFolderSyncEngine.sync(
                folderURL: folder,
                store: store,
                state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true),
                now: Self.date(seconds)
            )
        }

        let published = try await sync(20)
        let unchanged = try await sync(30)
        XCTAssertEqual(published.operationsWritten, 3)
        XCTAssertEqual(unchanged.operationsWritten, 0)

        // Applying a remote change rebuilds the snapshot without the local audio descriptor.
        let remoteStore = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "Remote", updatedAt: Self.date(35)),
        ])
        var remoteState = CloudFolderSyncState(deviceId: "mac-remote")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: remoteStore,
            state: &remoteState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(36)
        )
        let importing = try await sync(40)
        let afterImport = try await sync(50)
        XCTAssertEqual(importing.mutationsApplied, 1)
        XCTAssertEqual(importing.operationsWritten, 0)
        XCTAssertEqual(afterImport.operationsWritten, 0)
        XCTAssertEqual(Self.operationFiles(folder: folder, deviceId: "mac-audio").count, 3)
    }

    @MainActor
    func testSyncCacheSkipsRehashingUnchangedAudio() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAudioDigest")
        let audioURL = folder.appendingPathComponent("capture.wav")
        let audioData = Data([0x52, 0x49, 0x46, 0x46, 0x0D, 0x0E, 0x0F])
        try audioData.write(to: audioURL)
        let recordID = UUID(uuidString: "83600000-0000-4000-8000-000000000041")!
        let digest = try HistorySyncAssetStore.sha256AndSize(of: audioURL)
        let publishedURL = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("assets/history/history-v1")
            .appendingPathComponent(recordID.uuidString.lowercased())
            .appendingPathComponent("\(digest.sha256).wav")
        defer {
            for file in [audioURL, publishedURL] {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o600)],
                    ofItemAtPath: file.path
                )
            }
            TestSupport.remove(folder)
        }
        let record = Self.historyRecord(
            recordID: recordID,
            finalText: "Hashed once",
            contentUpdatedAt: Self.date(10),
            inboxState: "none",
            inboxUpdatedAt: Self.date(10)
        )
        let store = InMemoryUserDataSyncStore(historyRecords: [
            UserDataSyncHistoryRecord(
                content: record.content,
                inbox: record.inbox,
                audio: nil,
                localAudioFileURL: audioURL,
                audioEligible: true
            ),
        ])
        let cache = CloudFolderSyncCache()
        var state = CloudFolderSyncState(deviceId: "mac-digest")

        let first = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20),
            cache: cache
        )
        XCTAssertEqual(first.operationsWritten, 3)
        XCTAssertEqual(try Data(contentsOf: publishedURL), audioData)

        // Neither the recording nor its published copy can be read without the cache.
        for file in [audioURL, publishedURL] {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0)],
                ofItemAtPath: file.path
            )
        }
        let cached = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30),
            cache: cache
        )
        XCTAssertTrue(cached.diagnostics.isEmpty)
        XCTAssertEqual(cached.operationsWritten, 0)

        var uncachedState = state
        let uncached = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &uncachedState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(40)
        )
        XCTAssertEqual(uncached.diagnostics.map(\.kind), [.audioTransferFailed])
    }

    @MainActor
    func testHistoryOperationsAreGroupedPerItem() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryGrouping")
        defer { TestSupport.remove(folder) }

        let records = ["0a", "0b", "0c"].map { suffix in
            Self.historyRecord(
                recordID: UUID(uuidString: "83600000-0000-4000-8000-0000000000\(suffix)")!,
                finalText: "Record \(suffix)",
                contentUpdatedAt: Self.date(10),
                inboxState: "open",
                inboxUpdatedAt: Self.date(10)
            )
        }
        let remote = InMemoryUserDataSyncStore(historyRecords: records)
        var remoteState = CloudFolderSyncState(deviceId: "ios-remote")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: remote,
            state: &remoteState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        remote.historyRecords = [records[0], records[2]]
        remote.deletedHistoryRecords = [
            UserDataSyncHistoryDeletion(recordID: records[1].content.recordID, deletedAt: Self.date(40)),
        ]
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: remote,
            state: &remoteState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(45)
        )

        let local = InMemoryUserDataSyncStore(historyRecords: [records[1]])
        var localState = CloudFolderSyncState(deviceId: "mac-local")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: local,
            state: &localState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(50)
        )

        XCTAssertEqual(local.appliedMutations, [
            .upsertHistoryContent(records[0].content),
            .upsertHistoryInbox(records[0].inbox),
            .deleteHistory(recordID: records[1].content.recordID),
            .upsertHistoryContent(records[2].content),
            .upsertHistoryInbox(records[2].inbox),
        ])
        XCTAssertEqual(
            local.historyRecords.map(\.content.recordID),
            [records[0].content.recordID, records[2].content.recordID]
        )
    }

    func testSharedDateFormattersKeepEncodedDatesIdentical() async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let dates = [
            0,
            1_700_000_010,
            1_700_000_010.456,
            1_700_000_010.4567,
            1_700_000_010.9996,
            -86_400.25,
        ].map(Date.init(timeIntervalSince1970:))
        let snapshot = UserDataSyncSnapshot(snippets: dates.enumerated().map { index, date in
            Self.snippet(trigger: ";date\(index)", replacement: "Date", updatedAt: date)
        })

        // Convert concurrently so the shared formatters are used from several threads.
        let conversions = await withTaskGroup(of: [String: CloudFolderSyncRecord].self) { group in
            for _ in 0..<8 {
                group.addTask { CloudFolderSyncEngine.records(from: snapshot) }
            }
            var results: [[String: CloudFolderSyncRecord]] = []
            for await records in group {
                results.append(records)
            }
            return results
        }
        for records in conversions {
            for (index, date) in dates.enumerated() {
                XCTAssertEqual(
                    records[UserDataSyncIdentity.snippetItemID(trigger: ";date\(index)")]?.version,
                    formatter.string(from: date)
                )
            }
        }

        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDateFormatting")
        defer { TestSupport.remove(folder) }
        let updatedAt = Date(timeIntervalSince1970: 1_700_000_010.4567)
        let store = await InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(original: "TypeWhisper", updatedAt: updatedAt),
        ])
        var state = CloudFolderSyncState(deviceId: "mac-dates")
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        let operationFile = try XCTUnwrap(Self.operationFiles(folder: folder, deviceId: "mac-dates").first)
        let operation = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: operationFile)) as? [String: Any]
        )
        let dictionary = try XCTUnwrap(operation["dictionary"] as? [String: Any])
        XCTAssertEqual(operation["updatedAt"] as? String, formatter.string(from: updatedAt))
        XCTAssertEqual(dictionary["updatedAt"] as? String, formatter.string(from: updatedAt))
        XCTAssertEqual(dictionary["createdAt"] as? String, formatter.string(from: Self.date(1)))

        // Whole-second dates from other writers still decode.
        let wholeSecondEncoder = JSONEncoder()
        wholeSecondEncoder.dateEncodingStrategy = .iso8601
        let remoteSnippet = Self.snippet(trigger: ";whole", replacement: "Whole", updatedAt: Self.date(30))
        let remoteDirectory = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("ops/remote-device", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteDirectory, withIntermediateDirectories: true)
        try wholeSecondEncoder.encode(CloudFolderSyncOperation.upsertSnippet(
            remoteSnippet,
            itemID: UserDataSyncIdentity.snippetItemID(trigger: ";whole"),
            deviceId: "remote-device"
        )).write(to: remoteDirectory.appendingPathComponent("whole-second.json"))
        let result = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(40)
        )
        XCTAssertEqual(result.mutationsApplied, 1)
        let importedSnippets = await store.snippets
        XCTAssertEqual(importedSnippets, [remoteSnippet])
    }

    // MARK: - History sync switched off

    /// While "Sync History & Inbox" is off, nothing about History is applied or counts as
    /// applied, so everything follows once it is on.
    @MainActor
    func testHistoryWaitsInTheFolderWhileItsSyncIsOff() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryOff")
        defer { TestSupport.remove(folder) }
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        let edited = UUID(), deleted = UUID(), added = UUID()
        func write(_ component: UserDataSyncHistoryComponent, _ recordID: UUID, _ text: String, _ minutes: Double) throws {
            try Self.writeOperation(Self.peerHistoryChange(
                component, recordID: recordID, text: text, updatedAt: Self.minutesAgo(minutes)
            ), to: folder)
        }
        for recordID in [edited, deleted] {
            try write(.content, recordID, "Original", 20)
            try write(.inbox, recordID, "Original", 20)
        }
        try await mac.sync(folder)
        XCTAssertEqual(mac.historyService.allRecords().count, 2)

        mac.preferences.isEnabled = false
        try write(.content, edited, "Edited", 10)
        try write(.content, added, "Added", 10)
        try write(.inbox, added, "Added", 10)
        // Held back for its date. It must not ask for a pass at that time.
        try write(.inbox, edited, "Edited", -60)
        try Self.writeOperation(.deleteHistory(
            recordID: deleted, generation: "history-v1", deviceId: "peer", deletedAt: Self.minutesAgo(10)
        ), to: folder)
        try Self.writeOperation(.upsertSnippet(
            Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.minutesAgo(10)),
            itemID: UserDataSyncIdentity.snippetItemID(trigger: ";sig"), deviceId: "peer"
        ), to: folder)
        for pass in 1...2 {
            let result = try await mac.sync(folder)
            XCTAssertEqual(mac.parts(of: edited)?.text, "Original", "pass \(pass)")
            XCTAssertEqual(mac.parts(of: deleted)?.text, "Original", "pass \(pass)")
            XCTAssertNil(mac.parts(of: added), "pass \(pass)")
            // Only the snippet.
            XCTAssertEqual(result.mutationsApplied, pass == 1 ? 1 : 0)
            XCTAssertFalse(result.requiresFollowUpSync, "pass \(pass)")
            XCTAssertNil(result.heldBackUntil, "pass \(pass)")
        }
        XCTAssertEqual(mac.snippetService.snippets.map(\.replacement), ["Regards"])

        mac.preferences.isEnabled = true
        try await mac.sync(folder)
        XCTAssertEqual(mac.parts(of: edited)?.text, "Edited")
        XCTAssertNil(mac.parts(of: deleted))
        XCTAssertEqual(mac.parts(of: added)?.text, "Added")
        XCTAssertEqual(mac.parts(of: added)?.inbox, "open")
        // The Mac has changed nothing itself, so it has nothing to send.
        try await mac.sync(folder)
        XCTAssertEqual(try Self.publishedOperations(in: folder).filter { $0.deviceId == "mac" }, [])
    }

    @MainActor
    func testHistorySyncSwitchedOffDuringAPassAppliesNothingMore() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryOffDuringPass")
        defer { TestSupport.remove(folder) }
        let mac = try HistoryMac(deviceId: "mac")
        defer { mac.remove() }
        let recordID = UUID()
        try Self.writeOperation(
            Self.peerHistoryChange(.content, recordID: recordID, updatedAt: Self.minutesAgo(10)), to: folder
        )

        try await mac.sync(folder) {
            await MainActor.run { mac.preferences.isEnabled = false }
        }
        XCTAssertNil(mac.parts(of: recordID))

        mac.preferences.isEnabled = true
        try await mac.sync(folder)
        XCTAssertEqual(mac.parts(of: recordID)?.text, "Edited")
    }

    /// The folder has not changed since the last pass, which otherwise makes a pass unnecessary.
    @MainActor
    func testSwitchingHistorySyncOnBringsTheRecordsOfAnUnchangedFolder() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryOn")
        defer { TestSupport.remove(folder) }
        let mac = try HistoryMac(deviceId: "unused")
        defer { mac.remove() }
        mac.preferences.isEnabled = false
        let recordID = UUID()
        try Self.writeOperation(
            Self.peerHistoryChange(.content, recordID: recordID, updatedAt: Self.minutesAgo(10)), to: folder
        )
        let controller = try Self.makeAutomaticSyncController(
            suiteName: mac.suiteName, defaults: mac.defaults, folder: folder, store: mac.store,
            historySyncPreferences: mac.preferences
        )
        defer { controller.deactivate() }
        await controller.initialSyncTask?.value
        await controller.automaticPollTick()
        XCTAssertNil(controller.errorMessage)
        XCTAssertNil(mac.parts(of: recordID))

        await controller.setHistorySyncEnabled(true)

        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(mac.parts(of: recordID)?.text, "Edited")
    }

    // MARK: - Changes made while a pass is running

    /// A correction, a snippet and a record that two Macs share.
    @MainActor
    private static func macsSharingEntries(_ recordID: UUID, in folder: URL) async throws -> [HistoryMac] {
        try writePeerChanges("Original", recordID, at: minutesAgo(20), to: folder)
        let macs = try await macsSharingARecord(recordID, in: folder)
        for mac in macs { XCTAssertEqual(entries(of: mac, recordID), ["Original", "Original", "Original"]) }
        return macs
    }

    @MainActor
    private static func entries(of mac: HistoryMac, _ recordID: UUID) -> [String] {
        [
            mac.dictionaryService.entries.first?.replacement, mac.snippetService.snippets.first?.replacement,
            mac.parts(of: recordID)?.text,
        ].map { $0 ?? "gone" }
    }

    /// Another device changes all three entries, or deletes them if there is no text.
    private static func writePeerChanges(
        _ text: String?, _ recordID: UUID, at date: Date, to folder: URL
    ) throws {
        let correction = dictionaryEntry(
            entryType: .correction, original: "teh", replacement: text ?? "", updatedAt: date
        )
        let correctionID = UserDataSyncIdentity.dictionaryItemID(entryType: correction.entryType, original: "teh")
        let snippetID = UserDataSyncIdentity.snippetItemID(trigger: ";sig")
        let operations: [CloudFolderSyncOperation] = text.map { text in [
            .upsertDictionary(correction, itemID: correctionID, deviceId: "peer"),
            .upsertSnippet(
                snippet(trigger: ";sig", replacement: text, updatedAt: date), itemID: snippetID, deviceId: "peer"
            ),
            peerHistoryChange(.content, recordID: recordID, text: text, updatedAt: date),
        ] } ?? [
            .delete(collection: .dictionary, itemID: correctionID, deviceId: "peer", deletedAt: date),
            .delete(collection: .snippets, itemID: snippetID, deviceId: "peer", deletedAt: date),
            .deleteHistory(recordID: recordID, generation: "history-v1", deviceId: "peer", deletedAt: date),
        ]
        for operation in operations { try writeOperation(operation, to: folder) }
    }

    /// The newer of the two changes wins on both Macs, as it does when they meet in the folder.
    @MainActor
    func testEntriesEditedWhileAChangeIsReceivedFollowTheNewerOne() async throws {
        // Dates up to five minutes ahead of the clock take part.
        for (received, minutesAgo, expected) in [
            ("Received", 5, "Edited"), (nil, 5, "Edited"), ("Received", -2, "Received"), (nil, -2, "gone"),
        ] as [(String?, Double, String)] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncEditWhileRunning")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let macs = try await Self.macsSharingEntries(recordID, in: folder)
            defer { macs.forEach { $0.remove() } }
            try Self.writePeerChanges(received, recordID, at: Self.minutesAgo(minutesAgo), to: folder)

            let mac = macs[0]
            let result = try await mac.sync(folder) {
                await MainActor.run {
                    guard let correction = mac.dictionaryService.entries.first,
                          let snippet = mac.snippetService.snippets.first,
                          let record = mac.historyService.record(withID: recordID) else {
                        return XCTFail("The entries are missing")
                    }
                    mac.dictionaryService.updateEntry(
                        correction, original: "teh", replacement: "Edited", caseSensitive: false
                    )
                    mac.snippetService.updateSnippet(
                        snippet, trigger: ";sig", replacement: "Edited", caseSensitive: false
                    )
                    mac.historyService.updateRecord(record, finalText: "Edited")
                }
            }
            let context = "\(received ?? "deleted") \(minutesAgo) minutes ago"
            XCTAssertTrue(result.requiresFollowUpSync, context)
            for _ in 1...2 {
                for mac in macs { try await mac.sync(folder) }
            }

            for mac in macs {
                XCTAssertEqual(Self.entries(of: mac, recordID), [expected, expected, expected], context)
            }
        }
    }

    @MainActor
    func testEntriesDeletedWhileAChangeIsReceivedStayDeleted() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeleteWhileReceiving")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let macs = try await Self.macsSharingEntries(recordID, in: folder)
        defer { macs.forEach { $0.remove() } }
        try Self.writePeerChanges("Received", recordID, at: Self.minutesAgo(5), to: folder)

        let mac = macs[0]
        try await mac.sync(folder) {
            await MainActor.run {
                mac.dictionaryService.deleteEntries(mac.dictionaryService.entries)
                mac.snippetService.snippets.forEach(mac.snippetService.deleteSnippet)
                do { try mac.delete(recordID) } catch { XCTFail("\(error)") }
            }
        }
        for _ in 1...2 {
            for mac in macs { try await mac.sync(folder) }
        }

        for mac in macs { XCTAssertEqual(Self.entries(of: mac, recordID), ["gone", "gone", "gone"]) }
    }

    /// An entry can also appear here while the other device's version is on its way.
    @MainActor
    func testEntriesAddedWhileTheSameOnesAreReceivedFollowTheNewerOne() async throws {
        for (minutesAgo, expected) in [(5.0, "Edited"), (-2, "Received")] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAddWhileReceiving")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let macs = [try HistoryMac(deviceId: "mac-a"), try HistoryMac(deviceId: "mac-b")]
            defer { macs.forEach { $0.remove() } }
            try Self.writePeerChanges("Received", recordID, at: Self.minutesAgo(minutesAgo), to: folder)

            let mac = macs[0]
            try await mac.sync(folder) {
                await MainActor.run {
                    mac.dictionaryService.addEntry(type: .correction, original: "teh", replacement: "Edited")
                    mac.snippetService.addSnippet(trigger: ";sig", replacement: "Edited")
                }
            }
            for _ in 1...2 {
                for mac in macs { try await mac.sync(folder) }
            }

            for mac in macs {
                XCTAssertEqual(
                    Self.entries(of: mac, recordID), [expected, expected, "Received"], "\(minutesAgo) minutes ago"
                )
                XCTAssertEqual(mac.dictionaryService.entries.count, 1)
                XCTAssertEqual(mac.snippetService.snippets.count, 1)
            }
        }
    }

    /// The other part of the record is not in the folder yet, although the pass changed the record.
    @MainActor
    func testPartEditedWhileAnotherPartIsReceivedIsSent() async throws {
        for received in [UserDataSyncHistoryComponent.content, .inbox] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncPartWhileRunning")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let macs = try await Self.macsSharingARecord(recordID, in: folder)
            defer { macs.forEach { $0.remove() } }
            try Self.writeOperation(Self.peerHistoryChange(
                received, recordID: recordID, text: "Changed", inboxState: "completed", updatedAt: Self.minutesAgo(5)
            ), to: folder)

            let mac = macs[0]
            try await mac.sync(folder) {
                await MainActor.run {
                    guard let record = mac.historyService.record(withID: recordID) else {
                        return XCTFail("The record is missing")
                    }
                    if received == .inbox {
                        mac.historyService.updateRecord(record, finalText: "Changed")
                    } else {
                        mac.historyService.completeInbox(record)
                    }
                }
            }
            for _ in 1...2 {
                for mac in macs { try await mac.sync(folder) }
            }

            for mac in macs {
                XCTAssertEqual(mac.parts(of: recordID)?.text, "Changed", "received \(received)")
                XCTAssertEqual(mac.parts(of: recordID)?.inbox, "completed", "received \(received)")
            }
        }
    }

    // MARK: - Dates ahead of the clock

    private static let historyParts = [UserDataSyncHistoryComponent.content, .inbox, .transcript, .speakers]

    /// Everything about the shared entries that a user can change.
    @MainActor
    private static func everything(of mac: HistoryMac, _ recordID: UUID) -> [String] {
        let parts = mac.parts(of: recordID)
        return entries(of: mac, recordID) + [
            parts?.inbox, parts?.transcript?.joined(), parts?.speaker,
        ].map { $0 ?? "gone" }
    }

    /// Macs that share old entries, whose current versions are dated `date`, ahead of the clock.
    /// Up to five minutes all Macs have them. Later dates only reached the first one, as if its
    /// clock had been ahead. The other Macs hold the files back.
    /// - Parameter isEverywhere: Whether all Macs have them, as from versions that held nothing back.
    @MainActor
    private static func macs(
        _ deviceIDs: [String] = ["mac-a", "mac-b"], sharingEntriesDated date: Date, isEverywhere: Bool = false,
        _ recordID: UUID, in folder: URL
    ) async throws -> [HistoryMac] {
        let macs = try deviceIDs.map(HistoryMac.init)
        for (text, date) in [("Original", minutesAgo(20)), ("Ahead", date)] {
            try writePeerChanges(text, recordID, at: date, to: folder)
            for part in historyParts.dropFirst() {
                try writeOperation(peerHistoryChange(part, recordID: recordID, text: text, updatedAt: date), to: folder)
            }
            for mac in macs {
                try await mac.sync(folder, at: mac === macs[0] || isEverywhere ? max(date, Date()) : Date())
            }
        }
        XCTAssertEqual(everything(of: macs[0], recordID), ["Ahead", "Ahead", "Ahead", "open", "Ahead", "Anna"])
        return macs
    }

    @MainActor
    private static func editEverything(_ mac: HistoryMac, _ recordID: UUID, text: String = "Edited") throws {
        let history = mac.historyService
        mac.dictionaryService.updateEntry(
            try XCTUnwrap(mac.dictionaryService.entries.first), original: "teh", replacement: text, caseSensitive: false
        )
        mac.snippetService.updateSnippet(
            try XCTUnwrap(mac.snippetService.snippets.first), trigger: ";sig", replacement: text, caseSensitive: false
        )
        let record = try XCTUnwrap(history.record(withID: recordID))
        history.updateRecord(record, finalText: text)
        history.completeInbox(record)
        let transcript = SpeakerTranscript(
            revision: try XCTUnwrap(record.speakerTranscript).revision, source: .localDiarizer,
            segments: [SpeakerTranscriptSegment(text: text, start: 0, end: 1, speakerID: "S1")]
        )
        XCTAssertTrue(history.updateSpeakerTranscript(transcript, names: record.speakerNames, forRecordID: recordID))
        history.setSpeakerName("Berta", for: "S1", inRecordID: recordID)
    }

    @MainActor
    private static func deleteEverything(_ mac: HistoryMac, _ recordID: UUID) throws {
        mac.dictionaryService.deleteEntries(mac.dictionaryService.entries)
        mac.snippetService.snippets.forEach(mac.snippetService.deleteSnippet)
        if mac.historyService.record(withID: recordID) != nil { try mac.delete(recordID) }
    }

    /// Syncs until nothing is left to send.
    @MainActor
    private static func syncAll(_ macs: [HistoryMac], _ folder: URL, at now: Date = Date()) async throws {
        for round in 1...3 {
            for mac in macs {
                let result = try await mac.sync(folder, at: now)
                if round == 3 {
                    XCTAssertEqual(result.operationsWritten, 0)
                    XCTAssertFalse(result.requiresFollowUpSync)
                }
            }
        }
    }

    /// Without a later date, the change would keep only this Mac's version and get lost elsewhere.
    @MainActor
    func testChangesOfEntriesDatedAheadReachEveryDevice() async throws {
        for deletes in [false, true] {
            // Three minutes, an hour, and further than a change follows.
            for minutesAhead in [3, 60, 3 * 24 * 60] as [Double] {
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDatedAhead")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let date = Self.minutesAgo(-minutesAhead)
                let macs = try await Self.macs(sharingEntriesDated: date, recordID, in: folder)
                defer { macs.forEach { $0.remove() } }

                if deletes {
                    try Self.deleteEverything(macs[0], recordID)
                } else {
                    try Self.editEverything(macs[0], recordID)
                }

                let expected = deletes ? Array(repeating: "gone", count: 6)
                    : ["Edited", "Edited", "Edited", "completed", "Edited", "Berta"]
                try await Self.syncAll(macs, folder)
                for mac in macs where minutesAhead != 60 {
                    XCTAssertEqual(
                        Self.everything(of: mac, recordID), expected, "deletes \(deletes), \(minutesAhead) minutes ahead"
                    )
                }
                guard minutesAhead <= 60 else { continue }
                // The date has come, and the replaced version is no longer held back either.
                try await Self.syncAll(macs, folder, at: date.addingTimeInterval(60))
                for mac in macs {
                    XCTAssertEqual(
                        Self.everything(of: mac, recordID), expected, "deletes \(deletes), \(minutesAhead) minutes later"
                    )
                }
            }
        }
    }

    /// Until its date, an entry dated ahead is held back in the folder. An older change that
    /// arrives in the meantime must not replace it here.
    @MainActor
    func testOlderChangeDoesNotReplaceAnEntryDatedAhead() async throws {
        for isEditedHere in [true, false] {
            for older in ["Older", nil] {
                let context = "edited here \(isEditedHere), older \(older ?? "deletion")"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOlderThanAhead")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let date = Self.minutesAgo(-60)
                let macs = try await Self.macs(sharingEntriesDated: date, recordID, in: folder)
                defer { macs.forEach { $0.remove() } }
                if isEditedHere {
                    try Self.editEverything(macs[0], recordID)
                    try await macs[0].sync(folder)
                }
                let expected = Array(repeating: isEditedHere ? "Edited" : "Ahead", count: 3)

                try Self.writePeerChanges(older, recordID, at: Self.minutesAgo(5), to: folder)
                for _ in 1...2 { try await macs[0].sync(folder) }
                XCTAssertEqual(Self.entries(of: macs[0], recordID), expected, context)
                try await Self.syncAll(macs, folder, at: date.addingTimeInterval(60))

                for mac in macs { XCTAssertEqual(Self.entries(of: mac, recordID), expected, "\(context), later") }
            }
        }
    }

    /// Only a wrong clock dates an entry that far ahead. Every Mac took it over before dates were
    /// checked, and now it must not hide a change with the correct date.
    @MainActor
    func testChangesOfEntriesDatedFarAheadOnEveryMacArrive() async throws {
        for changes in [[Change.everything], [.deletion], [.deletion, .onlyTheText]] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncFarAhead")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let date = Self.minutesAgo(-70 * 365 * 24 * 60)
            let macs = try await Self.macs(sharingEntriesDated: date, isEverywhere: true, recordID, in: folder)
            defer { macs.forEach { $0.remove() } }
            for mac in macs {
                XCTAssertEqual(Self.everything(of: mac, recordID), ["Ahead", "Ahead", "Ahead", "open", "Ahead", "Anna"])
                // These dates are sent within the parts and must not hold them back.
                let record = try XCTUnwrap(mac.historyService.record(withID: recordID))
                record.transcriptionAlignmentResetAt = date
                record.speakerNames = SpeakerNameTable(
                    transcriptRevision: try XCTUnwrap(record.speakerTranscript).revision,
                    entries: ["S1": "Anna", "S2": "Clara"].sorted { $0.key < $1.key }.map {
                        SpeakerNameTable.Entry(speakerID: $0.key, displayName: $0.value, updatedAt: date)
                    }
                )
            }

            for (change, mac) in zip(changes, macs) { try Self.make(change, on: mac, recordID, text: "Edited") }
            try await Self.syncAll(macs, folder)

            let expected = switch changes {
            case [.everything]: ["Edited", "Edited", "Edited", "completed", "Edited", "Berta"]
            case [.deletion]: Array(repeating: "gone", count: 6)
            default: ["gone", "gone", "Edited", "open", "Ahead", "Anna"]
            }
            for mac in macs {
                XCTAssertEqual(Self.everything(of: mac, recordID), expected, "\(changes)")
                // An edited transcript drops the names of speakers it does not have.
                let names = mac.historyService.record(withID: recordID)?.speakerNames
                XCTAssertEqual(names?.displayName(for: "S2"), changes.last == .onlyTheText ? "Clara" : nil, "\(changes)")
            }
        }
    }

    /// How the entries got into iCloud.
    private enum ICloudEntries: CaseIterable { case fromThisMac, fromAnotherDevice, fromAnotherDeviceAfterThisMac }

    /// Four entries with real dates, for tests with the app's own switch of the sync location.
    @MainActor
    private final class LocationDevice {
        let store = InMemoryUserDataSyncStore()
        private var states: [URL: CloudFolderSyncState] = [:]

        func set(_ date: Date?) {
            store.dictionaryEntries = date.map { [
                CloudFolderSyncTests.dictionaryEntry(original: "Term", updatedAt: $0),
                CloudFolderSyncTests.dictionaryEntry(
                    entryType: .correction, original: "teh", replacement: "the", updatedAt: $0
                ),
                CloudFolderSyncTests.dictionaryEntry(
                    entryType: .correction, original: #"\d+"#, replacement: "#", updatedAt: $0, isRegex: true
                ),
            ] } ?? []
            store.snippets = date.map {
                [CloudFolderSyncTests.snippet(trigger: ";sig", replacement: "Regards", updatedAt: $0)]
            } ?? []
        }

        var count: Int { store.dictionaryEntries.count + store.snippets.count }

        /// Like the app, which has a state for each location and saves it after the pass.
        func sync(_ folder: URL, at now: Date = Date()) async throws {
            var state = states[folder] ?? CloudFolderSyncState()
            _ = try await CloudFolderSyncEngine.sync(
                folderURL: folder, store: store, state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true), now: now
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            states[folder] = try stateDecoder.decode(CloudFolderSyncState.self, from: encoder.encode(state))
        }
    }

    /// The cloud folder and iCloud each have their own state. Entries deleted in one can still be in
    /// the other and are here again after a switch. Nobody added them again, so their deletion must
    /// stay the newer one, or they would return to every device.
    @MainActor
    func testEntriesFromTheOtherSyncLocationDoNotOutrankTheirDeletion() async throws {
        for origin in ICloudEntries.allCases {
            for minutesAhead in [-60.0, 3] {
                for isDeletedHere in [true, false] {
                    // The switch syncs as well, before it leaves the folder.
                    for syncsBeforeTheSwitch in [true, false] {
                        let context = "\(origin), entries \(minutesAhead) minutes ahead, deleted here \(isDeletedHere), "
                            + "synced before the switch \(syncsBeforeTheSwitch)"
                        let suiteName = "CloudFolderSyncSwitch-\(UUID().uuidString)"
                        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
                        defer { defaults.removePersistentDomain(forName: suiteName) }
                        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSwitchFolder")
                        defer { TestSupport.remove(folder) }
                        let iCloud = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSwitchICloud")
                        defer { TestSupport.remove(iCloud) }
                        defaults.set(try folder.bookmarkData(
                            options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
                        ), forKey: "cloudFolderSync.folderBookmark")
                        let added = Date().addingTimeInterval(minutesAhead * 60)
                        // On the Mac, in the cloud folder and in iCloud.
                        let (mac, other, phone) = (LocationDevice(), LocationDevice(), LocationDevice())
                        let controller = try Self.makeAutomaticSyncController(
                            suiteName: suiteName, defaults: defaults, folder: iCloud, store: mac.store, mode: .cloudFolder
                        )
                        defer { controller.deactivate() }
                        await controller.initialSyncTask?.value

                        if origin == .fromThisMac { mac.set(added) }
                        if origin != .fromAnotherDevice {
                            await controller.setMode(.automaticICloud)
                            await controller.setMode(.cloudFolder)
                        }
                        mac.set(added)
                        if origin != .fromThisMac { phone.set(Date().addingTimeInterval(-90 * 60)) }
                        await controller.syncNow()
                        try await other.sync(folder)
                        try await phone.sync(iCloud)
                        XCTAssertEqual([mac.count, other.count, phone.count], [4, 4, 4], context)

                        (isDeletedHere ? mac : other).set(nil)
                        try await other.sync(folder)
                        if syncsBeforeTheSwitch { await controller.syncNow() }
                        await controller.setMode(.automaticICloud)
                        let countInICloud = mac.count
                        await controller.setMode(.cloudFolder)
                        XCTAssertNil(controller.errorMessage, context)
                        for _ in 1...2 {
                            try await other.sync(folder)
                            try await phone.sync(iCloud)
                            await controller.syncNow()
                        }
                        let newDevice = LocationDevice()
                        try await newDevice.sync(folder)

                        // What iCloud got from this Mac is deleted there with the switch. Anything else
                        // is here again. Until the date of a deletion dated ahead, the dates do not tell
                        // that nobody added it again, so it returns to every device.
                        let count = origin == .fromThisMac ? 0 : 4
                        let countElsewhere = minutesAhead > 0 ? count : 0
                        XCTAssertEqual(
                            [countInICloud, mac.count, phone.count, other.count, newDevice.count],
                            [count, count, count, countElsewhere, countElsewhere], context
                        )
                    }
                }
            }
        }
    }

    /// Another device changed the entries in iCloud in the same second in which this Mac sent their
    /// deletion to the folder. The saved state must not round that away.
    @MainActor
    func testEntriesChangedInTheSecondOfTheLastSyncStayDeletedAfterASwitch() async throws {
        let locations = try ["Folder", "ICloud"].map { try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSecond\($0)") }
        defer { locations.forEach(TestSupport.remove) }
        let (folder, iCloud) = (locations[0], locations[1])
        let (mac, other, phone, new) = (LocationDevice(), LocationDevice(), LocationDevice(), LocationDevice())
        let second = Date(timeIntervalSince1970: Self.minutesAgo(60).timeIntervalSince1970.rounded(.down))
        for device in [other, phone] { device.set(second.addingTimeInterval(0.1)) }
        try await other.sync(folder, at: second.addingTimeInterval(0.2))
        try await phone.sync(iCloud, at: second.addingTimeInterval(0.2))
        try await mac.sync(folder, at: second.addingTimeInterval(0.3))
        mac.set(nil)
        try await mac.sync(folder, at: second.addingTimeInterval(0.95))
        try await other.sync(folder, at: second.addingTimeInterval(2))
        XCTAssertEqual([mac.count, other.count, phone.count], [0, 0, 4])

        try await mac.sync(iCloud, at: second.addingTimeInterval(10))
        for seconds in [20.0, 30] {
            for device in [mac, other, new] { try await device.sync(folder, at: second.addingTimeInterval(seconds)) }
        }

        // Back on this Mac from iCloud, but not on the devices that use the folder.
        XCTAssertEqual([mac.count, other.count, new.count], [4, 0, 0])
    }

    /// The same with the stores of the app, and for a recording changed shortly before its deletion.
    @MainActor
    func testRecordingFromTheOtherSyncLocationDoesNotOutrankItsDeletion() async throws {
        for isDeletedHere in [true, false] {
            let context = "deleted here \(isDeletedHere)"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSwitchFolder")
            defer { TestSupport.remove(folder) }
            let iCloud = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSwitchICloud")
            defer { TestSupport.remove(iCloud) }
            let recordID = UUID()
            for location in [folder, iCloud] {
                try Self.writePeerChanges("Original", recordID, at: Self.minutesAgo(3), to: location)
            }
            let macs = try ["unused", "other", "phone"].map { try HistoryMac(deviceId: $0) }
            defer { macs.forEach { $0.remove() } }
            let (mac, other, phone) = (macs[0], macs[1], macs[2])
            mac.defaults.set(try folder.bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
            ), forKey: "cloudFolderSync.folderBookmark")
            let controller = try Self.makeAutomaticSyncController(
                suiteName: mac.suiteName, defaults: mac.defaults, folder: iCloud, store: mac.store, mode: .cloudFolder,
                historySyncPreferences: mac.preferences
            )
            defer { controller.deactivate() }
            func setMode(_ mode: PremiumSyncMode) async throws {
                // The app also syncs on its own two seconds after a change.
                while controller.isSyncing { try await Task.sleep(for: .milliseconds(10)) }
                await controller.setMode(mode)
                XCTAssertEqual(controller.mode, mode, context)
            }
            await controller.initialSyncTask?.value
            try await other.sync(folder)
            try await phone.sync(iCloud)
            for mac in macs {
                XCTAssertEqual(Self.entries(of: mac, recordID), ["Original", "Original", "Original"], context)
            }

            try Self.deleteEverything(isDeletedHere ? mac : other, recordID)
            try await other.sync(folder)
            try await setMode(.automaticICloud)
            try await setMode(.cloudFolder)
            for _ in 1...2 {
                try await other.sync(folder)
                try await phone.sync(iCloud)
                await controller.syncNow()
            }

            XCTAssertNil(controller.errorMessage, context)
            // The Mac keeps its own deletions of recordings and sends them to both locations.
            for mac in [mac, phone] {
                XCTAssertEqual(
                    Self.entries(of: mac, recordID), ["Original", "Original", isDeletedHere ? "gone" : "Original"], context
                )
            }
            XCTAssertEqual(Self.entries(of: other, recordID), ["gone", "gone", "gone"], context)
        }
    }

    /// Added again while the pass that sends their deletion is running, the entries are newer than
    /// its start, also if the app ends before the pass does. The next pass runs after the date of
    /// the deletion.
    @MainActor
    func testEntriesAddedAgainWhileTheirDeletionIsSentStay() async throws {
        for ending: EntriesDevice.Ending? in [nil, .afterStoring] {
            let context = "app ends \(String(describing: ending))"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAddedWhileDeleting")
            defer { TestSupport.remove(folder) }
            let devices = try await Self.devicesSharingEntriesAhead(["mac-a", "mac-b"], in: folder)
            let (mac, other) = (devices[0], devices[1])
            mac.set(nil)
            try await mac.sync(folder, at: 102, endingEarly: ending) { await MainActor.run { mac.set(102.5) } }

            for device in [mac, other, mac] { try await device.sync(folder, at: 210) }
            for device in devices {
                XCTAssertEqual(device.times.map { ($0 * 1_000).rounded() }, [200_004, 200_004, 200_004, 200_004], context)
            }
        }
    }

    /// The deletion has a date ahead as well. The entry added afterwards has to win against it.
    @MainActor
    func testEntriesAddedAgainAfterADeletionDatedAheadStay() async throws {
        for minutesAhead in [3.0, 60] {
            for syncsInBetween in [false, true] {
                let context = "\(minutesAhead) minutes, syncs in between \(syncsInBetween)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAddedAgain")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let date = Self.minutesAgo(-minutesAhead)
                let macs = try await Self.macs(sharingEntriesDated: date, recordID, in: folder)
                defer { macs.forEach { $0.remove() } }

                try Self.deleteEverything(macs[0], recordID)
                if syncsInBetween { try await Self.syncAll(macs, folder) }
                macs[0].dictionaryService.addEntry(type: .correction, original: "teh", replacement: "Added")
                macs[0].snippetService.addSnippet(trigger: ";sig", replacement: "Added")
                try await Self.syncAll(macs, folder)
                XCTAssertEqual(Self.entries(of: macs[0], recordID), ["Added", "Added", "gone"], context)
                try await Self.syncAll(macs, folder, at: date.addingTimeInterval(60))

                for mac in macs {
                    XCTAssertEqual(Self.entries(of: mac, recordID), ["Added", "Added", "gone"], context)
                    XCTAssertEqual(mac.dictionaryService.entries.count, 1, context)
                    XCTAssertEqual(mac.snippetService.snippets.count, 1, context)
                }
            }
        }
    }

    /// The entries were deleted on another device whose clock is ahead, and added again on a Mac
    /// with version 1.9.0. That took the deletion for applied, although its own entries are older
    /// and never reach another device.
    ///
    /// - Parameter times: When they were added, and changed, on that Mac.
    @MainActor
    private static func devicesWithEntriesOlderThanTheirDeletion(
        at deletedAt: TimeInterval, changedAt times: [TimeInterval], in folder: URL, hasRegex: Bool = false
    ) async throws -> (mac: EntriesDevice, other: EntriesDevice) {
        let (mac, other) = try await devicesSharingEntries(in: folder, hasRegex: hasRegex)
        for time in times {
            mac.set(time)
            try await mac.sync(folder, at: time + 1)
        }
        other.set(nil)
        try await other.sync(folder, at: deletedAt)
        try mac.ignoreOperations(in: folder)
        return (mac, other)
    }

    /// Whether the edit was made before the update to this version makes no difference: 1.9.0 did
    /// not note an edit it had not synced either.
    @MainActor
    func testEditOfEntriesOlderThanTheirDeletionReachesEveryDevice() async throws {
        for deletedAt: TimeInterval in [80, 620] {
            for ending: EntriesDevice.Ending? in [nil, .afterWritingFiles, .beforeStoring, .afterStoring] {
                let context = "deleted at \(deletedAt), app ends \(String(describing: ending))"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncEditAfterDeletion")
                defer { TestSupport.remove(folder) }
                let (mac, other) = try await Self.devicesWithEntriesOlderThanTheirDeletion(
                    at: deletedAt, changedAt: [40], in: folder
                )

                mac.set(50)
                try mac.relaunch()
                try await mac.sync(folder, at: 51, endingEarly: ending)
                if ending != nil { try await mac.sync(folder, at: 52) }
                XCTAssertFalse(mac.requiresFollowUpSync, context)
                for device in [other, mac] { try await device.sync(folder, at: deletedAt + 10) }

                XCTAssertEqual(mac.times.count, 3, context)
                for time in mac.times {
                    XCTAssertGreaterThanOrEqual((time * 1_000).rounded(), deletedAt * 1_000 + 2, context)
                }
                XCTAssertEqual(
                    other.times.map { ($0 * 1_000).rounded() }, mac.times.map { ($0 * 1_000).rounded() }, context
                )
                for device in [other, mac] {
                    let written = try await device.sync(folder, at: deletedAt + 20)
                    XCTAssertEqual(written, 0, context)
                    XCTAssertFalse(device.requiresFollowUpSync, context)
                }
            }
        }
    }

    /// Added again with version 1.9.0, but not synced before the update: the saved state knows
    /// neither the entries nor the date of their deletion.
    @MainActor
    func testEntriesAddedAgainJustBeforeTheUpdateReachEveryDevice() async throws {
        // The last deletion is already in the past when the updated app syncs.
        for (deletedAt, syncedAt) in [(80, 51), (620, 51), (80, 100)] as [(TimeInterval, TimeInterval)] {
            for ending: EntriesDevice.Ending? in [nil, .afterWritingFiles, .beforeStoring, .afterStoring] {
                let context = "deleted at \(deletedAt), synced at \(syncedAt), app ends \(String(describing: ending))"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAddedBeforeUpdate")
                defer { TestSupport.remove(folder) }
                let (mac, other) = try await Self.devicesSharingEntries(in: folder)
                other.set(nil)
                try await other.sync(folder, at: deletedAt)
                try mac.deleteLikeVersion190(in: folder)

                mac.set(50)
                try mac.relaunch()
                try await mac.sync(folder, at: syncedAt, endingEarly: ending)
                if ending != nil { try await mac.sync(folder, at: syncedAt + 1) }
                for device in [other, mac] { try await device.sync(folder, at: max(deletedAt, syncedAt) + 10) }

                // Sent by a pass that ended before it stored the later date, they get another one.
                let sentTwice = ending == .afterWritingFiles || ending == .beforeStoring
                let expected = Array(repeating: deletedAt * 1_000 + (sentTwice ? 4 : 2), count: 3)
                for device in [mac, other] {
                    XCTAssertEqual(device.times.map { ($0 * 1_000).rounded() }, expected, context)
                }
                for device in [other, mac] {
                    let written = try await device.sync(folder, at: max(deletedAt, syncedAt) + 20)
                    XCTAssertEqual(written, 0, context)
                    XCTAssertFalse(device.requiresFollowUpSync, context)
                }
            }
        }
    }

    /// Entries older than the last sync came from the other sync location. They were not added again.
    @MainActor
    func testEntriesFromTheOtherSyncLocationDoNotOutrankADeletionAppliedByVersion190() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOtherLocation190")
        defer { TestSupport.remove(folder) }
        let (mac, other) = try await Self.devicesSharingEntries(in: folder)
        other.set(nil)
        try await other.sync(folder, at: 35)
        try mac.deleteLikeVersion190(in: folder)

        mac.set(32)
        for seconds: TimeInterval in [51, 60] {
            for device in [mac, other] { try await device.sync(folder, at: seconds) }
            XCTAssertEqual([mac.times, other.times], [[32, 32, 32], []], "\(seconds)")
        }
    }

    /// Nothing tells an edit that 1.9.0 has synced from an entry that was only added again.
    @MainActor
    func testEntriesOlderThanTheirDeletionStayOnOneMacUntilTheyAreEdited() async throws {
        for times: [TimeInterval] in [[40], [40, 50]] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncNoEditAfterDeletion")
            defer { TestSupport.remove(folder) }
            let (mac, other) = try await Self.devicesWithEntriesOlderThanTheirDeletion(
                at: 80, changedAt: times, in: folder
            )
            let last = try XCTUnwrap(times.last)
            for seconds: TimeInterval in [61, 90] {
                for device in [mac, other] { try await device.sync(folder, at: seconds) }
                XCTAssertEqual([mac.times, other.times], [[last, last, last], []], "\(times), \(seconds)")
            }

            mac.set(100)
            for device in [mac, other] { try await device.sync(folder, at: 101) }
            XCTAssertEqual([mac.times, other.times], [[100, 100, 100], [100, 100, 100]], "\(times)")
        }
    }

    /// Made before the deletion arrived, an edit loses against it.
    @MainActor
    func testEditMadeBeforeTheDeletionArrivedDoesNotOutrankIt() async throws {
        for deletedAt: TimeInterval in [80, 620] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncEditBeforeDeletion")
            defer { TestSupport.remove(folder) }
            let (mac, other) = try await Self.devicesSharingEntries(in: folder)
            other.set(nil)
            try await other.sync(folder, at: deletedAt)

            mac.set(50)
            for seconds in [51, deletedAt + 10] {
                try await mac.sync(folder, at: seconds)
                // Its clock stays ahead.
                try await other.sync(folder, at: seconds + deletedAt)
            }

            XCTAssertEqual([mac.times, other.times], [[], []], "deleted at \(deletedAt)")
        }
    }

    /// Such a deletion comes from a wrong clock. With a date after it, the edit would wait as long.
    @MainActor
    func testEditDoesNotFollowADeletionDatedFarAhead() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncEditFarAhead")
        defer { TestSupport.remove(folder) }
        let (mac, _) = try await Self.devicesWithEntriesOlderThanTheirDeletion(
            at: 25 * 60 * 60, changedAt: [40], in: folder
        )

        mac.set(50)
        try await mac.sync(folder, at: 51)
        let written = try await mac.sync(folder, at: 52)

        XCTAssertEqual(mac.times, [50, 50, 50])
        XCTAssertEqual(written, 0)
        XCTAssertFalse(mac.requiresFollowUpSync)
    }

    private enum Deleter: CaseIterable { case thisMac, anotherDevice, anotherDeviceForVersion190 }

    /// The clock of the device that deletes the entries is ahead. This Mac has carried out the
    /// deletion as well, because its clock was ahead too or because it still had version 1.9.0.
    /// All clocks are right again afterwards. The other Mac does not know the deletion yet.
    @MainActor
    private static func devicesAfterADeletionDatedAhead(
        by deleter: Deleter, at deletedAt: TimeInterval, in folder: URL
    ) async throws -> (mac: EntriesDevice, other: EntriesDevice) {
        let devices = ["mac-a", "mac-b", "mac-c"].map { EntriesDevice($0, hasRegex: true) }
        devices[0].set(10)
        for device in devices { try await device.sync(folder, at: 20) }
        for device in devices { XCTAssertEqual(device.times, [10, 10, 10, 10]) }
        let deletingDevice = deleter == .thisMac ? devices[0] : devices[2]
        deletingDevice.set(nil)
        try await deletingDevice.sync(folder, at: deletedAt)
        switch deleter {
        case .thisMac: break
        case .anotherDevice: try await devices[0].sync(folder, at: deletedAt)
        case .anotherDeviceForVersion190: try devices[0].deleteLikeVersion190(in: folder)
        }
        XCTAssertEqual(devices[0].times, [], "\(deleter)")
        return (devices[0], devices[1])
    }

    /// Otherwise an older edit from another device brings the entries back, but only here: every
    /// other device applies the deletion once its date comes.
    @MainActor
    func testDeletionCarriedOutHereCountsBeforeItsDate() async throws {
        let day: TimeInterval = 24 * 60 * 60
        for deleter in Deleter.allCases {
            // The last one is more than 24 hours ahead in every pass after the clock was set.
            for (deletedAt, counts) in [(620, true), (day + 50, true), (day + 60, false)] as [(TimeInterval, Bool)] {
                let context = "\(deleter), deleted at \(deletedAt)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncCarriedOutDeletion")
                defer { TestSupport.remove(folder) }
                let (mac, other) = try await Self.devicesAfterADeletionDatedAhead(by: deleter, at: deletedAt, in: folder)
                other.set(50)
                try await other.sync(folder, at: 51)

                for seconds: TimeInterval in [52, 53] {
                    try await mac.sync(folder, at: seconds)
                    XCTAssertEqual(mac.times, counts ? [] : [50, 50, 50, 50], context)
                }
                try await other.sync(folder, at: 54)
                XCTAssertEqual(other.times, [50, 50, 50, 50], context)

                for device in [other, mac] { try await device.sync(folder, at: deletedAt + 10) }
                XCTAssertEqual([mac.times, other.times], [counts ? [] : [50, 50, 50, 50], []], context)
                for device in [other, mac] {
                    let written = try await device.sync(folder, at: deletedAt + 20)
                    XCTAssertEqual(written, 0, context)
                    XCTAssertFalse(device.requiresFollowUpSync, context)
                }
            }
        }
    }

    /// That the entries are missing is not enough: this device has deleted them on its own before.
    @MainActor
    func testDeletionNotCarriedOutHereWaitsForItsDate() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncWaitingDeletion")
        defer { TestSupport.remove(folder) }
        let (_, other) = try await Self.devicesAfterADeletionDatedAhead(by: .thisMac, at: 620, in: folder)
        let third = EntriesDevice("mac-d", hasRegex: true)
        try await third.sync(folder, at: 40)
        third.set(nil)
        try await third.sync(folder, at: 45)
        other.set(50)
        for device in [other, third] { try await device.sync(folder, at: 51) }
        XCTAssertEqual(third.times, [50, 50, 50, 50])

        try await third.sync(folder, at: 630)
        XCTAssertEqual(third.times, [])
    }

    /// The entries got a date ahead while this Mac's clock was. Their deletion gets a later one, so
    /// it is held back from the start.
    @MainActor
    func testOwnDeletionOfEntriesDatedAheadCountsAtOnce() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOwnDeletionAhead")
        defer { TestSupport.remove(folder) }
        let (mac, other) = try await Self.devicesSharingEntries(in: folder)
        mac.set(1000)
        try await mac.sync(folder, at: 1000)
        mac.set(nil)
        try await mac.sync(folder, at: 51)

        other.set(52)
        for device in [other, mac] { try await device.sync(folder, at: 53) }
        XCTAssertEqual([mac.times, other.times], [[], [52, 52, 52]])

        for device in [other, mac] { try await device.sync(folder, at: 1010) }
        XCTAssertEqual([mac.times, other.times], [[], []])
    }

    /// Version 1.9.0 ignored the deletion here, so the entries still follow the other devices.
    @MainActor
    func testEntriesThatOutlivedTheirDeletionStillGetEdits() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOutlivedDeletion")
        defer { TestSupport.remove(folder) }
        let (mac, _) = try await Self.devicesWithEntriesOlderThanTheirDeletion(
            at: 620, changedAt: [40], in: folder, hasRegex: true
        )
        let third = EntriesDevice("mac-c", hasRegex: true)
        try await third.sync(folder, at: 42)
        third.set(45)
        for device in [third, mac] { try await device.sync(folder, at: 46) }

        XCTAssertEqual([mac.times, third.times], [[45, 45, 45, 45], [45, 45, 45, 45]])
    }

    /// Added again on this Mac, the entries win against the deletion and against an edit another
    /// device made without knowing it.
    @MainActor
    func testEntriesAddedAgainAfterADeletionCarriedOutHereReachEveryDevice() async throws {
        for deleter in Deleter.allCases {
            // Passes before they are added again: none, with the clock still ahead, with the right one.
            for passes: [TimeInterval] in [[], [630], [52]] {
                let context = "\(deleter), passes \(passes)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAddedAfterCarriedOut")
                defer { TestSupport.remove(folder) }
                let (mac, other) = try await Self.devicesAfterADeletionDatedAhead(by: deleter, at: 620, in: folder)
                for seconds in passes { try await mac.sync(folder, at: seconds) }
                other.set(58)
                try await other.sync(folder, at: 59)

                mac.set(55)
                try await mac.sync(folder, at: 60)
                func milliseconds(_ device: EntriesDevice) -> [Double] { device.times.map { ($0 * 1_000).rounded() } }
                let expected: [Double] = [620_002, 620_002, 620_002, 620_002]
                XCTAssertEqual(milliseconds(mac), expected, context)

                for device in [other, mac] { try await device.sync(folder, at: 640) }
                XCTAssertEqual([milliseconds(mac), milliseconds(other)], [expected, expected], context)
                for device in [other, mac] {
                    let written = try await device.sync(folder, at: 650)
                    XCTAssertEqual(written, 0, context)
                    XCTAssertFalse(device.requiresFollowUpSync, context)
                }
            }
        }
    }

    /// Windows before 1.2.0 gives a regex correction and its deletion the ID of a plain one. Such a
    /// deletion does not reach the regex here, so it must not hold back a change of it either.
    @MainActor
    func testCarriedOutDeletionUnderTheOldIDOfARegexCorrection() async throws {
        let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: #"\d+"#)
        /// - Parameter isRegex: `nil` as from a device that does not know regex corrections.
        func write(_ replacement: String, at seconds: TimeInterval, isRegex: Bool?, to folder: URL) throws {
            let operation = CloudFolderSyncOperation.upsertDictionary(
                Self.dictionaryEntry(
                    entryType: .correction, original: #"\d+"#, replacement: replacement, updatedAt: Self.date(seconds),
                    isRegex: isRegex == true, isRegexFieldPresent: isRegex != nil
                ), itemID: oldID, deviceId: "older"
            )
            var object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Self.entitlementEncoder.encode(operation)) as? [String: Any]
            )
            object["schemaVersion"] = 1
            let directory = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/older")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object)
                .write(to: directory.appendingPathComponent("\(operation.operationId).json"))
        }
        for regexIsHere in [true, false] {
            let context = "regex is here \(regexIsHere)"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncCarriedOutOldID")
            defer { TestSupport.remove(folder) }
            let store = InMemoryUserDataSyncStore()
            var state = CloudFolderSyncState(deviceId: "mac")
            if regexIsHere { try write("old", at: 10, isRegex: true, to: folder) }
            for seconds: TimeInterval in [20, 21] { _ = try await Self.sync(folder, store, &state, at: seconds) }
            XCTAssertEqual(store.dictionaryEntries.map(\.replacement), regexIsHere ? ["old"] : [], context)

            let deletion = CloudFolderSyncOperation.delete(
                collection: .dictionary, itemID: oldID, deviceId: "older", deletedAt: Self.date(620)
            )
            try Self.writeOperation(deletion, to: folder)
            state.appliedOperationIDs.insert(deletion.operationId)
            try write("new", at: 50, isRegex: regexIsHere ? nil : true, to: folder)
            _ = try await Self.sync(folder, store, &state, at: 51)

            XCTAssertEqual(store.dictionaryEntries.map(\.replacement), regexIsHere ? ["new"] : [], context)
            XCTAssertEqual(store.dictionaryEntries.map(\.isRegex), regexIsHere ? [true] : [], context)
        }
    }

    /// Windows before 1.2.0 gives "Straße" an ID of its own, but only entries spelled like that tell
    /// so. The entry here is "Strasse", and the edit from the other device brings the old ID along.
    @MainActor
    func testCarriedOutDeletionUnderAnOldIDOfAnotherSpelling() async throws {
        let oldID = "dictionary:correction:straße"
        func write(_ original: String, _ replacement: String, at seconds: TimeInterval, to folder: URL) throws {
            try Self.writeOperation(.upsertDictionary(
                Self.dictionaryEntry(
                    entryType: .correction, original: original, replacement: replacement, updatedAt: Self.date(seconds)
                ), itemID: UserDataSyncIdentity.dictionaryItemID(
                    entryType: UserDataSyncDictionaryEntryType.correction, original: original
                ), deviceId: "older"
            ), to: folder)
        }
        for entryIsHere in [true, false] {
            let context = "entry is here \(entryIsHere)"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncCarriedOutSpelling")
            defer { TestSupport.remove(folder) }
            let store = InMemoryUserDataSyncStore()
            var state = CloudFolderSyncState(deviceId: "mac")
            if entryIsHere { try write("Strasse", "old", at: 10, to: folder) }
            for seconds: TimeInterval in [20, 21] { _ = try await Self.sync(folder, store, &state, at: seconds) }
            XCTAssertEqual(store.dictionaryEntries.map(\.replacement), entryIsHere ? ["old"] : [], context)

            let deletion = CloudFolderSyncOperation.delete(
                collection: .dictionary, itemID: oldID, deviceId: "older", deletedAt: Self.date(620)
            )
            try Self.writeOperation(deletion, to: folder)
            state.appliedOperationIDs.insert(deletion.operationId)
            try write("Straße", "new", at: 50, to: folder)
            for seconds: TimeInterval in [51, 52] { _ = try await Self.sync(folder, store, &state, at: seconds) }

            XCTAssertEqual(store.dictionaryEntries.map(\.replacement), entryIsHere ? ["new"] : [], context)
        }
    }

    /// The same with the stores of the app, and for a recording.
    @MainActor
    func testRecordingsStayDeletedByADeletionCarriedOutHere() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncCarriedOutRecording")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let macs = try await Self.macsSharingEntries(recordID, in: folder)
        defer { macs.forEach { $0.remove() } }
        let date = Self.minutesAgo(-10)
        try Self.writePeerChanges(nil, recordID, at: date, to: folder)
        try await macs[0].sync(folder, at: date)
        XCTAssertEqual(Self.entries(of: macs[0], recordID), ["gone", "gone", "gone"])

        try Self.writePeerChanges("Edited", recordID, at: Self.minutesAgo(1), to: folder)
        for mac in macs { try await mac.sync(folder) }
        XCTAssertEqual(Self.entries(of: macs[0], recordID), ["gone", "gone", "gone"])
        XCTAssertEqual(Self.entries(of: macs[1], recordID), ["Edited", "Edited", "Edited"])

        for mac in macs { try await mac.sync(folder, at: date) }
        for mac in macs { XCTAssertEqual(Self.entries(of: mac, recordID), ["gone", "gone", "gone"]) }
    }

    /// A device that was away does not know the deletion yet. It must not outrank it.
    @MainActor
    func testDeletionDatedAheadReachesADeviceThatWasAway() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletedAheadWhileAway")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let macs = try await Self.macsSharingEntries(recordID, in: folder)
        defer { macs.forEach { $0.remove() } }
        try Self.writePeerChanges(nil, recordID, at: Self.minutesAgo(-3), to: folder)

        try await Self.syncAll([macs[0]], folder)
        XCTAssertEqual(Self.entries(of: macs[0], recordID), ["gone", "gone", "gone"])
        XCTAssertEqual(Self.entries(of: macs[1], recordID), ["Original", "Original", "Original"])
        try await Self.syncAll([macs[1], macs[0]], folder)

        for mac in macs { XCTAssertEqual(Self.entries(of: mac, recordID), ["gone", "gone", "gone"]) }
    }

    @MainActor
    func testHeldBackChangesAreAppliedOnceTheirDateComes() async throws {
        for (text, expected) in [("Received", "Received"), (nil, "gone")] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHeldBack")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            let macs = try await Self.macsSharingEntries(recordID, in: folder)
            defer { macs.forEach { $0.remove() } }
            let date = Self.minutesAgo(-60)
            try Self.writePeerChanges(text, recordID, at: date, to: folder)

            for mac in macs {
                let result = try await mac.sync(folder)
                XCTAssertEqual(Self.entries(of: mac, recordID), ["Original", "Original", "Original"])
                XCTAssertEqual(
                    try XCTUnwrap(result.heldBackUntil).timeIntervalSince(date), -5 * 60, accuracy: 0.01
                )
                try await mac.sync(folder, at: date)
                XCTAssertEqual(Self.entries(of: mac, recordID), [expected, expected, expected])
            }
        }
    }

    private enum Change { case everything, onlyTheText, deletion }

    @MainActor
    private static func make(_ change: Change, on mac: HistoryMac, _ recordID: UUID, text: String) throws {
        switch change {
        case .everything:
            try editEverything(mac, recordID, text: text)
        case .onlyTheText:
            mac.historyService.updateRecord(
                try XCTUnwrap(mac.historyService.record(withID: recordID)), finalText: text
            )
        case .deletion:
            try deleteEverything(mac, recordID)
        }
    }

    /// Two devices that change the same version ahead of the clock give their changes the same
    /// date. Every device then takes the same one, and what remains is complete.
    @MainActor
    func testConcurrentChangesOfAnEntryDatedAheadEndUpTheSameEverywhere() async throws {
        for (first, second) in [
            (Change.everything, Change.everything), (.deletion, .everything), (.everything, .deletion),
            (.deletion, .onlyTheText), (.onlyTheText, .deletion),
        ] {
            for deviceIDs in [["mac-a", "mac-b", "mac-c"], ["mac-b", "mac-c", "mac-a"], ["mac-c", "mac-a", "mac-b"]] {
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameDateAhead")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let macs = try await Self.macs(deviceIDs, sharingEntriesDated: Self.minutesAgo(-3), recordID, in: folder)
                defer { macs.forEach { $0.remove() } }

                try Self.make(first, on: macs[0], recordID, text: "First")
                try Self.make(second, on: macs[1], recordID, text: "Second")
                // The third device sees the first change alone, also when that loses.
                try await macs[0].sync(folder)
                try await macs[2].sync(folder)
                try await Self.syncAll([macs[1], macs[2], macs[0]], folder)

                let results = macs.map { Self.everything(of: $0, recordID) }
                let context = "\(first) \(second) \(deviceIDs)"
                XCTAssertEqual(results[1], results[0], context)
                XCTAssertEqual(results[2], results[0], context)
                XCTAssertEqual(Set(results[0].dropFirst(2).map { $0 == "gone" }).count, 1, "\(context) \(results[0])")
            }
        }
    }

    /// The deletion of the record wins against the first edit and loses against the second one, all
    /// with the same date. A device that has already applied it still takes the second edit.
    /// Dictionary entries and snippets stay deleted.
    @MainActor
    func testEditArrivingAfterADeletionWithTheSameDateBringsTheRecordBack() async throws {
        for observer in ["mac-0", "mac-d"] {
            for change in [Change.everything, .onlyTheText] {
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameDateDeletion")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let macs = try await Self.macs(
                    ["mac-a", "mac-b", "mac-c", observer], sharingEntriesDated: Self.minutesAgo(-3), recordID, in: folder
                )
                defer { macs.forEach { $0.remove() } }
                try Self.make(.everything, on: macs[0], recordID, text: "First")
                try Self.make(.deletion, on: macs[1], recordID, text: "")
                try Self.make(change, on: macs[2], recordID, text: "Second")

                for index in [0, 1, 3] { try await macs[index].sync(folder) }
                XCTAssertEqual(Self.everything(of: macs[3], recordID), Array(repeating: "gone", count: 6))
                try await Self.syncAll([macs[2], macs[3], macs[0], macs[1]], folder)

                // Edited in the text only, the record takes its other parts from the first edit.
                let expected = change == .everything
                    ? ["gone", "gone", "Second", "completed", "Second", "Berta"]
                    : ["gone", "gone", "Second", "completed", "First", "Berta"]
                for mac in macs { XCTAssertEqual(Self.everything(of: mac, recordID), expected, "\(observer) \(change)") }
            }
        }
    }

    /// Sync files keep milliseconds. A deletion a fraction of one later than an edit has the same
    /// date there, and the Mac that deleted the record must not count that fraction either.
    @MainActor
    func testEditInTheSameMillisecondAsTheDeletionBringsTheRecordBack() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameMillisecond")
        defer { TestSupport.remove(folder) }
        let macs = try ["mac-a", "mac-b", "mac-c"].map { try HistoryMac(deviceId: $0) }
        defer { macs.forEach { $0.remove() } }
        let recordID = UUID()
        try Self.addRecordWithAllParts(recordID, to: macs[0])
        let record = try XCTUnwrap(macs[0].historyService.record(withID: recordID))
        (record.speakerTranscriptUpdatedAt, record.speakerNamesUpdatedAt) = (Self.minutesAgo(2), Self.minutesAgo(2))
        try await Self.syncUntilQuiet([macs[0], macs[1]], folder)

        let date = UserDataSyncDate.rightAfter(Self.minutesAgo(1))
        try macs[0].delete(recordID)
        macs[0].preferences.recordExplicitDeletions([recordID: date.addingTimeInterval(0.0004)])
        try Self.edit(recordID, on: macs[1])
        try XCTUnwrap(macs[1].historyService.record(withID: recordID)).contentUpdatedAt = date
        // The Mac with the edit does not sync again.
        for index in [0, 1, 2, 0] { try await macs[index].sync(folder) }

        for mac in macs { XCTAssertEqual(mac.parts(of: recordID)?.text, "Edited") }
    }

    // MARK: - Changes in the same millisecond

    /// What a device does to a record. Only the text and the transcript keep a deleted one.
    private enum HistoryChange: CaseIterable {
        case deletion, text, transcript, inbox, name, removedName

        var isEdit: Bool { self == .text || self == .transcript }
    }

    private struct ConcurrentChange {
        let recordID = UUID()
        let changes: [HistoryChange]
        /// Apart from the same whole millisecond, for the first and the second device.
        let offsets: [Double]

        /// What all devices end up with.
        func outcome(_ deviceIDs: [String]) -> String {
            let written = offsets.map { $0.rounded() }
            let winner = written[0] == written[1]
                ? (deviceIDs[0] > deviceIDs[1] ? 0 : 1) : (written[0] > written[1] ? 0 : 1)
            if changes.contains(.deletion), !changes[winner].isEdit { return "gone" }
            return CloudFolderSyncTests.value(of: changes[winner], by: winner)
        }
    }

    private static func value(of change: HistoryChange, by device: Int) -> String {
        switch change {
        case .deletion: "gone"
        case .text, .transcript, .name: ["First", "Second"][device]
        case .inbox: ["completed", "open"][device]
        case .removedName: "no name"
        }
    }

    @MainActor
    private static func make(
        _ change: HistoryChange, by device: Int, on mac: HistoryMac, _ recordID: UUID, at date: Date
    ) throws {
        if change == .deletion {
            try mac.delete(recordID)
            mac.preferences.recordExplicitDeletions([recordID: date])
            return
        }
        let record = try XCTUnwrap(mac.historyService.record(withID: recordID))
        let value = value(of: change, by: device)
        switch change {
        case .deletion: break
        case .text:
            mac.historyService.updateRecord(record, finalText: value)
            record.contentUpdatedAt = date
        case .transcript:
            record.speakerTranscript = SpeakerTranscript(source: .localDiarizer, segments: [
                SpeakerTranscriptSegment(text: value, start: 0, end: 1, speakerID: "S1"),
            ])
            record.speakerTranscriptUpdatedAt = date
        case .inbox:
            record.inboxStateRaw = value
            record.inboxUpdatedAt = date
        case .name, .removedName:
            let previous = try XCTUnwrap(record.speakerNames)
            var names = previous
            names.setName(change == .name ? value : "", for: "S1")
            record.speakerNames = names.stamped(against: previous, at: date)
            record.speakerNamesUpdatedAt = date
        }
        try XCTUnwrap(record.modelContext).save()
    }

    @MainActor
    private static func outcome(of change: ConcurrentChange, on mac: HistoryMac) -> String {
        guard let record = mac.historyService.record(withID: change.recordID) else { return "gone" }
        return switch change.changes.first(where: { $0 != .deletion }) {
        case .text: record.finalText
        case .transcript: record.speakerTranscript?.segments.map(\.text).joined() ?? "no transcript"
        case .inbox: record.inboxStateRaw
        case .name, .removedName: record.speakerNames?.displayName(for: "S1") ?? "no name"
        case .deletion, nil: "record"
        }
    }

    /// Two devices change or delete the same record in the same millisecond. The dates here also
    /// have the fraction that the files leave out, and it must not count on any device: neither
    /// for the change made here nor for one received, however they arrive and also after the app
    /// was opened again. One millisecond apart, the later change wins.
    @MainActor
    private func assertConcurrentChangesEndUpTheSame(
        _ pairs: [[HistoryChange]], relaunches: Bool, line: UInt = #line
    ) async throws {
        let offsets: [[Double]] = [
            [0, 0], [0.4, 0], [-0.4, 0], [0, 0.4], [0, -0.4], [0.4, -0.4], [-0.4, 0.4], [1, 0], [0, 1],
        ]
        let changes = pairs.flatMap { pair in offsets.map { ConcurrentChange(changes: pair, offsets: $0) } }
        for deviceIDs in [["mac-a", "mac-c", "mac-b"], ["mac-c", "mac-a", "mac-b"]] {
            for arrivals in relaunches ? [[0, 2, 1, 2, 0]] : [[0, 2, 1, 2, 0], [1, 2, 0, 2, 1]] {
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameMillisecond")
                defer { TestSupport.remove(folder) }
                let macs = try deviceIDs.map(HistoryMac.init)
                defer { macs.forEach { $0.remove() } }
                for change in changes {
                    for component in UserDataSyncHistoryComponent.allCases where component != .audio {
                        try Self.writeOperation(Self.peerHistoryChange(
                            component, recordID: change.recordID, text: "Original", updatedAt: Self.minutesAgo(20)
                        ), to: folder)
                    }
                }
                for mac in macs { try await mac.sync(folder) }

                let millisecond = UserDataSyncDate.rightAfter(Self.minutesAgo(1))
                for change in changes {
                    for device in [0, 1] {
                        try Self.make(
                            change.changes[device], by: device, on: macs[device], change.recordID,
                            at: millisecond.addingTimeInterval(change.offsets[device] / 1_000)
                        )
                    }
                }
                let context = "device IDs \(deviceIDs), arrivals \(arrivals)"
                func assertOutcomes(of changes: [ConcurrentChange], _ moment: String) {
                    for change in changes {
                        XCTAssertEqual(
                            macs.map { Self.outcome(of: change, on: $0) },
                            Array(repeating: change.outcome(deviceIDs), count: 3),
                            "\(change.changes) \(change.offsets), \(context), \(moment)", line: line
                        )
                    }
                }
                for index in arrivals {
                    if relaunches { try macs[index].relaunch() }
                    try await macs[index].sync(folder)
                }
                // A transcript only brings a deleted record back once its text was sent again.
                assertOutcomes(
                    of: changes.filter { !$0.changes.contains(.deletion) || !$0.changes.contains(.transcript) },
                    "once every device has seen both"
                )

                var writes = [Int]()
                for _ in 1...4 {
                    writes.append(0)
                    for mac in macs {
                        if relaunches { try mac.relaunch() }
                        let result = try await mac.sync(folder)
                        writes[writes.count - 1] += result.operationsWritten + result.mutationsApplied
                    }
                }
                XCTAssertEqual(writes.suffix(2), [0, 0], "\(context), \(writes)", line: line)
                assertOutcomes(of: changes, "at the end")
            }
        }
    }

    @MainActor
    func testDeletionAndEditInTheSameMillisecondEndUpTheSameEverywhere() async throws {
        try await assertConcurrentChangesEndUpTheSame([
            [.deletion, .text], [.text, .deletion], [.deletion, .transcript], [.transcript, .deletion],
            [.deletion, .inbox], [.name, .deletion],
        ], relaunches: false)
    }

    @MainActor
    func testDeletionAndEditInTheSameMillisecondEndUpTheSameAfterARelaunch() async throws {
        try await assertConcurrentChangesEndUpTheSame([
            [.deletion, .text], [.text, .deletion], [.deletion, .transcript], [.transcript, .deletion],
            [.deletion, .inbox], [.name, .deletion],
        ], relaunches: true)
    }

    @MainActor
    func testEditsInTheSameMillisecondEndUpTheSameEverywhere() async throws {
        try await assertConcurrentChangesEndUpTheSame([
            [.text, .text], [.transcript, .transcript], [.inbox, .inbox],
            [.name, .name], [.name, .removedName], [.removedName, .name],
        ], relaunches: false)
    }

    @MainActor
    func testEditsInTheSameMillisecondEndUpTheSameAfterARelaunch() async throws {
        try await assertConcurrentChangesEndUpTheSame([
            [.text, .text], [.transcript, .transcript], [.inbox, .inbox],
            [.name, .name], [.name, .removedName], [.removedName, .name],
        ], relaunches: true)
    }

    /// The same for the recording. Its description only changes when another device sends one.
    @MainActor
    func testAudioInTheSameMillisecondComesFromTheWinningDevice() async throws {
        for peer in ["a", "z"] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameMillisecondAudio")
            defer { TestSupport.remove(folder) }
            let mac = try HistoryMac(deviceId: "m")
            defer { mac.remove() }
            let cases: [(UUID, Double, Double)] = [-0.4, 0, 0.4].flatMap { offset in
                [-1, 0, 1].map { (UUID(), offset, $0) }
            }
            for (recordID, _, _) in cases {
                for component in [UserDataSyncHistoryComponent.content, .audio] {
                    try Self.writeOperation(Self.peerHistoryChange(
                        component, recordID: recordID, text: "Original", updatedAt: Self.minutesAgo(20)
                    ), to: folder)
                }
            }
            try await mac.sync(folder)

            let millisecond = UserDataSyncDate.rightAfter(Self.minutesAgo(1))
            for (recordID, offset, distance) in cases {
                let record = try XCTUnwrap(mac.historyService.record(withID: recordID))
                XCTAssertNotNil(record.remoteAudioRelativePath)
                record.remoteAudioRelativePath = "assets/history/here.wav"
                record.audioUpdatedAt = millisecond.addingTimeInterval(offset / 1_000)
                try Self.writeOperation(Self.peerHistoryChange(
                    .audio, recordID: recordID, updatedAt: millisecond.addingTimeInterval(distance / 1_000), deviceId: peer
                ), to: folder)
            }
            try await mac.sync(folder)
            for (recordID, offset, distance) in cases {
                let isReplaced = distance > 0 || (distance == 0 && peer > "m")
                XCTAssertEqual(
                    try mac.receivedAudio(of: recordID)?.relativeAssetPath,
                    isReplaced ? "assets/history/recording.wav" : "assets/history/here.wav",
                    "From \(peer), here \(offset) ms, there \(distance) ms"
                )
            }
        }
    }

    /// Another device sends the recording this Mac already has with the same date, for example after
    /// its sync started over. There is nothing to take over, so it stays this Mac's own.
    @MainActor
    func testSameAudioInTheSameMillisecondIsNotTakenOver() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameMillisecondSameAudio")
        defer { TestSupport.remove(folder) }
        let mac = try HistoryMac(deviceId: "m")
        defer { mac.remove() }
        let millisecond = UserDataSyncDate.rightAfter(Self.minutesAgo(1))
        for offset in [-0.4, 0, 0.4] {
            for distance in [0.0, 1] {
                let recordID = UUID()
                for component in [UserDataSyncHistoryComponent.content, .audio] {
                    try Self.writeOperation(Self.peerHistoryChange(
                        component, recordID: recordID, text: "Original", updatedAt: Self.minutesAgo(20)
                    ), to: folder)
                }
                try await mac.sync(folder)
                let record = try XCTUnwrap(mac.historyService.record(withID: recordID))
                let date = millisecond.addingTimeInterval(offset / 1_000)
                record.audioUpdatedAt = date

                try Self.writeOperation(Self.peerHistoryChange(
                    .audio, recordID: recordID, updatedAt: millisecond.addingTimeInterval(distance / 1_000), deviceId: "z"
                ), to: folder)
                let result = try await mac.sync(folder)
                let context = "here \(offset) ms, there \(distance) ms"
                XCTAssertEqual(result.mutationsApplied, distance > 0 ? 1 : 0, context)
                XCTAssertEqual(record.audioUpdatedAt == date, distance == 0, context)
            }
        }
    }

    /// While a device that does not know transcripts syncs here, a new transcript waits on this Mac.
    /// The folder then only has the one another device sent in the same millisecond, and whether
    /// that one outlives a deletion decides here too.
    @MainActor
    func testDeletionInTheSameMillisecondAsAWaitingTranscript() async throws {
        for (sender, deleter) in [("a", "k"), ("k", "a")] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameMillisecondWaiting")
            defer { TestSupport.remove(folder) }
            let mac = try HistoryMac(deviceId: "m")
            defer { mac.remove() }
            let offsets = [-0.4, 0, 0.4]
            let recordIDs = offsets.map { _ in UUID() }
            for recordID in recordIDs {
                for component in [UserDataSyncHistoryComponent.content, .transcript] {
                    try Self.writeOperation(Self.peerHistoryChange(
                        component, recordID: recordID, text: "Original", updatedAt: Self.minutesAgo(20)
                    ), to: folder)
                }
            }
            try await mac.sync(folder)
            try Self.entitlementEncoder.encode(CloudFolderSyncDeviceRecord(
                deviceId: "old", platform: "macOS", appVersion: "1.7.0", updatedAt: Date(), name: "Old Mac"
            )).write(to: CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("devices/old.json"))

            let millisecond = UserDataSyncDate.rightAfter(Self.minutesAgo(1))
            for (recordID, offset) in zip(recordIDs, offsets) {
                try Self.make(
                    .transcript, by: 0, on: mac, recordID, at: millisecond.addingTimeInterval(offset / 1_000)
                )
                try Self.writeOperation(Self.peerHistoryChange(
                    .transcript, recordID: recordID, updatedAt: millisecond, deviceId: sender
                ), to: folder)
                try Self.writeOperation(.deleteHistory(
                    recordID: recordID, generation: "history-v1", deviceId: deleter, deletedAt: millisecond
                ), to: folder)
            }
            try await mac.sync(folder)
            XCTAssertFalse(try Self.publishedOperations(in: folder).contains {
                $0.deviceId == "m" && $0.historyComponent == .transcript
            })
            for (recordID, offset) in zip(recordIDs, offsets) {
                XCTAssertEqual(
                    mac.historyService.record(withID: recordID) != nil, sender > deleter,
                    "From \(sender), deleted by \(deleter), here \(offset) ms"
                )
            }
        }
    }

    /// The folder has lost the inbox state this Mac sent, and still has one that lost against it in
    /// the same millisecond. When the record then outlives a deletion, the losing one stays out.
    @MainActor
    func testInboxStateThatLostInTheSameMillisecondStaysOutAfterADeletion() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameMillisecondInbox")
        defer { TestSupport.remove(folder) }
        let mac = try HistoryMac(deviceId: "m")
        let other = try HistoryMac(deviceId: "other")
        defer { [mac, other].forEach { $0.remove() } }
        let offsets = [-0.4, 0, 0.4]
        let recordIDs = offsets.map { _ in UUID() }
        for recordID in recordIDs {
            for component in [UserDataSyncHistoryComponent.content, .inbox] {
                try Self.writeOperation(Self.peerHistoryChange(
                    component, recordID: recordID, text: "Original", updatedAt: Self.minutesAgo(20)
                ), to: folder)
            }
        }
        try await mac.sync(folder)

        let millisecond = UserDataSyncDate.rightAfter(Self.minutesAgo(1))
        for (recordID, offset) in zip(recordIDs, offsets) {
            try Self.make(.inbox, by: 0, on: mac, recordID, at: millisecond.addingTimeInterval(offset / 1_000))
            try Self.writeOperation(Self.peerHistoryChange(
                .inbox, recordID: recordID, inboxState: "open", updatedAt: millisecond, deviceId: "a"
            ), to: folder)
        }
        try await mac.sync(folder)
        for recordID in recordIDs { XCTAssertEqual(mac.parts(of: recordID)?.inbox, "completed") }

        let sent = Self.operationFiles(folder: folder, deviceId: "m")
        XCTAssertEqual(sent.count, recordIDs.count)
        for file in sent { try FileManager.default.removeItem(at: file) }
        for recordID in recordIDs {
            try Self.writeOperation(.deleteHistory(
                recordID: recordID, generation: "history-v1", deviceId: "a", deletedAt: millisecond.addingTimeInterval(1)
            ), to: folder)
            try Self.writeOperation(Self.peerHistoryChange(
                .content, recordID: recordID, updatedAt: millisecond.addingTimeInterval(2), deviceId: "a"
            ), to: folder)
        }
        try await Self.syncUntilQuiet([mac, other], folder)
        for (recordID, offset) in zip(recordIDs, offsets) {
            for device in [mac, other] {
                XCTAssertEqual(device.parts(of: recordID)?.text, "Edited", "\(offset) ms")
                XCTAssertEqual(device.parts(of: recordID)?.inbox, "completed", "\(offset) ms")
            }
        }
    }

    /// The same for terms, corrections and snippets. Here a deletion wins with the same date.
    @MainActor
    func testEntriesChangedInTheSameMillisecondEndUpTheSameEverywhere() async throws {
        for ids in [["mac-a", "mac-c", "mac-b"], ["mac-c", "mac-a", "mac-b"]] {
            for (order, relaunches) in [([0, 2, 1], false), ([1, 2, 0], false), ([0, 2, 1], true)] {
                for (first, second) in [
                    (-0.4, nil), (0.4, nil), (1, nil), (0, 0), (-0.4, 0.4), (0.4, -0.4), (0, 1),
                ] as [(Double, Double?)] {
                    let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSameMillisecondEntries")
                    defer { TestSupport.remove(folder) }
                    let devices = try await Self.devicesSharingEntriesAhead(ids, in: folder)
                    devices[0].set(200.002 + first / 1_000, text: "First")
                    // Entries deleted here are dated two milliseconds after their last change.
                    devices[1].set(second.map { 200.002 + $0 / 1_000 }, text: "Second")
                    for time in [101.0, 102, 103] {
                        for index in order {
                            if relaunches { try devices[index].relaunch() }
                            let sent = try await devices[index].sync(folder, at: time)
                            if time == 103 { XCTAssertEqual(sent, 0) }
                        }
                    }

                    let written = (first.rounded(), second.map { $0.rounded() })
                    let expected: String? = if let other = written.1 {
                        written.0 == other ? (ids[0] > ids[1] ? "First" : "Second") : (written.0 > other ? "First" : "Second")
                    } else {
                        written.0 > 0 ? "First" : nil
                    }
                    for device in devices {
                        XCTAssertEqual(
                            device.texts, expected.map { Array(repeating: $0, count: 3) } ?? [],
                            "\(ids) \(order) \(first) \(String(describing: second)), relaunches: \(relaunches)"
                        )
                        XCTAssertEqual(device.times.count, expected == nil ? 0 : 4)
                    }
                }
            }
        }
    }

    // MARK: - Deletions and edits with the same date

    private static let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]

    /// Three devices that share entries dated 200 seconds, ahead of their clocks. What is changed
    /// next gets the date 200.002.
    @MainActor
    private static func devicesSharingEntriesAhead(_ deviceIDs: [String], in folder: URL) async throws -> [EntriesDevice] {
        let devices = deviceIDs.map { EntriesDevice($0, hasRegex: true) }
        devices[0].set(200)
        for device in devices { try await device.sync(folder, at: 100) }
        for device in devices { XCTAssertEqual(device.times, [200, 200, 200, 200]) }
        return devices
    }

    /// The dates of the published deletions, in milliseconds.
    private static func deletionDates(in folder: URL, by deviceID: String? = nil) throws -> [Int] {
        try publishedOperations(in: folder)
            .filter { $0.kind == .delete && (deviceID == nil || $0.deviceId == deviceID) }
            .map { Int(($0.updatedAt.timeIntervalSince(date(0)) * 1_000).rounded()) }.sorted()
    }

    /// Versions that let the device decide between a deletion and an edit with the same date only
    /// agree with the others if nothing but deletions has the newest date.
    private static func assertEarlierVersionsDelete(
        in folder: URL, _ context: String, line: UInt = #line
    ) throws {
        for (itemID, operations) in Dictionary(grouping: try publishedOperations(in: folder), by: \.itemId) {
            let newest = operations.map(\.updatedAt).max()
            XCTAssertTrue(
                operations.filter { $0.updatedAt == newest }.allSatisfy { $0.kind == .delete }, "\(context) \(itemID)", line: line
            )
        }
    }

    @MainActor
    func testDeletionWinsAgainstAnEditWithTheSameDate() async throws {
        for ids in Self.orders {
            for order in Self.orders {
                let context = "device IDs \(ids), order \(order)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncTiedDeletion")
                defer { TestSupport.remove(folder) }
                let devices = try await Self.devicesSharingEntriesAhead(ids.map { "mac-\($0)" }, in: folder)

                devices[0].set(200.002)
                devices[1].set(nil)
                for index in order { try await devices[index].sync(folder, at: 101) }
                for index in order { try await devices[index].sync(folder, at: 102) }
                let newDevice = EntriesDevice("new")
                for device in devices + [newDevice] {
                    let sent = try await device.sync(folder, at: 103)
                    XCTAssertEqual(sent, 0, context)
                    XCTAssertEqual(device.times, [], context)
                }

                XCTAssertEqual(Set(try Self.deletionDates(in: folder)), [200_002, 200_003], context)
                try Self.assertEarlierVersionsDelete(in: folder, context)
            }
        }
    }

    /// A device that leaves out fields gets its edit completed by the Mac, which sends it again
    /// with the same date. The deletion wins against both, whenever it arrives.
    @MainActor
    func testDeletionWinsAgainstTheCopyOfAnEditWithTheSameDate() async throws {
        for ids in Self.orders {
            for deletesFirst in [false, true] {
                let context = "device IDs \(ids), deletes first \(deletesFirst)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncTiedCopy")
                defer { TestSupport.remove(folder) }
                let (mac, other) = (EntriesDevice("device-\(ids[0])"), EntriesDevice("device-\(ids[1])"))
                mac.set(200)
                for device in [mac, other] { try await device.sync(folder, at: 100) }

                other.set(nil)
                if deletesFirst { try await other.sync(folder, at: 101) }
                try Self.writePhoneEdits(at: 200.002, deviceID: "device-\(ids[2])", to: folder)
                for _ in 1...2 { try await mac.sync(folder, at: 101) }
                XCTAssertEqual(mac.times, deletesFirst ? [] : [200.002, 200.002, 200.002].map(Self.roundTrip), context)
                for seconds: TimeInterval in [102, 103] {
                    for device in [other, mac] { try await device.sync(folder, at: seconds) }
                }
                for device in [other, mac] {
                    let sent = try await device.sync(folder, at: 104)
                    XCTAssertEqual(sent, 0, context)
                    XCTAssertEqual(device.times, [], context)
                }
                try Self.assertEarlierVersionsDelete(in: folder, context)
            }
        }
    }

    /// A date the way it comes back from a file.
    private static func roundTrip(_ seconds: TimeInterval) -> TimeInterval {
        let formatters = CloudFolderSyncDateFormatters.shared
        return formatters.date(from: formatters.string(from: date(seconds)))!.timeIntervalSince(date(0))
    }

    /// Edits of the term, the correction and the snippet from a version that knows no regexes.
    private static func writePhoneEdits(
        at seconds: TimeInterval, deviceID: String, replacement: String = "phone", to folder: URL
    ) throws {
        let updatedAt = date(seconds)
        let entries = [
            dictionaryEntry(original: "Term", updatedAt: updatedAt, ctcMinSimilarityFieldPresent: false),
            dictionaryEntry(
                entryType: .correction, original: "teh", replacement: replacement, updatedAt: updatedAt,
                isRegexFieldPresent: false
            ),
        ]
        for entry in entries {
            try writeOperation(.upsertDictionary(
                entry, itemID: UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original),
                deviceId: deviceID
            ), to: folder)
        }
        try writeOperation(.upsertSnippet(
            snippet(trigger: ";sig", replacement: replacement, updatedAt: updatedAt),
            itemID: UserDataSyncIdentity.snippetItemID(trigger: ";sig"), deviceId: deviceID
        ), to: folder)
    }

    /// Without the deletion coming first, an edit with the field would win against the one without
    /// it, that one against the deletion, and the deletion against the edit with the field.
    func testWinnerDoesNotDependOnTheOrderOfTheFiles() {
        for hasOlderID in [false, true] {
            let itemID = UserDataSyncIdentity.dictionaryItemID(
                entryType: UserDataSyncDictionaryEntryType.correction, original: "teh"
            )
            func edit(_ deviceID: String, hasField: Bool) -> CloudFolderSyncOperation {
                .upsertDictionary(
                    Self.dictionaryEntry(
                        entryType: .correction, original: "teh", replacement: deviceID, updatedAt: Self.date(10),
                        isRegexFieldPresent: hasField
                    ), itemID: itemID, deviceId: deviceID
                )
            }
            let operations = [
                edit("device-a", hasField: true), edit("device-z", hasField: false),
                .delete(
                    collection: .dictionary, itemID: hasOlderID ? "dictionary:correction:teh" : itemID,
                    deviceId: "device-m", deletedAt: Self.date(10)
                ),
            ]
            for order in Self.orders {
                let winners = CloudFolderSyncEngine.winningOperations(from: order.map { operations[$0] })
                XCTAssertEqual(winners.keys.sorted(), [itemID], "\(order)")
                XCTAssertEqual(winners[itemID]?.kind, .delete, "\(order)")
            }
        }
    }

    /// The deletion that is sent again lies between the edit it ties with and whatever comes after
    /// that one, also from a device that has not seen the deletion or only the first one.
    @MainActor
    func testChangeAfterTheTiedOnesWinsAgainstTheRepeatedDeletion() async throws {
        for change in ["second edit", "added again by the deleting Mac", "added again by another Mac"] {
            for deviceIDs in [["mac-a", "mac-b", "mac-c"], ["mac-c", "mac-b", "mac-a"]] {
                let context = "\(change) \(deviceIDs)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAfterTie")
                defer { TestSupport.remove(folder) }
                let recordID = UUID()
                let macs = try await Self.macs(
                    deviceIDs, sharingEntriesDated: Self.minutesAgo(-3), recordID, in: folder
                )
                defer { macs.forEach { $0.remove() } }
                let (editing, deleting, third) = (macs[0], macs[1], macs[2])
                func add(on mac: HistoryMac) {
                    mac.dictionaryService.addEntry(type: .correction, original: "teh", replacement: "Later")
                    mac.snippetService.addSnippet(trigger: ";sig", replacement: "Later")
                }

                try Self.editEntries(on: editing, text: "First")
                deleting.dictionaryService.deleteEntries(deleting.dictionaryService.entries)
                deleting.snippetService.snippets.forEach(deleting.snippetService.deleteSnippet)
                switch change {
                case "second edit":
                    for mac in [editing, deleting, third] { try await mac.sync(folder) }
                    try Self.editEntries(on: editing, text: "Later")
                case "added again by the deleting Mac":
                    // It has seen its own deletion only, and reads the repeated one afterwards.
                    for mac in [deleting, editing] { try await mac.sync(folder) }
                    add(on: deleting)
                default:
                    for mac in [deleting, third, editing] { try await mac.sync(folder) }
                    add(on: third)
                }
                let deletions = try Self.publishedOperations(in: folder)
                    .filter { $0.kind == .delete && $0.collection == .dictionary }.map(\.updatedAt)
                XCTAssertEqual(Set(deletions).count, 2, "\(context): the deletion was not sent again")

                let newMac = try HistoryMac(deviceId: "new")
                defer { newMac.remove() }
                for _ in 1...2 { for mac in [editing, deleting, third] { try await mac.sync(folder) } }
                for mac in [deleting, third, editing, newMac] {
                    let result = try await mac.sync(folder)
                    XCTAssertEqual(result.operationsWritten, 0, context)
                    XCTAssertEqual(Self.entries(of: mac, recordID).prefix(2), ["Later", "Later"], context)
                }
            }
        }
    }

    @MainActor
    private static func editEntries(on mac: HistoryMac, text: String) throws {
        mac.dictionaryService.updateEntry(
            try XCTUnwrap(mac.dictionaryService.entries.first), original: "teh", replacement: text, caseSensitive: false
        )
        mac.snippetService.updateSnippet(
            try XCTUnwrap(mac.snippetService.snippets.first), trigger: ";sig", replacement: text, caseSensitive: false
        )
    }

    @MainActor
    func testChangesOfEntriesDatedAheadLeaveRoomForARepeatedDeletion() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDateSteps")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let ahead = Self.minutesAgo(-3)
        let macs = try await Self.macs(sharingEntriesDated: ahead, recordID, in: folder)
        defer { macs.forEach { $0.remove() } }
        let start = try XCTUnwrap(macs[0].dictionaryService.entries.first?.updatedAt)
        func steps(_ dates: [Date?]) -> [Int?] {
            dates.map { $0.map { Int(($0.timeIntervalSince(start) * 1_000).rounded()) } }
        }

        try Self.editEverything(macs[0], recordID)
        XCTAssertEqual(steps([
            macs[0].dictionaryService.entries.first?.updatedAt, macs[0].snippetService.snippets.first?.updatedAt,
            macs[0].historyService.record(withID: recordID)?.contentUpdatedAt,
        ]), [2, 2, 1])
        try await macs[0].sync(folder)
        try await macs[1].sync(folder)
        try Self.deleteEverything(macs[1], recordID)
        try await macs[1].sync(folder)
        XCTAssertEqual(steps(try Self.publishedOperations(in: folder).filter { $0.kind == .delete }
            .sorted { $0.collection.rawValue < $1.collection.rawValue }.map(\.updatedAt)), [4, 2, 4])
        macs[1].dictionaryService.addEntry(type: .correction, original: "teh", replacement: "Added")
        macs[1].snippetService.addSnippet(trigger: ";sig", replacement: "Added")
        try await macs[1].sync(folder)
        XCTAssertEqual(steps([
            macs[1].dictionaryService.entries.first?.updatedAt, macs[1].snippetService.snippets.first?.updatedAt,
        ]), [6, 6])
    }

    /// Earlier versions could keep an item against a deletion with the same date. The update must
    /// not delete it, and neither must a Mac that is new.
    @MainActor
    func testItemsKeptAgainstADeletionWithTheSameDateStay() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncEarlierTie")
        defer { TestSupport.remove(folder) }
        let devices = try await Self.devicesSharingEntriesAhead(["mac-a", "mac-b", "mac-c"], in: folder)
        for itemID in Set(try Self.publishedOperations(in: folder).map(\.itemId)) {
            try Self.writeOperation(.delete(
                collection: itemID.hasPrefix("snippet:") ? .snippets : .dictionary, itemID: itemID,
                deviceId: "earlier-version", deletedAt: Self.date(200)
            ), to: folder)
        }
        for device in devices { try device.ignoreOperations(in: folder) }
        let newDevice = EntriesDevice("new", hasRegex: true)

        for seconds: TimeInterval in [101, 102] {
            for device in [newDevice] + devices {
                let sent = try await device.sync(folder, at: seconds)
                XCTAssertEqual(sent, 0)
            }
        }
        for device in devices { XCTAssertEqual(device.times, [200, 200, 200, 200]) }
        XCTAssertEqual(newDevice.times, [])

        // The next change brings them to the new Mac too.
        devices[0].set(201)
        for device in devices + [newDevice] { try await device.sync(folder, at: 201) }
        for device in devices + [newDevice] { XCTAssertEqual(device.times, [201, 201, 201, 201]) }
    }

    /// Sync was set up again on a Mac that still has the items. They go there, but this Mac must not
    /// delete them on the devices that kept them, also not after its first pass has ended early.
    @MainActor
    func testMacWithoutAFinishedPassDoesNotRepeatADeletion() async throws {
        for ending in [nil, EntriesDevice.Ending.beforeStoring, .afterStoring] {
            let context = "\(String(describing: ending))"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncTieOnReset")
            defer { TestSupport.remove(folder) }
            let devices = try await Self.devicesSharingEntriesAhead(["mac-a", "mac-b", "mac-c"], in: folder)
            for itemID in Set(try Self.publishedOperations(in: folder).map(\.itemId)) {
                try Self.writeOperation(.delete(
                    collection: itemID.hasPrefix("snippet:") ? .snippets : .dictionary, itemID: itemID,
                    deviceId: "earlier-version", deletedAt: Self.date(200)
                ), to: folder)
            }
            for device in devices { try device.ignoreOperations(in: folder) }
            let reset = EntriesDevice("reset", hasRegex: true)
            reset.set(200)

            if let ending { try await reset.sync(folder, at: 101, endingEarly: ending) }
            for seconds: TimeInterval in [102, 103] {
                for device in [reset] + devices { try await device.sync(folder, at: seconds) }
            }

            XCTAssertEqual(try Self.deletionDates(in: folder, by: "reset"), [], context)
            XCTAssertEqual(reset.times, [], context)
            for device in devices { XCTAssertEqual(device.times, [200, 200, 200, 200], context) }
        }
    }

    /// The deletion of the older ID arrives before the item under its new one.
    @MainActor
    func testDeletionUnderAnOlderIDIsNotRepeated() async throws {
        for macID in ["mac", "a-mac"] {
            for isFromHere in [false, true] {
                let context = "\(macID), from here \(isFromHere)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMovedLater")
                defer { TestSupport.remove(folder) }
                let snippet = Self.snippet(trigger: "Teh", replacement: "Text", updatedAt: Self.date(10))
                let store = InMemoryUserDataSyncStore(snippets: isFromHere ? [snippet] : [])
                var state = CloudFolderSyncState(deviceId: macID)
                if !isFromHere {
                    try Self.writeOperation(
                        .upsertSnippet(snippet, itemID: "snippet:teh", deviceId: "device-m", operationId: "older"), to: folder
                    )
                }
                for seconds: TimeInterval in [12, 13] { _ = try await Self.sync(folder, store, &state, at: seconds) }
                XCTAssertEqual(store.snippets.count, 1, context)

                try Self.writeOperation(.delete(
                    collection: .snippets, itemID: "snippet:teh", deviceId: "device-m", deletedAt: Self.date(10)
                ), to: folder)
                for seconds: TimeInterval in [14, 15] { _ = try await Self.sync(folder, store, &state, at: seconds) }
                XCTAssertEqual(store.snippets.count, 0, context)
                try Self.writeOperation(.upsertSnippet(
                    snippet, itemID: UserDataSyncIdentity.snippetItemID(trigger: "Teh"), deviceId: "device-m", operationId: "moved"
                ), to: folder)
                for seconds: TimeInterval in [16, 17] { _ = try await Self.sync(folder, store, &state, at: seconds) }

                XCTAssertEqual(store.snippets.map(\.replacement), ["Text"], context)
                XCTAssertEqual(try Self.deletionDates(in: folder, by: macID), [], context)
                let newDevice = EntriesDevice("new")
                try await newDevice.sync(folder, at: 18)
                XCTAssertEqual(newDevice.times, [10], context)
            }
        }
    }

    /// A Mac without the item sends the deletion again only if it knew that one before the edit.
    @MainActor
    func testMacWithoutTheItemRepeatsADeletionItKnewBeforeTheEdit() async throws {
        for knowsDeletion in [true, false] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncTieWithoutItem")
            defer { TestSupport.remove(folder) }
            let itemID = UserDataSyncIdentity.snippetItemID(trigger: ";sig")
            try Self.writeOperation(.delete(
                collection: .snippets, itemID: itemID, deviceId: "peer-a", deletedAt: Self.date(10)
            ), to: folder)
            let mac = EntriesDevice("mac")
            if knowsDeletion { try await mac.sync(folder, at: 20) }
            try Self.writeOperation(.upsertSnippet(
                Self.snippet(trigger: ";sig", replacement: "Late", updatedAt: Self.date(10)), itemID: itemID, deviceId: "peer-b"
            ), to: folder)

            let sent = try await [mac.sync(folder, at: 30), mac.sync(folder, at: 40)]

            XCTAssertEqual(sent, knowsDeletion ? [1, 0] : [0, 0])
            XCTAssertEqual(try Self.deletionDates(in: folder, by: "mac"), knowsDeletion ? [10_001] : [])
            XCTAssertEqual(mac.times, [])
        }
    }

    /// The app ends while the deletion is applied, before it is sent again or right after that.
    @MainActor
    func testTiedDeletionIsRepeatedAfterThePassEnded() async throws {
        for ending in [EntriesDevice.Ending.beforeStoring, .afterStoring] {
            for (sendsEdit, wasRepeated) in [(false, false), (true, false), (false, true), (true, true)]
            where !wasRepeated || ending == .afterStoring {
                for isAddedAgain in [false, true] {
                    let context = "\(ending), sends edit \(sendsEdit), repeated \(wasRepeated), added \(isAddedAgain)"
                    let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncTieWhileEnding")
                    defer { TestSupport.remove(folder) }
                    let devices = try await Self.devicesSharingEntriesAhead(["mac-c", "mac-b", "mac-a"], in: folder)
                    let (mac, other) = (devices[0], devices[1])
                    mac.set(200.002)
                    if !sendsEdit { try await mac.sync(folder, at: 101) }
                    // The other one ends for good before it sees the edit.
                    for itemID in Set(try Self.publishedOperations(in: folder).map(\.itemId)) {
                        try Self.writeOperation(.delete(
                            collection: itemID.hasPrefix("snippet:") ? .snippets : .dictionary, itemID: itemID,
                            deviceId: "gone", deletedAt: Self.date(200.002)
                        ), to: folder)
                    }

                    try await mac.sync(folder, at: 102, endingEarly: ending)
                    XCTAssertEqual(mac.times.count, ending == .beforeStoring ? 4 : 0, context)
                    XCTAssertEqual(try Self.deletionDates(in: folder, by: "mac-c"), Array(repeating: 200_003, count: 4), context)
                    if !wasRepeated { try Self.removeDeletions(by: "mac-c", in: folder) }
                    if isAddedAgain, ending == .afterStoring { mac.set(103) }
                    for seconds: TimeInterval in [103, 104, 105] {
                        for device in [mac, other] { try await device.sync(folder, at: seconds) }
                    }

                    let isKept = isAddedAgain && ending == .afterStoring
                    for device in [mac, other] {
                        XCTAssertEqual(device.times.count, isKept ? 4 : 0, context)
                        let sent = try await device.sync(folder, at: 106)
                        XCTAssertEqual(sent, 0, context)
                    }
                    if !isKept {
                        XCTAssertEqual(try Self.deletionDates(in: folder, by: "mac-c"), Array(repeating: 200_003, count: 4), context)
                        try Self.assertEarlierVersionsDelete(in: folder, context)
                    }
                }
            }
        }
    }

    /// The app ends after it has read a change dated ahead and before it has applied it. What is
    /// still here then must not count as added again after that change.
    @MainActor
    func testReceivedChangeDatedAheadArrivesAfterThePassEnded() async throws {
        for isDeletion in [false, true] {
            for (changesHere, ending) in [
                (false, EntriesDevice.Ending.beforeStoring), (true, .beforeStoring), (true, .afterWritingFiles),
            ] {
                let context = "deletion \(isDeletion), changes here \(changesHere), \(ending)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncUnappliedChange")
                defer { TestSupport.remove(folder) }
                let devices = try await Self.devicesSharingEntriesAhead(["mac-c", "mac-b", "mac-a"], in: folder)
                devices[1].set(202)
                try await devices[1].sync(folder, at: 101)
                if isDeletion {
                    devices[1].set(nil)
                    try await devices[1].sync(folder, at: 101)
                }
                if changesHere { devices[0].set(201) }

                try await devices[0].sync(folder, at: 102, endingEarly: ending)
                XCTAssertEqual(devices[0].times, Array(repeating: changesHere ? 201 : 200, count: 4), context)
                for seconds: TimeInterval in [103, 104] {
                    for device in devices {
                        let sent = try await device.sync(folder, at: seconds)
                        XCTAssertEqual(sent, 0, context)
                        XCTAssertEqual(device.times, isDeletion ? [] : [202, 202, 202, 202], context)
                    }
                }
            }
        }
    }

    private static func removeDeletions(by deviceID: String, in folder: URL) throws {
        let directory = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/\(deviceID)")
        let deletions = Set(try publishedOperations(in: folder).filter { $0.kind == .delete }.map(\.operationId))
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where deletions.contains(where: file.lastPathComponent.contains) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Sent before the items are gone, the deletion would look like one made here, and the items
    /// like ones added again after it.
    @MainActor
    func testTiedDeletionIsNotRepeatedWhileTheItemsAreStillHere() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncTieFails")
        defer { TestSupport.remove(folder) }
        let devices = try await Self.devicesSharingEntriesAhead(["mac-c", "mac-b", "mac-a"], in: folder)
        devices[0].set(200.002)
        try await devices[0].sync(folder, at: 101)
        for itemID in Set(try Self.publishedOperations(in: folder).map(\.itemId)) {
            try Self.writeOperation(.delete(
                collection: itemID.hasPrefix("snippet:") ? .snippets : .dictionary, itemID: itemID,
                deviceId: "gone", deletedAt: Self.date(200.002)
            ), to: folder)
        }

        devices[0].store.errorBeforeDictionary = CocoaError(.fileWriteOutOfSpace)
        do {
            try await devices[0].sync(folder, at: 102)
            XCTFail("The items could not be deleted")
        } catch {}
        XCTAssertEqual(devices[0].times.count, 4)
        XCTAssertEqual(try Self.deletionDates(in: folder, by: "mac-c"), [])

        for device in devices { try await device.sync(folder, at: 103) }
        for device in devices { XCTAssertEqual(device.times, []) }
        XCTAssertEqual(try Self.deletionDates(in: folder, by: "mac-c"), Array(repeating: 200_003, count: 4))
    }

    /// A version that gives an item a new ID sends the deletion of the old one. With the date of
    /// the item, that is no deletion of the item, unlike one from another device or a later one.
    @MainActor
    func testItemThatOnlyMovedToANewIDStays() async throws {
        let items = [("Teh", "teh"), ("Stra\u{DF}e", "c3RyYcOfZQ")]
        for (text, olderKey) in items {
            for kind in ["snippet:", "dictionary:term:", "dictionary:correction:"] {
                for (deletingDevice, seconds, stays) in [("device-m", 10.0, true), ("device-a", 10, false), ("device-m", 11, false)] {
                    for isHere in [true, false] {
                        for deletionID in ["a", "z"] {
                            let context = "\(kind)\(text) deleted by \(deletingDevice) at \(seconds), here \(isHere)"
                            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMovedItem")
                            defer { TestSupport.remove(folder) }
                            let entry = Self.dictionaryEntry(
                                entryType: kind == "dictionary:term:" ? .term : .correction, original: text,
                                replacement: kind == "dictionary:term:" ? nil : "Text", updatedAt: Self.date(10)
                            )
                            let snippet = Self.snippet(trigger: text, replacement: "Text", updatedAt: Self.date(10))
                            let isSnippet = kind == "snippet:"
                            let store = InMemoryUserDataSyncStore(
                                dictionaryEntries: isHere && !isSnippet ? [entry] : [], snippets: isHere && isSnippet ? [snippet] : []
                            )
                            var state = CloudFolderSyncState(deviceId: "mac")
                            if isHere { _ = try await Self.sync(folder, store, &state, at: 12) }
                            try Self.writeOperation(isSnippet ? .upsertSnippet(
                                snippet, itemID: UserDataSyncIdentity.snippetItemID(trigger: text), deviceId: "device-m", operationId: "m"
                            ) : .upsertDictionary(
                                entry, itemID: UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: text),
                                deviceId: "device-m", operationId: "m"
                            ), to: folder)
                            try Self.writeOperation(.delete(
                                collection: isSnippet ? .snippets : .dictionary, itemID: kind + olderKey, deviceId: deletingDevice,
                                deletedAt: Self.date(seconds), operationId: deletionID
                            ), to: folder)

                            for seconds: TimeInterval in [20, 21] { _ = try await Self.sync(folder, store, &state, at: seconds) }

                            XCTAssertEqual(store.dictionaryEntries.count + store.snippets.count, stays ? 1 : 0, context)
                        }
                    }
                }
            }
        }
    }

    /// Without the regex field, a correction with the text of a regex here counts as a change of
    /// that regex. The Mac that took it for a correction sends it again with the field.
    @MainActor
    func testCorrectionWithTheTextOfARegexReachesEveryMac() async throws {
        for ids in [["mac-a", "mac-b"], ["mac-b", "mac-a"]] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRegexText")
            defer { TestSupport.remove(folder) }
            func corrections(_ store: InMemoryUserDataSyncStore) -> Set<String> {
                Set(store.dictionaryEntries.map { "\($0.replacement ?? "") \($0.isRegex)" })
            }
            let first = InMemoryUserDataSyncStore()
            let second = InMemoryUserDataSyncStore(dictionaryEntries: [Self.dictionaryEntry(
                entryType: .correction, original: "foo", replacement: "regex", updatedAt: Self.date(20), isRegex: true
            )])
            var states = ids.map { CloudFolderSyncState(deviceId: $0) }
            try Self.writeOperation(.upsertDictionary(
                Self.dictionaryEntry(
                    entryType: .correction, original: "foo", replacement: "phone", updatedAt: Self.date(10),
                    isRegexFieldPresent: false
                ), itemID: UserDataSyncIdentity.dictionaryItemID(
                    entryType: UserDataSyncDictionaryEntryType.correction, original: "foo"
                ), deviceId: "phone"
            ), to: folder)

            for seconds: TimeInterval in [30, 31] { _ = try await Self.sync(folder, first, &states[0], at: seconds) }
            for seconds: TimeInterval in [32, 34] {
                _ = try await Self.sync(folder, second, &states[1], at: seconds)
                _ = try await Self.sync(folder, first, &states[0], at: seconds + 1)
            }

            XCTAssertEqual(corrections(first), ["phone false", "regex true"], "\(ids)")
            XCTAssertEqual(corrections(second), ["phone false", "regex true"], "\(ids)")
        }
    }

    /// Two edits from versions that leave out the fields, with the same date. Every Mac completes
    /// the one it gets first.
    @MainActor
    func testEditsWithoutTheFieldsAndWithTheSameDateEndUpTheSameEverywhere() async throws {
        for phones in [["phone-a", "phone-b"], ["phone-b", "phone-a"]] {
            for ids in [["mac-a", "mac-b"], ["mac-b", "mac-a"]] {
                for passes in [1, 2] {
                    let context = "\(phones) \(ids), \(passes) passes before the second edit"
                    let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncTwoPhones")
                    defer { TestSupport.remove(folder) }
                    let devices = ids.map { EntriesDevice($0) }
                    devices[0].set(5)
                    for device in devices { try await device.sync(folder, at: 6) }

                    try Self.writePhoneEdits(at: 10, deviceID: phones[0], replacement: "first", to: folder)
                    for _ in 1...passes { try await devices[0].sync(folder, at: 20) }
                    try Self.writePhoneEdits(at: 10, deviceID: phones[1], replacement: "second", to: folder)
                    for _ in 1...3 { for device in devices { try await device.sync(folder, at: 21) } }
                    let newDevice = EntriesDevice("new")
                    for device in devices + [newDevice] { try await device.sync(folder, at: 22) }

                    let results = (devices + [newDevice]).map { device in
                        device.store.dictionaryEntries.compactMap(\.replacement) + device.store.snippets.map(\.replacement)
                    }
                    XCTAssertEqual(results[0].count, 2, context)
                    for result in results { XCTAssertEqual(result, results[0], context) }
                }
            }
        }
    }

    @MainActor
    func testDeletionsReachADeviceThatWasAwayForMonths() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAwayForMonths")
        defer { TestSupport.remove(folder) }
        let day: TimeInterval = 24 * 60 * 60
        let recordID = UUID()
        let deletingStore = InMemoryUserDataSyncStore(
            dictionaryEntries: [Self.dictionaryEntry(original: "Term", updatedAt: Self.date(10))],
            snippets: [Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.date(10))],
            historyRecords: [Self.historyRecord(
                recordID: recordID, finalText: "Hello", contentUpdatedAt: Self.date(10),
                inboxState: "none", inboxUpdatedAt: Self.date(10)
            )]
        )
        var deletingState = CloudFolderSyncState(deviceId: "deleting")
        let awayStore = InMemoryUserDataSyncStore()
        var awayState = CloudFolderSyncState(deviceId: "away")
        _ = try await Self.sync(folder, deletingStore, &deletingState, at: 20)
        _ = try await Self.sync(folder, awayStore, &awayState, at: 30)
        XCTAssertEqual(awayStore.dictionaryEntries.count, 1)
        XCTAssertEqual(awayStore.snippets.count, 1)
        XCTAssertEqual(awayStore.historyRecords.count, 1)

        deletingStore.dictionaryEntries = []
        deletingStore.snippets = []
        deletingStore.historyRecords = []
        deletingStore.deletedHistoryRecords = [.init(recordID: recordID, deletedAt: Self.date(40))]
        for days: Double in [0, 30, 89, 91, 92, 93] {
            // The app shortens its journal to 90 days.
            if days > 91 { deletingStore.deletedHistoryRecords = [] }
            _ = try await Self.sync(folder, deletingStore, &deletingState, at: 50 + days * day)
        }

        let newStore = InMemoryUserDataSyncStore()
        var newState = CloudFolderSyncState(deviceId: "new")
        for days: Double in [100, 101, 200] {
            _ = try await Self.sync(folder, awayStore, &awayState, at: days * day)
            _ = try await Self.sync(folder, deletingStore, &deletingState, at: days * day + 10)
            _ = try await Self.sync(folder, newStore, &newState, at: days * day + 20)
            for (name, store) in [("away", awayStore), ("deleting", deletingStore), ("new", newStore)] {
                XCTAssertEqual(store.dictionaryEntries.count, 0, "\(name), day \(days)")
                XCTAssertEqual(store.snippets.count, 0, "\(name), day \(days)")
                XCTAssertEqual(store.historyRecords.count, 0, "\(name), day \(days)")
            }
            XCTAssertEqual(try Self.publishedOperations(in: folder).filter { $0.kind == .delete }.count, 3)
        }
    }

    @MainActor
    func testSupersededOwnOperationsExpireAfterRetentionWindow() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRetention")
        defer { TestSupport.remove(folder) }
        let snippetID = UserDataSyncIdentity.snippetItemID
        func upsert(_ trigger: String, _ deviceId: String, at seconds: TimeInterval, _ id: String) throws {
            try Self.writeOperation(.upsertSnippet(
                Self.snippet(trigger: trigger, replacement: id, updatedAt: Self.date(seconds)),
                itemID: snippetID(trigger), deviceId: deviceId, operationId: id
            ), to: folder)
        }
        func delete(_ trigger: String, _ deviceId: String, at seconds: TimeInterval, _ id: String) throws {
            try Self.writeOperation(.delete(
                collection: .snippets, itemID: snippetID(trigger), deviceId: deviceId,
                deletedAt: Self.date(seconds), operationId: id
            ), to: folder)
        }
        let expiry: TimeInterval = 90 * 24 * 60 * 60
        // Another device's older upsert would bring the snippet back without the delete.
        try upsert(";kept", "peer", at: 10, "kept-upsert")
        try delete(";kept", "mac", at: 20, "kept-delete")
        try upsert(";gone", "mac", at: 10, "gone-upsert")
        try delete(";gone", "mac", at: 20, "gone-delete")
        try upsert(";edited", "mac", at: 10, "edited-old")
        try upsert(";edited", "peer", at: 20, "edited-new")
        try upsert(";current", "mac", at: 10, "current")
        try delete(";recent", "mac", at: 1000, "recent-delete")
        // An operation held back for its date does not supersede the current upsert yet.
        try upsert(";clock", "mac", at: 10, "clock-current")
        try upsert(";clock", "peer", at: 10 * expiry, "clock-future")
        func ownOperationIDs() -> Set<String> {
            Set(Self.operationFiles(folder: folder, deviceId: "mac").map { $0.deletingPathExtension().lastPathComponent })
        }
        let all = ownOperationIDs()
        XCTAssertEqual(all.count, 7)

        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac", appliedOperationIDs: ["gone-upsert"])
        _ = try await Self.sync(folder, store, &state, at: 10 + expiry)
        XCTAssertEqual(ownOperationIDs(), all)

        let first = try await Self.sync(folder, store, &state, at: 500 + expiry)
        XCTAssertEqual(ownOperationIDs(), all.subtracting(["gone-upsert", "edited-old"]))
        // The removal is part of this sync, so it does not make the package look changed.
        XCTAssertEqual(first.packageFingerprint, CloudFolderSyncEngine.packageFingerprint(folderURL: folder))

        // Nothing else about ;gone is left, but a device that was away can still have it.
        let remaining: Set = ["kept-delete", "gone-delete", "current", "recent-delete", "clock-current"]
        for seconds: TimeInterval in [600, 700, 5000, expiry] {
            _ = try await Self.sync(folder, store, &state, at: seconds + expiry)
            XCTAssertEqual(ownOperationIDs(), remaining, "\(seconds)")
        }

        let newcomer = InMemoryUserDataSyncStore()
        var newcomerState = CloudFolderSyncState(deviceId: "newcomer")
        _ = try await Self.sync(folder, newcomer, &newcomerState, at: 100 + 2 * expiry)
        XCTAssertEqual(newcomer.snippets.map(\.replacement).sorted(), ["clock-current", "current", "edited-new"])
    }

    @MainActor
    func testExpiredOperationsThatOlderOnesDependOnAreKept() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDependencies")
        defer { TestSupport.remove(folder) }
        let expired: TimeInterval = 91 * 24 * 60 * 60
        func correction(_ replacement: String, at seconds: TimeInterval, isRegex: Bool = false) -> UserDataSyncDictionaryEntry {
            Self.dictionaryEntry(
                entryType: .correction, original: #"\d+"#, replacement: replacement,
                updatedAt: Self.date(seconds), isRegex: isRegex
            )
        }
        let foldedID = UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: #"\d+"#)
        // The older literal hides the regex.
        let legacyRegex: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
        XCTAssertEqual(legacyRegex.dictionary?.original, #"\d+"#)
        try Self.writeOperation(legacyRegex, to: folder)
        try Self.writeOperation(.upsertDictionary(
            correction("literal", at: 20), itemID: foldedID, deviceId: "mac", operationId: "literal"
        ), to: folder)
        try Self.writeOperation(.upsertDictionary(
            correction("newer literal", at: 30), itemID: foldedID, deviceId: "peer", operationId: "newer-literal"
        ), to: folder)
        // This delete only finds its term through the ID of the own upsert.
        func term(at seconds: TimeInterval) -> UserDataSyncDictionaryEntry {
            Self.dictionaryEntry(original: "Teh", updatedAt: Self.date(seconds))
        }
        try Self.writeOperation(.upsertDictionary(
            term(at: 10), itemID: "dictionary:term:TEH", deviceId: "mac", operationId: "alias"
        ), to: folder)
        try Self.writeOperation(.upsertDictionary(
            term(at: 20),
            itemID: UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: "Teh"),
            deviceId: "peer", operationId: "canonical"
        ), to: folder)
        try Self.writeOperation(.delete(
            collection: .dictionary, itemID: "dictionary:term:TEH", deviceId: "peer",
            deletedAt: Self.date(30), operationId: "alias-delete"
        ), to: folder)

        // Without the own upsert, the delete of "か" would mean "が", which an old Windows
        // version wrote under the same ID.
        for (trigger, deviceId) in [("\u{304B}", "mac"), ("\u{304C}", "peer")] {
            try Self.writeOperation(.upsertSnippet(
                Self.snippet(trigger: trigger, replacement: "Text", updatedAt: Self.date(10)),
                itemID: "snippet:44GL", deviceId: deviceId, operationId: "kana-\(deviceId)"
            ), to: folder)
        }
        try Self.writeOperation(.delete(
            collection: .snippets, itemID: "snippet:44GL",
            deviceId: "peer", deletedAt: Self.date(30), operationId: "kana-delete"
        ), to: folder)
        // This regex moved to its own ID in schema 2, but still hides an older literal.
        let movedID = UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: #"\w+"#)
        for (isRegex, seconds, deviceId, id) in [
            (true, 20.0, "mac", "moved-regex"), (true, 30, "peer", "moved"), (false, 10, "peer", "moved-literal"),
        ] {
            let entry = Self.dictionaryEntry(
                entryType: .correction, original: #"\w+"#, replacement: id, updatedAt: Self.date(seconds), isRegex: isRegex
            )
            let operation = CloudFolderSyncOperation.upsertDictionary(
                entry,
                itemID: id == "moved"
                    ? UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original, isRegex: true)
                    : movedID,
                deviceId: deviceId, operationId: id
            )
            try Self.writeOperation(operation, to: folder)
            guard id == "moved-regex" else { continue }
            let file = try XCTUnwrap(
                Self.operationFiles(folder: folder, deviceId: deviceId).first { $0.lastPathComponent == "\(id).json" }
            )
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            object["schemaVersion"] = 1
            try JSONSerialization.data(withJSONObject: object).write(to: file)
        }

        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac")
        for seconds in [expired, expired + 10, expired + 20] {
            _ = try await Self.sync(folder, store, &state, at: seconds)
        }

        XCTAssertEqual(
            Set(Self.operationFiles(folder: folder, deviceId: "mac").map(\.lastPathComponent)),
            ["literal.json", "alias.json", "kana-mac.json", "moved-regex.json"]
        )
        XCTAssertEqual(store.snippets.map(\.trigger), ["\u{304C}"])
        XCTAssertEqual(store.dictionaryEntries.compactMap(\.replacement).sorted(), ["moved", "newer literal"])
    }

    @MainActor
    func testDeleteOfALegacyRegexStaysWhileTheRegexRemains() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRegexDelete")
        defer { TestSupport.remove(folder) }
        let legacyRegex: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
        try Self.writeOperation(legacyRegex, to: folder)
        try Self.writeOperation(.delete(
            collection: .dictionary, itemID: legacyRegex.itemId, deviceId: "mac", deletedAt: Self.date(20), operationId: "delete"
        ), to: folder)
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac")

        for seconds: TimeInterval in [91 * 24 * 60 * 60, 92 * 24 * 60 * 60] {
            _ = try await Self.sync(folder, store, &state, at: seconds)
        }

        XCTAssertEqual(Self.operationFiles(folder: folder, deviceId: "mac").count, 1)
        XCTAssertTrue(store.dictionaryEntries.isEmpty)
    }

    @MainActor
    func testNothingExpiresWhileAFileCannotBeRead() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncPartialFolder")
        defer { TestSupport.remove(folder) }
        for (seconds, id) in [(20.0, "delete"), (30, "newer-delete")] {
            try Self.writeOperation(.delete(
                collection: .snippets, itemID: UserDataSyncIdentity.snippetItemID(trigger: ";sig"),
                deviceId: "mac", deletedAt: Self.date(seconds), operationId: id
            ), to: folder)
        }
        // Whatever is in this file could change what the others mean.
        let partial = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/peer/partial.json")
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: partial)
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac")

        _ = try await Self.sync(folder, store, &state, at: 91 * 24 * 60 * 60)
        XCTAssertEqual(Self.operationFiles(folder: folder, deviceId: "mac").count, 2)

        try FileManager.default.removeItem(at: partial)
        _ = try await Self.sync(folder, store, &state, at: 92 * 24 * 60 * 60)
        XCTAssertEqual(
            Self.operationFiles(folder: folder, deviceId: "mac").map(\.lastPathComponent), ["newer-delete.json"]
        )
    }

    @MainActor
    func testHistoryDeleteStaysAfterTheRecordLeftTheFolder() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHistoryRetention")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let record = Self.historyRecord(
            recordID: recordID, finalText: "Deleted", contentUpdatedAt: Self.date(10),
            inboxState: "none", inboxUpdatedAt: Self.date(10)
        )
        for deviceId in ["mac", "peer"] {
            try Self.writeOperation(.upsertHistory(
                itemID: UserDataSyncIdentity.historyItemID(recordID: recordID), component: .content,
                generation: "history-v1", deviceId: deviceId, content: record.content, operationId: "\(deviceId)-content"
            ), to: folder)
        }
        try Self.writeOperation(.deleteHistory(
            recordID: recordID, generation: "history-v1", deviceId: "mac", deletedAt: Self.date(20), operationId: "delete"
        ), to: folder)
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac")
        func ownFiles() -> [String] {
            Self.operationFiles(folder: folder, deviceId: "mac").map(\.lastPathComponent)
        }

        for day: TimeInterval in [91, 92] {
            _ = try await Self.sync(folder, store, &state, at: day * 24 * 60 * 60)
            XCTAssertEqual(ownFiles(), ["delete.json"])
        }
        let newcomer = InMemoryUserDataSyncStore()
        var newcomerState = CloudFolderSyncState(deviceId: "newcomer")
        _ = try await Self.sync(folder, newcomer, &newcomerState, at: 93 * 24 * 60 * 60)
        XCTAssertTrue(newcomer.historyRecords.isEmpty)

        try FileManager.default.removeItem(
            at: CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/peer/peer-content.json")
        )
        for day: TimeInterval in [94, 200, 400] {
            _ = try await Self.sync(folder, store, &state, at: day * 24 * 60 * 60)
            XCTAssertEqual(ownFiles(), ["delete.json"], "\(day)")
        }
    }

    @MainActor
    func testJournaledHistoryDeletionIsWrittenOnce() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletionJournal")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let deleteKey = "\(UserDataSyncIdentity.historyItemID(recordID: recordID))#delete"
        let store = InMemoryUserDataSyncStore(deletedHistoryRecords: [.init(recordID: recordID, deletedAt: Self.date(10))])
        var state = CloudFolderSyncState(deviceId: "mac")
        func ownFileCount(_ folder: URL) -> Int {
            Self.operationFiles(folder: folder, deviceId: "mac").count
        }

        for (seconds, written) in [(20.0, 1), (30, 0), (40, 0), (50, 0), (60, 0)] {
            let result = try await Self.sync(folder, store, &state, at: seconds)
            XCTAssertEqual(result.operationsWritten, written, "\(seconds)")
        }
        XCTAssertEqual(ownFileCount(folder), 1)

        // The record was synced back and deleted again.
        store.deletedHistoryRecords = [.init(recordID: recordID, deletedAt: Self.date(70))]
        for (seconds, written) in [(80.0, 1), (90, 0), (100, 0)] {
            let result = try await Self.sync(folder, store, &state, at: seconds)
            XCTAssertEqual(result.operationsWritten, written, "\(seconds)")
        }
        XCTAssertEqual(ownFileCount(folder), 2)

        // The first deletion goes when it is old enough, the one that replaced it stays.
        let expired: TimeInterval = 91 * 24 * 60 * 60
        for offset: TimeInterval in [0, 10, 20, 30] {
            let result = try await Self.sync(folder, store, &state, at: expired + offset)
            XCTAssertEqual(result.operationsWritten, 0, "\(offset)")
            XCTAssertEqual(ownFileCount(folder), 1, "\(offset)")
        }

        // Another folder starts with a new state, another generation with the current one.
        let otherFolder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletionJournalOther")
        defer { TestSupport.remove(otherFolder) }
        var otherState = CloudFolderSyncState(deviceId: "mac")
        for (generation, count) in [("history-v1", 1), ("history-v2", 2)] {
            otherState.historyGeneration = generation
            for seconds: TimeInterval in [110, 120, 130] {
                _ = try await Self.sync(otherFolder, store, &otherState, at: seconds)
                XCTAssertEqual(ownFileCount(otherFolder), count, "\(generation) \(seconds)")
            }
        }

        XCTAssertNotNil(state.exportedItemVersions[deleteKey])
        store.deletedHistoryRecords = []
        _ = try await Self.sync(folder, store, &state, at: expired + 40)
        XCTAssertNil(state.exportedItemVersions[deleteKey])
    }

    @MainActor
    func testRepeatedHistoryDeletesOfEarlierVersionsExpireDownToOne() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncRepeatedDeletes")
        defer { TestSupport.remove(folder) }
        let recordID = UUID()
        let record = Self.historyRecord(
            recordID: recordID, finalText: "Deleted", contentUpdatedAt: Self.date(10),
            inboxState: "none", inboxUpdatedAt: Self.date(10)
        )
        try Self.writeOperation(.upsertHistory(
            itemID: UserDataSyncIdentity.historyItemID(recordID: recordID), component: .content,
            generation: "history-v1", deviceId: "peer", content: record.content, operationId: "content"
        ), to: folder)
        for index in 1...4 {
            try Self.writeOperation(.deleteHistory(
                recordID: recordID, generation: "history-v1", deviceId: "mac", deletedAt: Self.date(20), operationId: "delete-\(index)"
            ), to: folder)
        }
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac")

        for (day, remaining) in [(89.0, 4), (91, 1), (92, 1)] {
            _ = try await Self.sync(folder, store, &state, at: day * 24 * 60 * 60)
            XCTAssertEqual(Self.operationFiles(folder: folder, deviceId: "mac").count, remaining, "\(day)")
        }
        XCTAssertTrue(store.historyRecords.isEmpty)
    }

    @MainActor
    func testLocalHistoryDatedFarAheadLosesAgainstAnyOperation() async throws {
        // An hour ahead is a valid date, eleven days are not.
        for (seconds, expected) in [(3600, "Here"), (1_000_000, "Older")] as [(TimeInterval, String)] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncFutureHistory")
            defer { TestSupport.remove(folder) }
            let recordID = UUID()
            func record(_ text: String, at seconds: TimeInterval) -> UserDataSyncHistoryRecord {
                Self.historyRecord(
                    recordID: recordID, finalText: text, contentUpdatedAt: Self.date(seconds),
                    inboxState: "none", inboxUpdatedAt: Self.date(10)
                )
            }
            try Self.writeOperation(.upsertHistory(
                itemID: UserDataSyncIdentity.historyItemID(recordID: recordID), component: .content,
                generation: "history-v1", deviceId: "peer", content: record("Older", at: 10).content, operationId: "older"
            ), to: folder)
            let store = InMemoryUserDataSyncStore(historyRecords: [record("Here", at: seconds)])
            var state = CloudFolderSyncState(deviceId: "mac")

            _ = try await Self.sync(folder, store, &state, at: 20)

            XCTAssertEqual(store.historyRecords.map(\.content.finalText), [expected])
        }
    }

    @MainActor
    func testConflictTieBreakerUsesUpdatedAtThenDeviceId() {
        let older = CloudFolderSyncOperation.upsertDictionary(
            Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(10)),
            itemID: UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: "TypeWhisper"),
            deviceId: "mac-z",
            operationId: "older"
        )
        let newer = CloudFolderSyncOperation.upsertDictionary(
            Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(20)),
            itemID: UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: "TypeWhisper"),
            deviceId: "mac-a",
            operationId: "newer"
        )
        let sameTimeHigherDevice = CloudFolderSyncOperation.upsertDictionary(
            Self.dictionaryEntry(original: "TypeWhisper", updatedAt: Self.date(20)),
            itemID: UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: "TypeWhisper"),
            deviceId: "mac-z",
            operationId: "tie"
        )

        let winner = CloudFolderSyncEngine.winningOperations(from: [older, newer, sameTimeHigherDevice]).values.first
        XCTAssertEqual(winner?.operationId, "tie")
    }

    func testTermEncodingUsesExplicitNullAndLegacyDecodingTracksAbsence()
        throws
    {
        let automatic = Self.dictionaryEntry(
            original: "Automatic",
            updatedAt: Self.date(10)
        )
        let encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Self.entitlementEncoder.encode(automatic)
            ) as? [String: Any]
        )
        XCTAssertTrue(encoded["ctcMinSimilarity"] is NSNull)

        let legacyData = Data(
            """
            {
              "entryType": "term",
              "original": "Legacy",
              "caseSensitive": false,
              "isEnabled": true,
              "createdAt": "2023-11-14T22:13:21.000Z",
              "updatedAt": "2023-11-14T22:13:30.000Z"
            }
            """.utf8
        )
        let legacy = try Self.fixtureDecoder.decode(
            UserDataSyncDictionaryEntry.self,
            from: legacyData
        )
        XCTAssertNil(legacy.ctcMinSimilarity)
        XCTAssertFalse(legacy.ctcMinSimilarityFieldPresent)
    }

    @MainActor
    func testExplicitCTCFieldWinsEqualTimestampBeforeDeviceID() {
        let itemID = UserDataSyncIdentity.dictionaryItemID(
            entryType: UserDataSyncDictionaryEntryType.term,
            original: "TypeWhisper"
        )
        let explicit = CloudFolderSyncOperation.upsertDictionary(
            Self.dictionaryEntry(
                original: "TypeWhisper",
                updatedAt: Self.date(20),
                ctcMinSimilarity: 0.65
            ),
            itemID: itemID,
            deviceId: "mac-a",
            operationId: "explicit"
        )
        let legacy = CloudFolderSyncOperation.upsertDictionary(
            Self.dictionaryEntry(
                original: "TypeWhisper",
                updatedAt: Self.date(20),
                ctcMinSimilarityFieldPresent: false
            ),
            itemID: itemID,
            deviceId: "mac-z",
            operationId: "legacy"
        )

        XCTAssertEqual(
            CloudFolderSyncEngine.winningOperations(
                from: [legacy, explicit]
            )[itemID]?.operationId,
            "explicit"
        )
    }

    @MainActor
    func testCTCValueAndExplicitNullRoundTripAcrossTwoDevices()
        async throws
    {
        let folder = try TestSupport.makeTemporaryDirectory(
            prefix: "CloudFolderSyncCTCRoundTrip"
        )
        defer { TestSupport.remove(folder) }
        let first = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(
                original: "TypeWhisper",
                updatedAt: Self.date(10),
                ctcMinSimilarity: 0.65
            )
        ])
        let second = InMemoryUserDataSyncStore()
        var firstState = CloudFolderSyncState(deviceId: "mac-a")
        var secondState = CloudFolderSyncState(deviceId: "ios-b")

        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: first,
            state: &firstState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(20)
        )
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: second,
            state: &secondState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )
        XCTAssertEqual(
            second.dictionaryEntries.first?.ctcMinSimilarity,
            0.65
        )

        second.dictionaryEntries = [
            Self.dictionaryEntry(
                original: "TypeWhisper",
                updatedAt: Self.date(40)
            )
        ]
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: second,
            state: &secondState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(50)
        )
        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: first,
            state: &firstState,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(60)
        )

        XCTAssertNil(first.dictionaryEntries.first?.ctcMinSimilarity)
        XCTAssertEqual(
            first.dictionaryEntries.first?.ctcMinSimilarityFieldPresent,
            true
        )
    }

    @MainActor
    func testLegacyCTCFieldPreservesValueAndRepublishesOnce()
        async throws
    {
        let folder = try TestSupport.makeTemporaryDirectory(
            prefix: "CloudFolderSyncLegacyCTC"
        )
        defer { TestSupport.remove(folder) }
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [
            Self.dictionaryEntry(
                original: "TypeWhisper",
                updatedAt: Self.date(10),
                ctcMinSimilarity: 0.8
            )
        ])
        let legacy = CloudFolderSyncOperation.upsertDictionary(
            Self.dictionaryEntry(
                original: "TypeWhisper",
                updatedAt: Self.date(20),
                ctcMinSimilarityFieldPresent: false
            ),
            itemID: UserDataSyncIdentity.dictionaryItemID(
                entryType: UserDataSyncDictionaryEntryType.term,
                original: "TypeWhisper"
            ),
            deviceId: "legacy-ios",
            operationId: "legacy"
        )
        try Self.writeLegacyOperation(legacy, to: folder)
        var state = CloudFolderSyncState(deviceId: "mac-a")

        _ = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(25)
        )
        XCTAssertEqual(
            store.dictionaryEntries.first?.ctcMinSimilarity,
            0.8
        )
        let itemID = UserDataSyncIdentity.dictionaryItemID(
            entryType: UserDataSyncDictionaryEntryType.term,
            original: "TypeWhisper"
        )
        XCTAssertNil(state.exportedItemVersions[itemID])

        let republish = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(30)
        )
        let repeated = try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: Self.date(35)
        )
        XCTAssertEqual(republish.operationsWritten, 1)
        XCTAssertEqual(repeated.operationsWritten, 0)
    }

    @MainActor
    func testLegacyMutationDoesNotOverwriteStoredCTC() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "CloudFolderSyncStoredCTC"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let service = DictionaryService(
            appSupportDirectory: appSupportDirectory
        )
        service.addEntry(
            type: .term,
            original: "TypeWhisper",
            ctcMinSimilarity: 0.8
        )
        try service.applyUserDataSyncMutations([
            .upsertDictionary(
                Self.dictionaryEntry(
                    original: "TypeWhisper",
                    updatedAt: Self.date(20),
                    ctcMinSimilarityFieldPresent: false
                )
            )
        ])

        XCTAssertEqual(service.entries.first?.ctcMinSimilarity, 0.8)
        XCTAssertTrue(
            service.userDataSyncEntries().first?
                .ctcMinSimilarityFieldPresent == true
        )
    }

    @MainActor
    func testHostStoreSnapshotsObserversBeforeNotifying() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncObservers")
        defer { TestSupport.remove(appSupportDirectory) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        let snippetService = SnippetService(appSupportDirectory: appSupportDirectory)
        let store = TypeWhisperUserDataSyncStore(
            dictionaryService: dictionaryService,
            snippetService: snippetService
        )

        var firstObserverID: UUID?
        var firstCalls = 0
        var secondCalls = 0

        firstObserverID = store.observeLocalChanges {
            firstCalls += 1
            if let firstObserverID {
                store.removeLocalChangeObserver(firstObserverID)
            }
        }
        store.observeLocalChanges {
            secondCalls += 1
        }

        dictionaryService.addEntry(type: .term, original: "First")
        dictionaryService.addEntry(type: .term, original: "Second")

        XCTAssertEqual(firstCalls, 1)
        XCTAssertEqual(secondCalls, 2)
    }

    @MainActor
    func testHistoryJournalObserverSeesPostChangeSnapshot() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "CloudFolderSyncHistoryJournalObserver"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "CloudFolderSyncHistoryJournalObserver-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = HistorySyncPreferences(defaults: defaults)
        preferences.isEnabled = true
        let historyService = HistoryService(
            appSupportDirectory: appSupportDirectory,
            historySyncPreferences: preferences
        )
        let store = TypeWhisperUserDataSyncStore(
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            snippetService: SnippetService(appSupportDirectory: appSupportDirectory),
            historyService: historyService,
            historySyncPreferences: preferences,
            defaults: defaults
        )
        let recordID = UUID()
        let notified = expectation(description: "Journal change notification")
        var observedDeletion = false
        let observerID = store.observeLocalChanges {
            observedDeletion = store.snapshot().deletedHistoryRecords.contains {
                $0.recordID == recordID
            }
            notified.fulfill()
        }
        defer { store.removeLocalChangeObserver(observerID) }

        preferences.recordExplicitDeletions([recordID: Date()])
        await fulfillment(of: [notified], timeout: 1)

        XCTAssertTrue(observedDeletion)
    }

    @MainActor
    func testHistorySyncPreferencesPublishManyDeletionsOnce() throws {
        let suiteName = "CloudFolderSyncHistoryDeletions-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = HistorySyncPreferences(defaults: defaults)
        let deletedIDs = (0..<50).map { _ in UUID() }
        let keptID = UUID()
        let date = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        var publishedDeletions = 0
        var publishedSuppressions = 0
        var cancellables = Set<AnyCancellable>()
        preferences.$explicitDeletions.dropFirst().sink { _ in publishedDeletions += 1 }.store(in: &cancellables)
        preferences.$suppressedRecordIDs.dropFirst().sink { _ in publishedSuppressions += 1 }.store(in: &cancellables)

        preferences.recordRetentionPrunes(deletedIDs + [keptID], at: date)
        XCTAssertEqual(publishedSuppressions, 1)
        XCTAssertEqual(publishedDeletions, 0)

        preferences.recordExplicitDeletions(Dictionary(uniqueKeysWithValues: deletedIDs.map { ($0, date) }))
        XCTAssertEqual(publishedSuppressions, 2)
        XCTAssertEqual(publishedDeletions, 1)

        for journal in [preferences, HistorySyncPreferences(defaults: defaults)] {
            XCTAssertEqual(
                journal.explicitDeletions,
                Dictionary(uniqueKeysWithValues: deletedIDs.map { ($0.uuidString.lowercased(), date) })
            )
            XCTAssertEqual(journal.suppressedRecordIDs, [keptID.uuidString.lowercased(): date])
        }
    }

    @MainActor
    func testHistorySyncPreferencesDefaultAudioOffAndPruneExpiredSuppressions() throws {
        let suiteName = "CloudFolderSyncHistoryPreferences-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let expiredID = UUID()
        let expiredSuppressions = [
            expiredID.uuidString.lowercased(): Date().addingTimeInterval(-91 * 24 * 60 * 60),
        ]
        defaults.set(
            try JSONEncoder().encode(expiredSuppressions),
            forKey: "premiumSync.historySuppressedRecordIDs"
        )

        let preferences = HistorySyncPreferences(defaults: defaults)

        XCTAssertFalse(preferences.isAudioEnabled)
        XCTAssertFalse(preferences.isSuppressed(expiredID))
    }

    func testHistoryPayloadDecodingSanitizesForwardCompatibleValues() throws {
        let recordID = UUID()
        let content = UserDataSyncHistoryContentV1(
            recordID: recordID,
            createdAt: Self.date(1),
            updatedAt: Self.date(2),
            originDeviceID: "ios-origin",
            originPlatform: "iOS",
            source: "iPhone",
            processingState: "ready",
            rawTranscript: "Test",
            finalText: "Test",
            durationSeconds: 5,
            engineDisplayName: "test"
        )
        var contentJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(content)) as? [String: Any]
        )
        contentJSON["durationSeconds"] = -5
        let decodedContent = try JSONDecoder().decode(
            UserDataSyncHistoryContentV1.self,
            from: JSONSerialization.data(withJSONObject: contentJSON)
        )

        let inbox = UserDataSyncHistoryInboxV1(
            recordID: recordID,
            updatedAt: Self.date(2),
            state: "open",
            kind: nil,
            completionPolicy: .explicit,
            completedAt: nil,
            safeAction: nil
        )
        var inboxJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(inbox)) as? [String: Any]
        )
        inboxJSON["completionPolicy"] = "futurePolicy"
        let decodedInbox = try JSONDecoder().decode(
            UserDataSyncHistoryInboxV1.self,
            from: JSONSerialization.data(withJSONObject: inboxJSON)
        )
        let localRecord = UserDataSyncHistoryRecord(
            content: content,
            inbox: inbox,
            audio: nil,
            localAudioFileURL: URL(fileURLWithPath: "/private/local.wav"),
            audioEligible: true
        )
        let encodedRecord = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(localRecord)) as? [String: Any]
        )

        XCTAssertEqual(decodedContent.durationSeconds, 0)
        XCTAssertEqual(decodedInbox.completionPolicy, .explicit)
        XCTAssertNil(encodedRecord["localAudioFileURL"])
        XCTAssertNil(encodedRecord["audioEligible"])
    }

    @MainActor
    func testHostStoreExcludesManagedEntriesAndPreservesUserAuthoredData() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncHostStore")
        defer { TestSupport.remove(appSupportDirectory) }

        let suiteName = "CloudFolderSyncHostStore-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        let snippetService = SnippetService(appSupportDirectory: appSupportDirectory)
        dictionaryService.addEntry(type: .term, original: "ManualTerm")
        dictionaryService.addEntry(type: .term, original: "ManagedTerm")
        dictionaryService.addEntry(type: .correction, original: "filler", replacement: "")
        snippetService.addSnippet(trigger: ";sig", replacement: "{date:yyyy}")
        _ = dictionaryService.applyCorrections(to: "filler")
        _ = snippetService.applySnippets(to: ";sig")

        let state = ActivatedTermPackState(
            packID: "managed-pack",
            source: "test",
            installedVersion: "1",
            installedTerms: ["ManagedTerm"],
            installedCorrections: [],
            requiresCommercialLicense: false
        )
        defaults.set(try JSONEncoder().encode([state]), forKey: UserDefaultsKeys.activatedTermPackStates)

        let store = TypeWhisperUserDataSyncStore(
            dictionaryService: dictionaryService,
            snippetService: snippetService,
            defaults: defaults
        )
        let snapshot = store.snapshot()

        XCTAssertEqual(snapshot.dictionaryEntries.filter { $0.original == "ManualTerm" }.count, 1)
        XCTAssertFalse(snapshot.dictionaryEntries.contains { $0.original == "ManagedTerm" })
        XCTAssertEqual(snapshot.dictionaryEntries.first { $0.original == "filler" }?.replacement, "")
        XCTAssertEqual(snapshot.snippets.first?.replacement, "{date:yyyy}")
    }

    @MainActor
    func testHostStorePreservesAutoLearnedDictionarySource() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAutoLearnedSource")
        defer { TestSupport.remove(appSupportDirectory) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        let snippetService = SnippetService(appSupportDirectory: appSupportDirectory)
        dictionaryService.learnCorrection(original: "recieve", replacement: "receive")

        let store = TypeWhisperUserDataSyncStore(
            dictionaryService: dictionaryService,
            snippetService: snippetService
        )

        XCTAssertEqual(store.snapshot().dictionaryEntries.first?.source, .autoLearned)

        try store.apply([
            .upsertDictionary(Self.dictionaryEntry(
                entryType: .correction,
                original: "langauge",
                replacement: "language",
                source: .autoLearned,
                updatedAt: Self.date(30)
            ))
        ])

        XCTAssertEqual(
            dictionaryService.entries.first { $0.original == "langauge" }?.source,
            .autoLearned
        )
    }

    @MainActor
    func testDictionaryResetActionsKeepHostSnapshotConsistent() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDictionaryReset")
        defer { TestSupport.remove(appSupportDirectory) }

        let suiteName = "CloudFolderSyncDictionaryReset-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        let snippetService = SnippetService(appSupportDirectory: appSupportDirectory)
        dictionaryService.addEntry(type: .term, original: "ManualBeforeReset")
        dictionaryService.learnCorrection(original: "recieve", replacement: "receive")

        let viewModel = DictionaryViewModel(dictionaryService: dictionaryService, defaults: defaults)
        let pack = TermPack(
            id: "sync-reset-pack",
            name: "Sync Reset Pack",
            description: "Sync reset test pack",
            icon: "shippingbox",
            terms: ["ManagedPackTerm"],
            corrections: [],
            version: "1.0.0",
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )
        viewModel.activatePack(pack)

        let store = TypeWhisperUserDataSyncStore(
            dictionaryService: dictionaryService,
            snippetService: snippetService,
            defaults: defaults
        )

        viewModel.requestReset(.resetCustomDictionary)
        viewModel.confirmReset()
        XCTAssertTrue(store.snapshot().dictionaryEntries.isEmpty)
        XCTAssertEqual(dictionaryService.entries.map(\.original), ["ManagedPackTerm"])

        dictionaryService.addEntry(type: .term, original: "ManualAfterReset")
        dictionaryService.learnCorrection(original: "langauge", replacement: "language")
        viewModel.requestReset(.deactivateAllTermPacks)
        viewModel.confirmReset()

        let snapshot = store.snapshot()
        XCTAssertEqual(Set(snapshot.dictionaryEntries.map(\.original)), ["ManualAfterReset", "langauge"])
        XCTAssertFalse(dictionaryService.entries.contains { $0.original == "ManagedPackTerm" })
        XCTAssertTrue(viewModel.activatedPackStates.isEmpty)
    }

    @MainActor
    func testHostApplyMergesDuplicateNaturalKeys() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncMerge")
        defer { TestSupport.remove(appSupportDirectory) }

        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        let snippetService = SnippetService(appSupportDirectory: appSupportDirectory)
        dictionaryService.addEntry(type: .term, original: "TypeWhisper")
        snippetService.addSnippet(trigger: ";sig", replacement: "Old")

        let store = TypeWhisperUserDataSyncStore(
            dictionaryService: dictionaryService,
            snippetService: snippetService
        )

        try store.apply([
            .upsertDictionary(Self.dictionaryEntry(original: " typewhisper ", updatedAt: Self.date(30))),
            .upsertSnippet(Self.snippet(trigger: ";SIG", replacement: "New", updatedAt: Self.date(30)))
        ])

        let dictionaryMatches = dictionaryService.entries.filter {
            UserDataSyncIdentity.dictionaryItemID(entryType: $0.type, original: $0.original)
                == UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: "typewhisper")
        }
        let snippetMatches = snippetService.snippets.filter {
            UserDataSyncIdentity.snippetItemID(trigger: $0.trigger)
                == UserDataSyncIdentity.snippetItemID(trigger: ";sig")
        }

        XCTAssertEqual(dictionaryMatches.count, 1)
        XCTAssertEqual(dictionaryMatches.first?.original, " typewhisper ")
        XCTAssertEqual(snippetMatches.count, 1)
        XCTAssertEqual(snippetMatches.first?.replacement, "New")
    }

    @MainActor
    func testRegexIdentitiesAndVersionedOperationsMatchSharedFixtures() throws {
        struct Vector: Decodable { let pattern: String; let itemId: String }
        let vectors: [Vector] = try Self.decodeFixture("regex-dictionary-identities-v2")
        for vector in vectors {
            XCTAssertEqual(UserDataSyncIdentity.dictionaryItemID(
                entryType: UserDataSyncDictionaryEntryType.correction, original: vector.pattern, isRegex: true
            ), vector.itemId)
        }
        XCTAssertEqual(Set(vectors.map(\.itemId)).count, vectors.count)
        let operation: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v2")
        XCTAssertEqual(CloudFolderSyncEngine.winningOperations(from: [operation])[operation.itemId], operation)
        XCTAssertEqual(operation.schemaVersion, 2)
        let delete = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: operation.itemId, deviceId: "mac", deletedAt: Self.date(30))
        XCTAssertEqual(delete.schemaVersion, 2)
        XCTAssertEqual(CloudFolderSyncEngine.winningOperations(from: [operation, delete])[operation.itemId]?.kind, .delete)
    }

    @MainActor
    func testRegexRulesSyncIndependentlyAndDeletingOneKeepsLiteralAndOtherPattern() async throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(folder) }
        let entries = [
            Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "digit", updatedAt: Self.date(10), isRegex: true),
            Self.dictionaryEntry(entryType: .correction, original: #"\D"#, replacement: "other", updatedAt: Self.date(10), isRegex: true),
            Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "literal", updatedAt: Self.date(10))
        ]
        let first = InMemoryUserDataSyncStore(dictionaryEntries: entries)
        let second = InMemoryUserDataSyncStore()
        var a = CloudFolderSyncState(deviceId: "mac")
        var b = CloudFolderSyncState(deviceId: "windows")
        let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: first, state: &a, entitlements: entitlement, now: Self.date(20))
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: second, state: &b, entitlements: entitlement, now: Self.date(30))
        XCTAssertEqual(second.dictionaryEntries.count, 3)
        second.dictionaryEntries.removeAll { $0.isRegex && $0.original == #"\D"# }
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: second, state: &b, entitlements: entitlement, now: Self.date(40))
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: first, state: &a, entitlements: entitlement, now: Self.date(50))
        XCTAssertEqual(first.dictionaryEntries.count, 2)
        XCTAssertTrue(first.dictionaryEntries.allSatisfy { $0.original == #"\d"# })
        XCTAssertEqual(first.dictionaryEntries.filter(\.isRegex).count, 1)
    }

    @MainActor
    func testUnencodedLegacyUpdatePreservesModeWithoutStealingCoexistingLiteral() async throws {
        for hasLiteral in [false, true] {
            let folder = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(folder) }
            let regex = Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "regex", updatedAt: Self.date(10), isRegex: true)
            let literal = Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "literal", updatedAt: Self.date(10))
            let store = InMemoryUserDataSyncStore(dictionaryEntries: hasLiteral ? [regex, literal] : [regex])
            let legacyEntry = Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "updated", updatedAt: Self.date(20), isRegexFieldPresent: false)
            let operation = CloudFolderSyncOperation.upsertDictionary(legacyEntry, itemID: #"dictionary:correction:\d"#, deviceId: "legacy")
            try Self.writeOlderWindowsRegex(regex, to: folder)
            try Self.writeLegacyOperation(operation, to: folder)
            var state = CloudFolderSyncState(deviceId: "mac")
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true), now: Self.date(30))
            XCTAssertEqual(store.dictionaryEntries.count, hasLiteral ? 2 : 1)
            XCTAssertEqual(store.dictionaryEntries.first { $0.isRegex }?.replacement, hasLiteral ? "regex" : "updated")
            if hasLiteral { XCTAssertEqual(store.dictionaryEntries.first { !$0.isRegex }?.replacement, "updated") }
        }
    }

    /// A Mac with its real dictionary.
    @MainActor
    private final class DictionaryMac {
        let directory: URL
        let dictionary: DictionaryService
        private let store: TypeWhisperUserDataSyncStore
        private var state: CloudFolderSyncState

        init(_ deviceID: String) throws {
            directory = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDictionaryMac")
            dictionary = DictionaryService(appSupportDirectory: directory)
            store = TypeWhisperUserDataSyncStore(
                dictionaryService: dictionary, snippetService: SnippetService(appSupportDirectory: directory)
            )
            state = CloudFolderSyncState(deviceId: deviceID)
        }

        /// - Returns: How many operations this Mac has written.
        @discardableResult
        func sync(_ folder: URL, at seconds: TimeInterval) async throws -> Int {
            var state = state
            defer { self.state = state }
            return try await CloudFolderSyncEngine.sync(
                folderURL: folder, store: store, state: &state,
                entitlements: PaidEntitlements(canUseCloudFolderSync: true), now: CloudFolderSyncTests.date(seconds)
            ).operationsWritten
        }

        func add(_ entry: UserDataSyncDictionaryEntry) throws {
            try dictionary.applyUserDataSyncMutations([.upsertDictionary(entry)])
        }

        /// The replacements, regexes first.
        var replacements: [String] {
            dictionary.entries.sorted { $0.isRegex && !$1.isRegex }.map { "\($0.replacement ?? "")\($0.isRegex ? " (regex)" : "")" }
        }

        func remove() { TestSupport.remove(directory) }
    }

    /// An iPhone does not know regexes and leaves out the field, also in a correction of its own.
    /// Whether the regex or that correction is applied first also depends on the text.
    @MainActor
    func testPlainCorrectionWithoutTheRegexFieldLeavesTheRegexAlone() async throws {
        for original in ["foo", "\u{DF}a"] {
            for phoneSeconds: TimeInterval in [5, 15] {
                for order in ["at once", "regex is here", "other Mac first"] {
                    let context = "\(original), changed at \(phoneSeconds), \(order)"
                    let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncPlainCorrection")
                    defer { TestSupport.remove(folder) }
                    let macs = try ["mac-a", "mac-b", "mac-c"].map { try DictionaryMac($0) }
                    defer { macs.forEach { $0.remove() } }
                    try macs[0].add(Self.dictionaryEntry(
                        entryType: .correction, original: original, replacement: "Pattern", updatedAt: Self.date(10),
                        isRegex: true, createdAt: Self.date(2)
                    ))
                    let phone = Self.correctionWithoutTheRegexField(
                        original, "Plain", createdAt: 4, updatedAt: phoneSeconds, deviceID: "phone"
                    )

                    switch order {
                    case "at once":
                        // The second Mac has nothing yet and gets both in one pass.
                        try await macs[0].sync(folder, at: 20)
                        try Self.writeLegacyOperation(phone, to: folder)
                        try await macs[1].sync(folder, at: 21)
                    case "regex is here":
                        for mac in macs { try await mac.sync(folder, at: 20) }
                        try Self.writeLegacyOperation(phone, to: folder)
                    default:
                        try Self.writeLegacyOperation(phone, to: folder)
                        for _ in 1...2 { try await macs[1].sync(folder, at: 20) }
                    }
                    for seconds: TimeInterval in [22, 23, 24] {
                        for mac in macs { try await mac.sync(folder, at: seconds) }
                    }

                    for mac in macs {
                        XCTAssertEqual(mac.replacements, ["Pattern (regex)", "Plain"], context)
                        let written = try await mac.sync(folder, at: 25)
                        XCTAssertEqual(written, 0, context)
                    }
                }
            }
        }
    }

    /// Windows before 1.2.0 sent a regex so that Macs before 1.8.0 and iPhones took it for a plain
    /// correction. When it is changed there, only the creation date still tells where it is from.
    @MainActor
    func testChangeOfARegexTakenForAPlainCorrectionReachesTheRegex() async throws {
        for (createdAt, hasFile, isSameEntry) in [
            (2.25, true, true), (1.25, true, true), (3.25, true, true),
            (1.2, true, false), (3.3, true, false), (2.25, false, false),
        ] {
            let context = "created at \(createdAt), file \(hasFile)"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOlderRegex")
            defer { TestSupport.remove(folder) }
            let macs = try ["mac-a", "mac-b"].map { try DictionaryMac($0) }
            defer { macs.forEach { $0.remove() } }
            let regex = Self.dictionaryEntry(
                entryType: .correction, original: #"\d+"#, replacement: "Pattern", updatedAt: Self.date(10),
                isRegex: true, createdAt: Self.date(2.25)
            )
            if hasFile { try Self.writeOlderWindowsRegex(regex, to: folder) } else { try macs[0].add(regex) }
            for seconds: TimeInterval in [20, 21] { try await macs[0].sync(folder, at: seconds) }
            XCTAssertEqual(macs[0].replacements, ["Pattern (regex)"], context)

            try Self.writeLegacyOperation(Self.correctionWithoutTheRegexField(
                #"\d+"#, "Changed", createdAt: createdAt, updatedAt: 15, deviceID: "older-mac"
            ), to: folder)
            try await macs[0].sync(folder, at: 22)
            XCTAssertEqual(macs[0].replacements, isSameEntry ? ["Changed (regex)"] : ["Pattern (regex)", "Changed"], context)

            for seconds: TimeInterval in [23, 24, 25] {
                for mac in macs { try await mac.sync(folder, at: seconds) }
            }
            // The second Mac never had the regex without the change and also takes over the plain
            // correction that the older device shows.
            for mac in macs {
                XCTAssertEqual(mac.replacements, [isSameEntry ? "Changed (regex)" : "Pattern (regex)", "Changed"], context)
                let written = try await mac.sync(folder, at: 26)
                XCTAssertEqual(written, 0, context)
            }
        }
    }

    /// Without the file, nothing may get lost or come back as a plain correction, and a new
    /// correction from an iPhone must still leave the regex alone.
    @MainActor
    func testChangeOfAnOlderRegexIsNotRepeatedWhenItsFileIsGone() async throws {
        for removesFile in [false, true] {
            let context = "file removed: \(removesFile)"
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOlderRegexFile")
            defer { TestSupport.remove(folder) }
            let macs = try ["mac-a", "mac-b"].map { try DictionaryMac($0) }
            defer { macs.forEach { $0.remove() } }
            func syncAll(from first: TimeInterval) async throws {
                for seconds in [first, first + 1, first + 2] {
                    for mac in macs { try await mac.sync(folder, at: seconds) }
                }
            }
            let regexFile = try Self.writeOlderWindowsRegex(Self.dictionaryEntry(
                entryType: .correction, original: #"\d+"#, replacement: "Pattern", updatedAt: Self.date(10),
                isRegex: true, createdAt: Self.date(2)
            ), to: folder)
            try await syncAll(from: 20)
            try Self.writeLegacyOperation(Self.correctionWithoutTheRegexField(
                #"\d+"#, "Changed", createdAt: 2, updatedAt: 25, deviceID: "older-mac"
            ), to: folder)
            try await syncAll(from: 30)
            XCTAssertEqual(macs.map(\.replacements), [["Changed (regex)"], ["Changed (regex)"]], context)

            if removesFile { try FileManager.default.removeItem(at: regexFile) }
            for mac in macs {
                let written = try await mac.sync(folder, at: 40)
                XCTAssertEqual(written, 0, context)
            }
            XCTAssertEqual(macs.map(\.replacements), [["Changed (regex)"], ["Changed (regex)"]], context)

            try Self.writeLegacyOperation(Self.correctionWithoutTheRegexField(
                #"\d+"#, "Plain", createdAt: 45, updatedAt: 45, deviceID: "phone"
            ), to: folder)
            try await syncAll(from: 50)
            XCTAssertEqual(macs.map(\.replacements), [["Changed (regex)", "Plain"], ["Changed (regex)", "Plain"]], context)
        }
    }

    @MainActor
    func testDeletingARegexOrThePlainCorrectionWithItsTextKeepsTheOther() async throws {
        for isOlderRegex in [false, true] {
            for deletesPlain in [false, true] {
                let context = "older regex: \(isOlderRegex), deletes the plain one: \(deletesPlain)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncDeletedCorrection")
                defer { TestSupport.remove(folder) }
                let macs = try ["mac-a", "mac-b"].map { try DictionaryMac($0) }
                defer { macs.forEach { $0.remove() } }
                func syncAll(from first: TimeInterval) async throws {
                    for seconds in [first, first + 1, first + 2] {
                        for mac in macs { try await mac.sync(folder, at: seconds) }
                    }
                }
                let regex = Self.dictionaryEntry(
                    entryType: .correction, original: "foo", replacement: "Pattern", updatedAt: Self.date(10),
                    isRegex: true, createdAt: Self.date(2)
                )
                if isOlderRegex { try Self.writeOlderWindowsRegex(regex, to: folder) } else { try macs[0].add(regex) }
                try await syncAll(from: 20)
                let phone = Self.correctionWithoutTheRegexField("foo", "Plain", createdAt: 25, updatedAt: 25, deviceID: "phone")
                try Self.writeLegacyOperation(phone, to: folder)
                try await syncAll(from: 30)
                XCTAssertEqual(macs.map(\.replacements), [["Pattern (regex)", "Plain"], ["Pattern (regex)", "Plain"]], context)

                if deletesPlain {
                    try Self.writeOperation(.delete(
                        collection: .dictionary, itemID: phone.itemId, deviceId: "phone", deletedAt: Self.date(35)
                    ), to: folder)
                } else {
                    macs[0].dictionary.deleteEntry(try XCTUnwrap(macs[0].dictionary.entries.first(where: \.isRegex)))
                }
                try await syncAll(from: 40)

                let expected = [deletesPlain ? "Pattern (regex)" : "Plain"]
                XCTAssertEqual(macs.map(\.replacements), [expected, expected], context)
                for mac in macs {
                    let written = try await mac.sync(folder, at: 45)
                    XCTAssertEqual(written, 0, context)
                }
            }
        }
    }

    /// The way iPhones and Macs before 1.8.0 send a correction.
    private static func correctionWithoutTheRegexField(
        _ original: String, _ replacement: String, createdAt: TimeInterval, updatedAt: TimeInterval, deviceID: String
    ) -> CloudFolderSyncOperation {
        .upsertDictionary(
            dictionaryEntry(
                entryType: .correction, original: original, replacement: replacement, updatedAt: date(updatedAt),
                isRegexFieldPresent: false, createdAt: date(createdAt)
            ),
            itemID: UserDataSyncIdentity.dictionaryItemID(
                entryType: UserDataSyncDictionaryEntryType.correction, original: original
            ), deviceId: deviceID
        )
    }

    /// The way Windows sent a regex before 1.2.0.
    @discardableResult
    private static func writeOlderWindowsRegex(_ entry: UserDataSyncDictionaryEntry, to folder: URL) throws -> URL {
        let operation = CloudFolderSyncOperation.upsertDictionary(
            entry, itemID: UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original),
            deviceId: "windows"
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: entitlementEncoder.encode(operation)) as? [String: Any]
        )
        object["schemaVersion"] = 1
        let directory = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/windows")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("regex.json")
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        return file
    }

    @MainActor
    func testLegacyRegexModeIsPreservedAndRepublishedOnce() async throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(folder) }
        let entry = Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "#", updatedAt: Self.date(10), isRegex: true)
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [entry])
        let legacyEntry = Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "new", updatedAt: Self.date(20), isRegexFieldPresent: false)
        let legacy = CloudFolderSyncOperation.upsertDictionary(legacyEntry, itemID: UserDataSyncIdentity.dictionaryItemID(
            entryType: legacyEntry.entryType, original: legacyEntry.original
        ), deviceId: "legacy", operationId: "legacy")
        try Self.writeOlderWindowsRegex(entry, to: folder)
        try Self.writeLegacyOperation(legacy, to: folder)
        var state = CloudFolderSyncState(deviceId: "mac")
        let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
        let first = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(25))
        XCTAssertEqual(store.dictionaryEntries.count, 1)
        XCTAssertTrue(try XCTUnwrap(store.dictionaryEntries.first).isRegex)
        XCTAssertEqual(store.dictionaryEntries.first?.replacement, "new")
        XCTAssertTrue(first.requiresFollowUpSync)
        let republish = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
        let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(35))
        XCTAssertEqual(republish.operationsWritten, 1)
        XCTAssertEqual(repeated.operationsWritten, 0)
    }

    @MainActor
    func testIncomingUnsupportedRegexDoesNotReplaceStoredCorrections() async throws {
        for schema in [1, 2] {
            for pattern in [#"(?<open>a)(?<-open>b)"#, ""] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let dictionary = DictionaryService(appSupportDirectory: folder)
                dictionary.addEntry(type: .correction, original: "[", replacement: "literal")
                XCTAssertNil(try? NSRegularExpression(pattern: pattern))
                let invalid = Self.dictionaryEntry(entryType: .correction, original: pattern, replacement: "unsupported", updatedAt: Self.date(20), isRegex: true)
                let operation = CloudFolderSyncOperation.upsertDictionary(invalid,
                    itemID: UserDataSyncIdentity.dictionaryItemID(entryType: invalid.entryType, original: pattern, isRegex: schema == 2), deviceId: "windows")
                let remote = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/windows")
                try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
                var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.entitlementEncoder.encode(operation)) as? [String: Any])
                payload["schemaVersion"] = schema
                try JSONSerialization.data(withJSONObject: payload).write(to: remote.appendingPathComponent("unsupported.json"))
                let store = TypeWhisperUserDataSyncStore(dictionaryService: dictionary, snippetService: SnippetService(appSupportDirectory: folder))
                var state = CloudFolderSyncState(deviceId: "mac")
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
                XCTAssertEqual(dictionary.entries.count, 1)
                XCTAssertEqual(dictionary.entries.first?.replacement, "literal")
                XCTAssertFalse(state.appliedOperationIDs.contains(operation.operationId))
                try dictionary.applyUserDataSyncMutations([.upsertDictionary(invalid)])
                XCTAssertEqual(dictionary.entries.count, 1)
            }
        }
    }

    @MainActor
    func testPreviouslyAppliedUnsupportedRegexDoesNotBlockUpgrade() async throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(folder) }
        let entry = Self.dictionaryEntry(entryType: .correction, original: "[", replacement: "old", updatedAt: Self.date(10), isRegex: true)
        let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original)
        let operation = CloudFolderSyncOperation.upsertDictionary(entry, itemID: oldID, deviceId: "old")
        let remote = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/old")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.entitlementEncoder.encode(operation)) as? [String: Any])
        payload["schemaVersion"] = 1
        try JSONSerialization.data(withJSONObject: payload).write(to: remote.appendingPathComponent("applied.json"))
        let snippet = Self.snippet(trigger: ";sig", replacement: "Changed", updatedAt: Self.date(20))
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [entry], snippets: [snippet])
        var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [oldID],
            exportedItemVersions: [oldID: "dictionary-v2|2023-11-14T22:13:30.000Z"], appliedOperationIDs: [operation.operationId])
        let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
        XCTAssertEqual(store.dictionaryEntries, [entry])
        let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
            try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
        }
        XCTAssertTrue(published.contains { $0.snippet == snippet })
        let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
        XCTAssertEqual(repeated.operationsWritten, 0)
    }

    @MainActor
    func testRecoveryPreservesLocalModeChanges() async throws {
        for recovery in [false, true] {
            for previouslyRegex in [false, true] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let previous = Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "old",
                    updatedAt: Self.date(10), isRegex: previouslyRegex)
                let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: previous.entryType, original: previous.original)
                let synced = CloudFolderSyncOperation.upsertDictionary(previous, itemID: oldID, deviceId: "mac", operationId: "own-rule")
                let peer = CloudFolderSyncOperation.upsertDictionary(previous, itemID: oldID, deviceId: "peer", operationId: "peer-republished-rule")
                let remote = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/peer")
                try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
                for operation in recovery ? [peer] : [peer, synced] {
                    var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.entitlementEncoder.encode(operation)) as? [String: Any])
                    payload["schemaVersion"] = 1
                    try JSONSerialization.data(withJSONObject: payload).write(to: remote.appendingPathComponent("\(operation.operationId).json"))
                }
                let regex = Self.dictionaryEntry(entryType: .correction, original: previous.original, replacement: "current",
                    updatedAt: Self.date(20), isRegex: true)
                let store = InMemoryUserDataSyncStore(dictionaryEntries: [regex])
                var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [oldID],
                    exportedItemVersions: [oldID: "dictionary-v2|2023-11-14T22:13:30.000Z"], appliedOperationIDs: [synced.operationId])
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
                XCTAssertEqual(store.dictionaryEntries, [regex])
                let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
                    try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
                }
                XCTAssertEqual(published.contains { $0.kind == .delete && $0.itemId == oldID }, recovery || !previouslyRegex)
                XCTAssertTrue(published.contains { $0.schemaVersion == 2 && $0.dictionary == regex })
                let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
                XCTAssertEqual(repeated.operationsWritten, 0)
                XCTAssertEqual(store.dictionaryEntries, [regex])
            }
        }
    }

    @MainActor
    func testLegacyModeChangeDoesNotRestoreSupersededRule() async throws {
        for latestIsRegex in [false, true] {
            for unencodedID in [false, true] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let previous = Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "old", updatedAt: Self.date(10), isRegex: !latestIsRegex)
                let current = Self.dictionaryEntry(entryType: .correction, original: previous.original, replacement: "current", updatedAt: Self.date(20), isRegex: latestIsRegex)
                let oldID = unencodedID ? #"dictionary:correction:\d"# : UserDataSyncIdentity.dictionaryItemID(entryType: previous.entryType, original: previous.original)
                let old = CloudFolderSyncOperation.upsertDictionary(previous, itemID: oldID, deviceId: "old", operationId: "previous")
                let newer = CloudFolderSyncOperation.upsertDictionary(current, itemID: oldID, deviceId: "old", operationId: "current")
                let remote = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/old")
                try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
                for operation in [old, newer] {
                    var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.entitlementEncoder.encode(operation)) as? [String: Any])
                    payload["schemaVersion"] = 1
                    try JSONSerialization.data(withJSONObject: payload).write(to: remote.appendingPathComponent("\(operation.operationId).json"))
                }
                let store = InMemoryUserDataSyncStore()
                var state = CloudFolderSyncState(deviceId: "mac")
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
                XCTAssertEqual(store.dictionaryEntries, [current])
                XCTAssertTrue(state.appliedOperationIDs.contains(old.operationId))
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
                try FileManager.default.removeItem(at: remote.appendingPathComponent("current.json"))
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(50))
                XCTAssertEqual(store.dictionaryEntries, [current])
            }
        }
    }

    @MainActor
    func testPackageRecoveryPreservesKnownLocalDeletions() async throws {
        for kind in ["snippet", "term", "literal", "exactRegex"] {
            let folder = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(folder) }
            let local = Self.dictionaryEntry(entryType: .correction, original: "teh", replacement: "the", updatedAt: Self.date(10))
            let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: local.original)
            let removed: CloudFolderSyncOperation
            if kind == "snippet" {
                let snippet = Self.snippet(trigger: ";sig", replacement: "Signature", updatedAt: Self.date(10))
                removed = .upsertSnippet(snippet, itemID: UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger), deviceId: "peer")
            } else {
                let entry = Self.dictionaryEntry(entryType: kind == "term" ? .term : .correction,
                    original: "removed", replacement: kind == "term" ? nil : "replacement", updatedAt: Self.date(10), isRegex: kind == "exactRegex")
                removed = .upsertDictionary(entry, itemID: UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original, isRegex: entry.isRegex), deviceId: "peer")
            }
            let remote = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/peer")
            try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
            try Self.entitlementEncoder.encode(removed).write(to: remote.appendingPathComponent("recreated.json"))
            let store = InMemoryUserDataSyncStore(dictionaryEntries: [local])
            var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [oldID, removed.itemId],
                exportedItemVersions: [oldID: "dictionary-v2|2023-11-14T22:13:30.000Z", removed.itemId: "2023-11-14T22:13:30.000Z"],
                appliedOperationIDs: ["removed-local-upsert", "removed-peer-upsert"])
            let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
            XCTAssertEqual(store.dictionaryEntries, [local])
            XCTAssertTrue(store.snippets.isEmpty)
            let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
                try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
            }
            XCTAssertTrue(published.contains { $0.kind == .delete && $0.itemId == removed.itemId })
            let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
            XCTAssertEqual(repeated.operationsWritten, 0)
            XCTAssertEqual(store.dictionaryEntries, [local])
            XCTAssertTrue(store.snippets.isEmpty)
        }
    }

    @MainActor
    func testUpgradeUsesExportedCorrectionVersionDespiteClockSkew() async throws {
        for mode in ["literal", "regex", "misimportedRegex", "deletedRegex"] {
            let folder = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(folder) }
            let entry = Self.dictionaryEntry(entryType: .correction, original: #"\d"#, replacement: "current", updatedAt: Self.date(10), isRegex: mode != "literal")
            let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original)
            let current = CloudFolderSyncOperation.upsertDictionary(entry, itemID: oldID, deviceId: "old", operationId: "current-upsert")
            var oldEntry = Self.dictionaryEntry(entryType: .correction, original: entry.original, replacement: "old", updatedAt: Self.date(15))
            oldEntry = oldEntry.preservingRegexMode(mode == "literal")
            let old = CloudFolderSyncOperation.upsertDictionary(oldEntry, itemID: oldID, deviceId: "old", operationId: "older-upsert-future-clock")
            let deleted = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: oldID, deviceId: "old", deletedAt: Self.date(20), operationId: "already-applied-delete")
            let remote = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/old")
            try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
            for operation in [old, deleted, current] {
                var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.entitlementEncoder.encode(operation)) as? [String: Any])
                payload["schemaVersion"] = 1
                try JSONSerialization.data(withJSONObject: payload).write(to: remote.appendingPathComponent("\(operation.operationId).json"))
            }
            let local = mode == "misimportedRegex" ? entry.preservingRegexMode(false) : entry
            let store = InMemoryUserDataSyncStore(dictionaryEntries: mode == "deletedRegex" ? [] : [local])
            var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [oldID],
                exportedItemVersions: [oldID: "dictionary-v2|2023-11-14T22:13:30.000Z"],
                appliedOperationIDs: [old.operationId, deleted.operationId, current.operationId])
            let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
            XCTAssertEqual(store.dictionaryEntries, mode == "deletedRegex" ? [] : [entry])
            let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
                try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
            }
            XCTAssertEqual(published.contains { $0.kind == .delete }, mode == "deletedRegex")
            if mode == "deletedRegex" { XCTAssertTrue(published.contains { $0.schemaVersion == 2 && $0.kind == .delete }) }
            let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
            XCTAssertEqual(repeated.operationsWritten, 0)
        }
    }

    @MainActor
    func testUpgradeRebuildsMissingOrReplacedPackage() async throws {
        for package in ["missing", "empty", "replaced"] {
            for isRegex in [false, true] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let entry = Self.dictionaryEntry(entryType: .correction, original: isRegex ? #"\d"# : "teh",
                    replacement: "fixed", updatedAt: Self.date(10), isRegex: isRegex)
                let snippet = Self.snippet(trigger: ";sig", replacement: "Signature", updatedAt: Self.date(10))
                let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: entry.original)
                let snippetID = UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
                let operationsFolder = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops")
                if package != "missing" {
                    try FileManager.default.createDirectory(at: operationsFolder, withIntermediateDirectories: true)
                }
                if package == "replaced" {
                    let peer: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v2")
                    try Self.writeLegacyOperation(peer, to: folder)
                }
                let store = InMemoryUserDataSyncStore(dictionaryEntries: [entry], snippets: [snippet])
                var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [oldID, snippetID],
                    exportedItemVersions: [oldID: "dictionary-v2|2023-11-14T22:13:30.000Z", snippetID: "2023-11-14T22:13:30.000Z"],
                    appliedOperationIDs: ["removed-dictionary", "removed-snippet"])
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
                let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
                    try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
                }
                XCTAssertEqual(published.count, 2)
                XCTAssertTrue(published.allSatisfy { $0.kind == .upsert })
                XCTAssertEqual(published.first { $0.dictionary != nil }?.schemaVersion, isRegex ? 2 : 1)
                XCTAssertTrue(published.contains { $0.snippet == snippet })
                XCTAssertTrue(store.dictionaryEntries.contains(entry))
                XCTAssertEqual(store.dictionaryEntries.count, package == "replaced" ? 2 : 1)
                for now in [Self.date(40), Self.date(50)] {
                    let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: now)
                    XCTAssertEqual(repeated.operationsWritten, 0)
                }
            }
        }
    }

    @MainActor
    func testRegexUpgradeIgnoresPrunedOperationsAndUnrelatedUnreadableFiles() async throws {
        for prefix in ["", "dictionary-v2|"] {
            for deleted in [false, true] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
                try Self.writeLegacyOperation(legacy, to: folder)
                let remote = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/\(legacy.deviceId)")
                try Data("{".utf8).write(to: remote.appendingPathComponent("unrelated-partial.json"))
                let history = CloudFolderSyncOperation.deleteHistory(recordID: UUID(), generation: "history-v1",
                    deviceId: legacy.deviceId, deletedAt: Self.date(5), operationId: "readable-history")
                try Self.entitlementEncoder.encode(history).write(to: remote.appendingPathComponent("history.json"))
                let entry = try XCTUnwrap(legacy.dictionary)
                let snippet = Self.snippet(trigger: ";sig", replacement: "Signature", updatedAt: Self.date(15))
                let store = InMemoryUserDataSyncStore(dictionaryEntries: deleted ? [] : [entry], snippets: [snippet])
                var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [legacy.itemId],
                    exportedItemVersions: [legacy.itemId: prefix + "2023-11-14T22:13:30.000Z"],
                    appliedOperationIDs: [legacy.operationId, history.operationId, "expired-dictionary-delete", "expired-snippet-delete", "expired-history-delete"])
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
                let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
                    try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
                }
                let dictionaryOperations = published.filter { $0.collection == .dictionary }
                if deleted {
                    XCTAssertTrue(store.dictionaryEntries.isEmpty)
                    XCTAssertEqual(dictionaryOperations.count, 2)
                    XCTAssertTrue(dictionaryOperations.allSatisfy { $0.kind == .delete })
                    XCTAssertTrue(dictionaryOperations.contains { $0.schemaVersion == 2 })
                } else {
                    XCTAssertEqual(store.dictionaryEntries, [entry])
                    XCTAssertEqual(dictionaryOperations.count, 1)
                    XCTAssertEqual(dictionaryOperations.first?.schemaVersion, 2)
                    XCTAssertEqual(dictionaryOperations.first?.kind, .upsert)
                }
                XCTAssertTrue(published.contains { $0.snippet == snippet })
                for now in [Self.date(40), Self.date(50)] {
                    let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: now)
                    XCTAssertEqual(repeated.operationsWritten, 0)
                }
            }
        }
    }

    @MainActor
    func testIncompleteIgnoredEnvelopesBlockRecoveryUntilLegacyHistoryArrives() async throws {
        for category in ["history", "future"] {
            let defects = ["minimal", "schemaVersion", "operationId", "deviceId", "itemId", "collection", "kind", "updatedAt",
                "invalidSchema", "invalidDate", "blankId", "blankCollection", "blankKind", "invalidKind", "invalidCollection"]
                + (category == "history" ? ["unknownKind"] : [])
            for defect in defects {
                for deleted in [false, true] {
                    let context = "\(category)/\(defect)/deleted=\(deleted)"
                    let folder = try TestSupport.makeTemporaryDirectory()
                    defer { TestSupport.remove(folder) }
                    let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
                    let entry = try XCTUnwrap(legacy.dictionary)
                    let directory = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/peer")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    var object = Self.ignoredOperationEnvelope(category: category)
                    switch defect {
                    case "minimal":
                        object = category == "history"
                            ? ["schemaVersion": 1, "collection": "history", "historyComponent": "summary"]
                            : ["schemaVersion": 3]
                    case "invalidSchema": object["schemaVersion"] = 0
                    case "invalidDate": object["updatedAt"] = "not-a-date"
                    case "blankId": object["operationId"] = " \n"
                    case "blankCollection": object["collection"] = " "
                    case "blankKind": object["kind"] = " "
                    case "invalidKind": object["kind"] = [String]()
                    case "invalidCollection": object["collection"] = [String]()
                    case "unknownKind": object["kind"] = "futureKind"
                    default: object.removeValue(forKey: defect)
                    }
                    try JSONSerialization.data(withJSONObject: object).write(to: directory.appendingPathComponent("partial.json"))
                    let store = InMemoryUserDataSyncStore(dictionaryEntries: deleted ? [] : [Self.dictionaryEntry(
                        entryType: .correction, original: entry.original, replacement: "literal", updatedAt: Self.date(20))])
                    let snapshot = store.dictionaryEntries
                    var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [legacy.itemId],
                        exportedItemVersions: [legacy.itemId: "dictionary-v2|2023-11-14T22:13:30.000Z"],
                        appliedOperationIDs: [legacy.operationId])
                    let previousState = state
                    let cache = CloudFolderSyncCache()
                    let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                    do {
                        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                            entitlements: entitlement, now: Self.date(30), cache: cache)
                        XCTFail("Incomplete envelope must postpone migration: \(context)")
                    } catch CloudFolderSyncError.incompleteMigrationHistory {
                        // The pending deletion or mode change still needs the legacy pattern identity.
                    }
                    XCTAssertEqual(state, previousState, context)
                    XCTAssertEqual(store.dictionaryEntries, snapshot, context)
                    XCTAssertTrue(store.appliedMutations.isEmpty, context)
                    XCTAssertTrue(Self.operationFiles(folder: folder, deviceId: "mac").isEmpty, context)

                    // Unrelated malformed files must not block once the required history arrives.
                    try Self.writeLegacyOperation(legacy, to: folder)
                    let recovered = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                        entitlements: entitlement, now: Self.date(40), cache: cache)
                    XCTAssertEqual(recovered.diagnostics.map(\.kind), [.malformedOperation], context)
                    let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
                        try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
                    }
                    let regexID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original, isRegex: true)
                    XCTAssertTrue(published.contains { $0.schemaVersion == 2 && $0.kind == .delete && $0.itemId == regexID }, context)
                    XCTAssertEqual(store.dictionaryEntries, snapshot, context)
                    XCTAssertFalse(state.appliedOperationIDs.contains("ignored"), context)
                    let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                        entitlements: entitlement, now: Self.date(50), cache: cache)
                    XCTAssertEqual(repeated.operationsWritten, 0, context)
                }
            }
        }
    }

    @MainActor
    func testCompleteIgnoredEnvelopesAllowPackageRecovery() async throws {
        for category in ["history", "future", "future-unknown", "future-numeric"] {
            for updatedAt in ["2023-11-14T22:13:25Z", "2023-11-14T22:13:25.000Z"] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
                let entry = try XCTUnwrap(legacy.dictionary)
                let directory = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/peer")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var object = Self.ignoredOperationEnvelope(category: category)
                object["updatedAt"] = updatedAt
                try JSONSerialization.data(withJSONObject: object).write(to: directory.appendingPathComponent("ignored.json"))
                let store = InMemoryUserDataSyncStore(dictionaryEntries: [entry])
                var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [legacy.itemId],
                    exportedItemVersions: [legacy.itemId: "dictionary-v2|2023-11-14T22:13:30.000Z"],
                    appliedOperationIDs: [legacy.operationId])
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                let recovered = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                    entitlements: entitlement, now: Self.date(30))
                XCTAssertEqual(recovered.operationsWritten, 1, category)
                XCTAssertEqual(recovered.diagnostics.map(\.kind), category == "history" ? [] : [.unsupportedSchema], category)
                let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
                    try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
                }
                XCTAssertEqual(published.count, 1, category)
                XCTAssertEqual(published.first?.schemaVersion, 2, category)
                XCTAssertEqual(published.first?.kind, .upsert, category)
                XCTAssertEqual(store.dictionaryEntries, [entry], category)
                XCTAssertFalse(state.appliedOperationIDs.contains("ignored"), category)
                let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                    entitlements: entitlement, now: Self.date(40))
                XCTAssertEqual(repeated.operationsWritten, 0, category)
            }
        }
    }

    @MainActor
    func testRegexUpgradeWaitsForAppliedLegacyFilesBeforeChangingDataOrState() async throws {
        for mode in ["regex", "deleted", "misimportedLiteral", "missingFile", "onlyPartial"] {
            let folder = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(folder) }
            let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
            let entry = try XCTUnwrap(legacy.dictionary)
            try Self.writeLegacyOperation(legacy, to: folder)
            let operationsFolder = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops")
            let legacyFile = operationsFolder.appendingPathComponent("\(legacy.deviceId)/legacy.json")
            let data = try Data(contentsOf: legacyFile)
            if mode == "missingFile" {
                try FileManager.default.removeItem(at: legacyFile)
            } else {
                try Data("{".utf8).write(to: legacyFile)
            }
            // An older readable literal must not be mistaken for the latest applied mode.
            let older = CloudFolderSyncOperation.upsertDictionary(
                Self.dictionaryEntry(entryType: .correction, original: entry.original, replacement: "old", updatedAt: Self.date(5)),
                itemID: legacy.itemId, deviceId: "old-peer", operationId: "older-literal")
            if mode != "onlyPartial" { try Self.writeLegacyOperation(older, to: folder) }
            try FileManager.default.createDirectory(at: operationsFolder.appendingPathComponent("mac"), withIntermediateDirectories: true)
            let store = InMemoryUserDataSyncStore(dictionaryEntries: mode == "deleted" ? []
                : [mode == "misimportedLiteral" ? entry.preservingRegexMode(false) : entry])
            let snapshot = store.dictionaryEntries
            var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [legacy.itemId],
                exportedItemVersions: [legacy.itemId: "dictionary-v2|2023-11-14T22:13:30.000Z"],
                appliedOperationIDs: [legacy.operationId, older.operationId])
            let previousState = state
            let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
            do {
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(20))
                XCTFail("Migration must wait for the applied operation to become readable")
            } catch CloudFolderSyncError.incompleteMigrationHistory {
                XCTAssertEqual(state.knownLocalItemIDs, previousState.knownLocalItemIDs)
                XCTAssertEqual(state.exportedItemVersions, previousState.exportedItemVersions)
                XCTAssertEqual(state.appliedOperationIDs, previousState.appliedOperationIDs)
            } catch {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(store.dictionaryEntries, snapshot)
            XCTAssertTrue(Self.operationFiles(folder: folder, deviceId: "mac").isEmpty)
            try data.write(to: legacyFile)
            // Unrelated partial files are harmless once the applied history is readable.
            try Data("{".utf8).write(to: legacyFile.deletingLastPathComponent().appendingPathComponent("unapplied-partial.json"))
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
            let published = try Self.operationFiles(folder: folder, deviceId: "mac").map {
                try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
            }
            if mode == "deleted" {
                XCTAssertTrue(store.dictionaryEntries.isEmpty)
                XCTAssertTrue(published.contains { $0.schemaVersion == 2 && $0.kind == .delete })
            } else {
                XCTAssertTrue(try XCTUnwrap(store.dictionaryEntries.first).isRegex)
                XCTAssertEqual(published.count, 1)
                XCTAssertTrue(published.allSatisfy { $0.schemaVersion == 2 && $0.kind == .upsert })
            }
            let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
            XCTAssertEqual(repeated.operationsWritten, 0)
        }
    }

    @MainActor
    func testMigratedRegexEditsDoNotRepublishBecauseOfOldOperationFiles() async throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(folder) }
        let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
        try Self.writeLegacyOperation(legacy, to: folder)
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac")
        let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(20))
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(25))
        let updated = Self.dictionaryEntry(entryType: .correction, original: try XCTUnwrap(legacy.dictionary).original,
            replacement: "edited", updatedAt: Self.date(30), isRegex: true)
        let operation = CloudFolderSyncOperation.upsertDictionary(updated,
            itemID: UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: updated.original, isRegex: true), deviceId: "peer")
        try Self.writeLegacyOperation(operation, to: folder)
        let received = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
        XCTAssertEqual(store.dictionaryEntries.first?.replacement, "edited")
        XCTAssertFalse(received.requiresFollowUpSync)
        let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(50))
        XCTAssertEqual(repeated.operationsWritten, 0)
    }

    @MainActor
    func testLiteralToRegexBeforeFirstUpgradeSyncDeletesTheOldLiteral() async throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(folder) }
        let entry = Self.dictionaryEntry(entryType: .correction, original: "foo", replacement: "bar", updatedAt: Self.date(10))
        let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original)
        let legacy = CloudFolderSyncOperation.upsertDictionary(entry, itemID: oldID, deviceId: "legacy", operationId: "old-literal")
        try Self.writeLegacyOperation(legacy, to: folder)
        func oldState(_ device: String) -> CloudFolderSyncState {
            CloudFolderSyncState(deviceId: device, knownLocalItemIDs: [oldID],
                exportedItemVersions: [oldID: "dictionary-v2|2023-11-14T22:13:30.000Z"], appliedOperationIDs: [legacy.operationId])
        }
        var a = oldState("a")
        var b = oldState("b")
        let first = InMemoryUserDataSyncStore(dictionaryEntries: [entry])
        let changed = InMemoryUserDataSyncStore(dictionaryEntries: [Self.dictionaryEntry(
            entryType: .correction, original: "foo", replacement: "bar", updatedAt: Self.date(20), isRegex: true)])
        let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: first, state: &a, entitlements: entitlement, now: Self.date(30))
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: changed, state: &b, entitlements: entitlement, now: Self.date(40))
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: first, state: &a, entitlements: entitlement, now: Self.date(50))
        for store in [first, changed] {
            XCTAssertEqual(store.dictionaryEntries.count, 1)
            XCTAssertTrue(try XCTUnwrap(store.dictionaryEntries.first).isRegex)
        }
        let published = try Self.operationFiles(folder: folder, deviceId: "b").map {
            try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
        }
        XCTAssertTrue(published.contains { $0.kind == .delete && $0.itemId == oldID && $0.schemaVersion == 1 })
    }

    @MainActor
    func testRemovingRegexBeforeFirstUpgradeSyncDeletesItsMigratedIdentity() async throws {
        for (renamePattern, laterLegacyDelete, convertToLiteral) in [(false, false, false), (true, false, false), (false, true, false), (false, false, true)] {
            let folder = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(folder) }
            let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
            let entry = try XCTUnwrap(legacy.dictionary)
            try Self.writeLegacyOperation(legacy, to: folder)
            func oldState(_ device: String) -> CloudFolderSyncState {
                CloudFolderSyncState(deviceId: device, knownLocalItemIDs: [legacy.itemId],
                    exportedItemVersions: [legacy.itemId: "dictionary-v2|2023-11-14T22:13:30.000Z"], appliedOperationIDs: [legacy.operationId])
            }
            var a = oldState("a")
            var b = oldState("b")
            let first = InMemoryUserDataSyncStore(dictionaryEntries: [entry])
            let removed = InMemoryUserDataSyncStore(dictionaryEntries: renamePattern ? [Self.dictionaryEntry(
                entryType: .correction, original: #"\D+"#, replacement: "#", updatedAt: Self.date(35), isRegex: true)]
                : convertToLiteral ? [Self.dictionaryEntry(entryType: .correction, original: entry.original,
                    replacement: entry.replacement, updatedAt: Self.date(35))] : [])
            let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: first, state: &a, entitlements: entitlement, now: Self.date(30))
            if laterLegacyDelete {
                let deletion = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: legacy.itemId, deviceId: "old-peer", deletedAt: Self.date(35))
                let path = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/\(legacy.deviceId)/other-delete.json")
                try Self.entitlementEncoder.encode(deletion).write(to: path)
            }
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: removed, state: &b, entitlements: entitlement, now: Self.date(40))
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: first, state: &a, entitlements: entitlement, now: Self.date(50))
            for store in [first, removed] {
                XCTAssertFalse(store.dictionaryEntries.contains { $0.isRegex && $0.original == entry.original })
                XCTAssertEqual(store.dictionaryEntries.count, renamePattern || convertToLiteral ? 1 : 0)
                if renamePattern { XCTAssertEqual(store.dictionaryEntries.first?.original, #"\D+"#) }
                if convertToLiteral { XCTAssertFalse(try XCTUnwrap(store.dictionaryEntries.first).isRegex) }
            }
            let rawID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original, isRegex: true)
            let published = try Self.operationFiles(folder: folder, deviceId: "b").map {
                try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
            }
            XCTAssertEqual(published.contains { $0.kind == .delete && $0.itemId == legacy.itemId && $0.schemaVersion == 1 }, !convertToLiteral)
            XCTAssertTrue(published.contains { $0.kind == .delete && $0.itemId == rawID && $0.schemaVersion == 2 })
            let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: removed, state: &b, entitlements: entitlement, now: Self.date(60))
            XCTAssertEqual(repeated.operationsWritten, 0)
        }
    }

    @MainActor
    func testUpgradeRestoresAlreadyAppliedWindowsRegexBeforePublishing() async throws {
        for deviceID in ["aaa-mac", "zzz-mac"] {
            let folder = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(folder) }
            let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
            let regex = try XCTUnwrap(legacy.dictionary)
            try Self.writeLegacyOperation(legacy, to: folder)
            if deviceID == "zzz-mac" {
                let migrated: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v2")
                let peerFolder = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/upgraded-peer")
                try FileManager.default.createDirectory(at: peerFolder, withIntermediateDirectories: true)
                try Self.entitlementEncoder.encode(migrated).write(to: peerFolder.appendingPathComponent("v2.json"))
            }
            let dictionary = DictionaryService(appSupportDirectory: folder.appendingPathComponent("dictionary"))
            try dictionary.applyUserDataSyncMutations([.upsertDictionary(regex.preservingRegexMode(false))])
            let oldEntry = try XCTUnwrap(dictionary.corrections.first)
            oldEntry.usageCount = 7
            let oldUUID = oldEntry.id
            let store = TypeWhisperUserDataSyncStore(dictionaryService: dictionary,
                snippetService: SnippetService(appSupportDirectory: folder.appendingPathComponent("snippets")))
            var state = CloudFolderSyncState(deviceId: deviceID, knownLocalItemIDs: [legacy.itemId],
                exportedItemVersions: [legacy.itemId: "dictionary-v2|2023-11-14T22:13:30.000Z"],
                appliedOperationIDs: [legacy.operationId])
            let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                entitlements: entitlement, now: Self.date(30))
            XCTAssertEqual(dictionary.corrections.count, 1)
            XCTAssertTrue(try XCTUnwrap(dictionary.corrections.first).isRegex)
            XCTAssertEqual(dictionary.corrections.first?.id, oldUUID)
            XCTAssertEqual(dictionary.corrections.first?.usageCount, 7)
            let published = try Self.operationFiles(folder: folder, deviceId: deviceID).map {
                try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
            }
            XCTAssertEqual(published.count, 1)
            XCTAssertTrue(published.allSatisfy { $0.schemaVersion == 2 && $0.kind == .upsert && $0.dictionary?.isRegex == true })
            XCTAssertFalse(state.knownLocalItemIDs.contains(legacy.itemId))
            let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                entitlements: entitlement, now: Self.date(40))
            XCTAssertEqual(repeated.operationsWritten, 0)

            dictionary.addEntry(type: .correction, original: regex.original, replacement: "literal")
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                entitlements: entitlement, now: Self.date(50))
            dictionary.deleteEntry(try XCTUnwrap(dictionary.corrections.first { !$0.isRegex }))
            _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
                entitlements: entitlement, now: Self.date(60))
            let allOperations = try Self.operationFiles(folder: folder, deviceId: deviceID).map {
                try Self.fixtureDecoder.decode(CloudFolderSyncOperation.self, from: Data(contentsOf: $0))
            }
            XCTAssertTrue(allOperations.contains { $0.kind == .delete && $0.itemId == legacy.itemId })
            XCTAssertEqual(dictionary.corrections.count, 1)
        }
    }

    @MainActor
    func testUpgradeKeepsLocallyEditedLegacyLiteral() async throws {
        let folder = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(folder) }
        let legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
        try Self.writeLegacyOperation(legacy, to: folder)
        let literal = Self.dictionaryEntry(entryType: .correction, original: #"\d+"#,
            replacement: "edited", updatedAt: Self.date(20))
        let store = InMemoryUserDataSyncStore(dictionaryEntries: [literal])
        var state = CloudFolderSyncState(deviceId: "mac", knownLocalItemIDs: [legacy.itemId],
            exportedItemVersions: [legacy.itemId: "dictionary-v2|2023-11-14T22:13:30.000Z"],
            appliedOperationIDs: [legacy.operationId])
        _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true), now: Self.date(30))
        XCTAssertEqual(store.dictionaryEntries, [literal])
    }

    @MainActor
    func testSchemaOneRawRegexPrefixTombstoneNeverDeletesSchemaTwoRegex() async throws {
        for hasLocalEntries in [false, true] {
            for hasLegacyUpsert in [false, true] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let regex = Self.dictionaryEntry(entryType: .correction, original: #"\d+"#, replacement: "regex", updatedAt: Self.date(20), isRegex: true)
                let regexID = UserDataSyncIdentity.dictionaryItemID(entryType: regex.entryType, original: regex.original, isRegex: true)
                let literal = Self.dictionaryEntry(entryType: .correction, original: String(regexID.dropFirst("dictionary:correction:".count)), replacement: "literal", updatedAt: Self.date(10))
                let directory = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/legacy")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                if hasLegacyUpsert {
                    let upsert = CloudFolderSyncOperation.upsertDictionary(literal, itemID: regexID, deviceId: "legacy", operationId: "raw-literal")
                    try Self.entitlementEncoder.encode(upsert).write(to: directory.appendingPathComponent("literal.json"))
                }
                let deletion = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: regexID, deviceId: "legacy", deletedAt: Self.date(30))
                var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.entitlementEncoder.encode(deletion)) as? [String: Any])
                raw["schemaVersion"] = 1
                try JSONSerialization.data(withJSONObject: raw).write(to: directory.appendingPathComponent("delete-literal.json"))
                let upsert = CloudFolderSyncOperation.upsertDictionary(regex, itemID: regexID, deviceId: "modern")
                try Self.entitlementEncoder.encode(upsert).write(to: directory.appendingPathComponent("regex.json"))
                let store = InMemoryUserDataSyncStore(dictionaryEntries: hasLocalEntries ? [literal, regex] : [])
                var state = CloudFolderSyncState(deviceId: "mac")
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(35))
                XCTAssertEqual(store.dictionaryEntries, [regex])
                // A first-time exporter can still publish its deleted local literal's
                // tombstone on the next sync. Check that publication then settles.
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
                let repeated = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(42))
                XCTAssertEqual(repeated.operationsWritten, 0)
                let newcomer = InMemoryUserDataSyncStore()
                var newcomerState = CloudFolderSyncState(deviceId: "newcomer")
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: newcomer, state: &newcomerState, entitlements: entitlement, now: Self.date(45))
                XCTAssertEqual(newcomer.dictionaryEntries, [regex])
                let exactDelete = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: regexID, deviceId: "modern", deletedAt: Self.date(50))
                try Self.entitlementEncoder.encode(exactDelete).write(to: directory.appendingPathComponent("delete-regex.json"))
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(60))
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: newcomer, state: &newcomerState, entitlements: entitlement, now: Self.date(65))
                XCTAssertTrue(store.dictionaryEntries.isEmpty)
                XCTAssertTrue(newcomer.dictionaryEntries.isEmpty)
                let afterDeletion = InMemoryUserDataSyncStore()
                var afterDeletionState = CloudFolderSyncState(deviceId: "after-deletion")
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: afterDeletion, state: &afterDeletionState, entitlements: entitlement, now: Self.date(70))
                XCTAssertTrue(afterDeletion.dictionaryEntries.isEmpty)
            }
        }
    }

    @MainActor
    func testSupersededUppercaseLegacyUpsertsStillSupplyDeletionAliases() async throws {
        for entryType in [UserDataSyncDictionaryEntryType.correction, .term] {
            for hasLocalEntry in [false, true] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let entry = Self.dictionaryEntry(entryType: entryType, original: "TEH", replacement: entryType == .correction ? "the" : nil, updatedAt: Self.date(10))
                let rawID = "dictionary:\(entryType.rawValue):TEH"
                let upsert = CloudFolderSyncOperation.upsertDictionary(entry, itemID: rawID, deviceId: "legacy", operationId: "uppercase-upsert")
                try Self.writeLegacyOperation(upsert, to: folder)
                let deletion = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: rawID, deviceId: "legacy", deletedAt: Self.date(20))
                let deletionURL = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/legacy/delete.json")
                try Self.entitlementEncoder.encode(deletion).write(to: deletionURL)
                let store = InMemoryUserDataSyncStore(dictionaryEntries: hasLocalEntry ? [entry] : [])
                var state = CloudFolderSyncState(deviceId: "mac")
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
                XCTAssertTrue(store.dictionaryEntries.isEmpty)
                XCTAssertTrue(state.appliedOperationIDs.contains(upsert.operationId))
                try FileManager.default.removeItem(at: deletionURL)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
                XCTAssertTrue(store.dictionaryEntries.isEmpty)
            }
        }
    }

    @MainActor
    func testUnencodedLegacyLiteralTombstonesDoNotResurrectEntries() async throws {
        for entryType in [UserDataSyncDictionaryEntryType.correction, .term] {
            for hasLocalEntry in [false, true] {
                let folder = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(folder) }
                let entry = Self.dictionaryEntry(entryType: entryType, original: "recieve", replacement: "receive", updatedAt: Self.date(10))
                let rawID = "dictionary:\(entryType.rawValue):recieve"
                let upsert = CloudFolderSyncOperation.upsertDictionary(entry, itemID: rawID, deviceId: "legacy", operationId: "old-upsert")
                try Self.writeLegacyOperation(upsert, to: folder)
                let deletion = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: rawID, deviceId: "legacy", deletedAt: Self.date(20))
                let deletionURL = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/legacy/delete.json")
                try Self.entitlementEncoder.encode(deletion).write(to: deletionURL)
                let store = InMemoryUserDataSyncStore(dictionaryEntries: hasLocalEntry ? [entry] : [])
                var state = CloudFolderSyncState(deviceId: "mac")
                let entitlement = PaidEntitlements(canUseCloudFolderSync: true)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(30))
                XCTAssertTrue(store.dictionaryEntries.isEmpty)
                XCTAssertTrue(state.appliedOperationIDs.contains(upsert.operationId))
                try FileManager.default.removeItem(at: deletionURL)
                _ = try await CloudFolderSyncEngine.sync(folderURL: folder, store: store, state: &state, entitlements: entitlement, now: Self.date(40))
                XCTAssertTrue(store.dictionaryEntries.isEmpty)
            }
        }
    }

    @MainActor
    func testLegacyTombstoneSuppressesLegacyRegexWithoutDeletingMigratedRule() throws {
        var legacy: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v1")
        let oldID = legacy.itemId
        let rawID = UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: #"\d+"#, isRegex: true)
        let oldDelete = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: oldID, deviceId: "old", deletedAt: Self.date(90))
        let winners = CloudFolderSyncEngine.winningOperations(from: [legacy, oldDelete])
        XCTAssertNil(winners[rawID])
        XCTAssertEqual(winners[oldID]?.kind, .delete)
        var unencodedLegacy = legacy
        unencodedLegacy.itemId = #"dictionary:correction:\d+"#
        let unencodedDelete = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: unencodedLegacy.itemId, deviceId: "old", deletedAt: Self.date(90))
        XCTAssertNil(CloudFolderSyncEngine.winningOperations(from: [unencodedLegacy, unencodedDelete])[rawID])
        let migrated: CloudFolderSyncOperation = try Self.decodeFixture("upsert-dictionary-regex-v2")
        XCTAssertEqual(CloudFolderSyncEngine.winningOperations(from: [legacy, migrated, oldDelete])[rawID]?.kind, .upsert)
        legacy.itemId = rawID
        let rawDelete = CloudFolderSyncOperation.delete(collection: .dictionary, itemID: rawID, deviceId: "new", deletedAt: Self.date(90))
        XCTAssertEqual(CloudFolderSyncEngine.winningOperations(from: [legacy, rawDelete])[rawID]?.kind, .delete)
    }

    @MainActor
    func testNewerPackageFormatStopsTheSyncAndKeepsTheManifest() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncNewerManifest")
        defer { TestSupport.remove(folder) }
        let package = CloudFolderSyncEngine.packageURL(for: folder)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let manifestURL = package.appendingPathComponent("manifest.json")
        let newer = Data(#"{"schemaVersion":2,"layout":"unknown to this version"}"#.utf8)
        try newer.write(to: manifestURL)
        let store = InMemoryUserDataSyncStore(snippets: [
            Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.date(10)),
        ])
        var state = CloudFolderSyncState(deviceId: "mac")
        let previousState = state

        do {
            _ = try await Self.sync(folder, store, &state, at: 20)
            XCTFail("A newer package format must stop the sync")
        } catch CloudFolderSyncError.newerPackageFormat {}

        XCTAssertEqual(try Data(contentsOf: manifestURL), newer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: package.path), ["manifest.json"])
        XCTAssertEqual(state, previousState)
    }

    @MainActor
    func testManifestIsWrittenOnlyWhenMissingBrokenOrOlder() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncManifest")
        defer { TestSupport.remove(folder) }
        let manifestURL = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("manifest.json")
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac")
        func manifest() throws -> CloudFolderSyncManifest {
            try Self.fixtureDecoder.decode(CloudFolderSyncManifest.self, from: Data(contentsOf: manifestURL))
        }

        _ = try await Self.sync(folder, store, &state, at: 20)
        XCTAssertEqual(try manifest().schemaVersion, 1)
        XCTAssertEqual(try manifest().updatedAt, Self.date(20))

        // A current manifest keeps its date and the fields this version does not know.
        let current = Data(#"{"schemaVersion":1,"createdBy":"TypeWhisper","updatedAt":"2023-11-14T22:13:25.000Z","extra":true}"#.utf8)
        try current.write(to: manifestURL)
        _ = try await Self.sync(folder, store, &state, at: 30)
        XCTAssertEqual(try Data(contentsOf: manifestURL), current)

        var seconds: TimeInterval = 40
        for replaced in [#"{"schemaVersion":"#, #"{"createdBy":"TypeWhisper"}"#, #"{"schemaVersion":0}"#] {
            try Data(replaced.utf8).write(to: manifestURL)
            _ = try await Self.sync(folder, store, &state, at: seconds)
            XCTAssertEqual(try manifest().schemaVersion, 1, replaced)
            XCTAssertEqual(try manifest().updatedAt, Self.date(seconds), replaced)
            seconds += 10
        }
    }

    @MainActor
    func testUnreadableManifestStopsTheSyncInsteadOfBeingReplaced() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncUnreadableManifest")
        defer { TestSupport.remove(folder) }
        let package = CloudFolderSyncEngine.packageURL(for: folder)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let manifestURL = package.appendingPathComponent("manifest.json")
        let newer = Data(#"{"schemaVersion":2}"#.utf8)
        try newer.write(to: manifestURL)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0)], ofItemAtPath: manifestURL.path)
        let store = InMemoryUserDataSyncStore()
        var state = CloudFolderSyncState(deviceId: "mac")

        do {
            _ = try await Self.sync(folder, store, &state, at: 20)
            XCTFail("An unreadable manifest might be a newer one")
        } catch {}

        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: manifestURL.path)
        XCTAssertEqual(try Data(contentsOf: manifestURL), newer)
    }

    @MainActor
    private static func sync(
        _ folder: URL,
        _ store: InMemoryUserDataSyncStore,
        _ state: inout CloudFolderSyncState,
        at seconds: TimeInterval
    ) async throws -> CloudFolderSyncResult {
        try await CloudFolderSyncEngine.sync(
            folderURL: folder,
            store: store,
            state: &state,
            entitlements: PaidEntitlements(canUseCloudFolderSync: true),
            now: date(seconds)
        )
    }

    @MainActor
    func testUnknownCollectionIsSkippedWithoutBlockingTheRegexUpgrade() async throws {
        for schemaVersion in [1, 2] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncUnknownCollection")
            defer { TestSupport.remove(folder) }
            let directory = CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/newer-client")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("note.json")
            var object: [String: Any] = [
                "schemaVersion": schemaVersion, "operationId": "note-op", "deviceId": "newer-client",
                "collection": "notes", "itemId": "note:1", "kind": "upsert", "updatedAt": "2023-11-14T22:13:25.000Z",
                "note": ["title": "Example"],
            ]
            try JSONSerialization.data(withJSONObject: object).write(to: file)

            // The state of a Mac that last synced before regex support.
            let entry = Self.dictionaryEntry(
                entryType: .correction, original: "teh", replacement: "the", updatedAt: Self.date(10)
            )
            let itemID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original)
            let store = InMemoryUserDataSyncStore(dictionaryEntries: [entry])
            var state = CloudFolderSyncState(
                deviceId: "mac",
                knownLocalItemIDs: [itemID],
                exportedItemVersions: [itemID: "dictionary-v2|2023-11-14T22:13:30.000Z"],
                appliedOperationIDs: ["replaced-package"]
            )

            let result = try await Self.sync(folder, store, &state, at: 20)

            XCTAssertEqual(result.diagnostics, [])
            XCTAssertEqual(result.operationsWritten, 1)
            XCTAssertEqual(store.dictionaryEntries, [entry])
            XCTAssertFalse(state.appliedOperationIDs.contains("note-op"))

            // Without its common metadata the file could be half downloaded.
            object.removeValue(forKey: "updatedAt")
            try JSONSerialization.data(withJSONObject: object).write(to: file)
            let incomplete = try await Self.sync(folder, store, &state, at: 30)
            XCTAssertEqual(incomplete.diagnostics.map(\.kind), [.malformedOperation])
        }
    }

    @MainActor
    func testLegacyAndCanonicalUpsertsOfOneSnippetKeepTheNewerText() async throws {
        for legacyIsNewer in [true, false] {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncSnippetIDs")
            defer { TestSupport.remove(folder) }
            let itemID = UserDataSyncIdentity.snippetItemID(trigger: ";hello")
            try Self.writeOperation(.upsertSnippet(
                Self.snippet(trigger: ";hello", replacement: "Legacy", updatedAt: Self.date(legacyIsNewer ? 20 : 10)),
                itemID: "snippet:;hello", deviceId: "old-client", operationId: "legacy"
            ), to: folder)
            try Self.writeOperation(.upsertSnippet(
                Self.snippet(trigger: ";hello", replacement: "Canonical", updatedAt: Self.date(legacyIsNewer ? 10 : 20)),
                itemID: itemID, deviceId: "windows", operationId: "canonical"
            ), to: folder)
            let store = InMemoryUserDataSyncStore()
            var state = CloudFolderSyncState(deviceId: "mac")

            let result = try await Self.sync(folder, store, &state, at: 30)

            XCTAssertEqual(store.snippets.map(\.replacement), [legacyIsNewer ? "Legacy" : "Canonical"])
            XCTAssertEqual(result.mutationsApplied, 1)
            XCTAssertEqual(state.knownLocalItemIDs, [itemID])
            let repeated = try await Self.sync(folder, store, &state, at: 40)
            XCTAssertEqual(repeated.mutationsApplied, 0)
            XCTAssertEqual(repeated.operationsWritten, 0)
        }
    }

    private static func writeOperation(_ operation: CloudFolderSyncOperation, to folder: URL) throws {
        let directory = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("ops/\(operation.deviceId)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try entitlementEncoder.encode(operation)
            .write(to: directory.appendingPathComponent("\(operation.operationId).json"))
    }

    @MainActor
    func testDeletesUnderOlderItemIDsReachTheirItems() async throws {
        // The Windows IDs come from .NET, for words whose key differs from the Mac's.
        let snippetIDs = [
            (";Sig", "snippet:;sig"), ("Stra\u{DF}e", "snippet:c3RyYcOfZQ"),
            ("\u{130}stanbul", "snippet:SXN0YW5idWw"), ("\u{FB01}le", "snippet:76yBbGU"), ("\u{FB01}le", "snippet:\u{FB01}le"),
        ]
        let dictionaryKeys = [
            ("Recieve", "recieve"), ("Stra\u{DF}e", "c3RyYcOfZQ"), ("\u{130}stanbul", "SXN0YW5idWw"), ("\u{FB01}le", "76yBbGU"),
        ]
        var cases = snippetIDs.map { trigger, itemID in
            (operation: CloudFolderSyncOperation.upsertSnippet(
                Self.snippet(trigger: trigger, replacement: "Text", updatedAt: Self.date(10)),
                itemID: UserDataSyncIdentity.snippetItemID(trigger: trigger), deviceId: "peer", operationId: "upsert"
            ), deletedID: itemID)
        }
        for entryType in [UserDataSyncDictionaryEntryType.term, .correction] {
            cases += dictionaryKeys.map { original, key in
                (operation: .upsertDictionary(
                    Self.dictionaryEntry(
                        entryType: entryType, original: original,
                        replacement: entryType == .correction ? "Text" : nil, updatedAt: Self.date(10)
                    ),
                    itemID: UserDataSyncIdentity.dictionaryItemID(entryType: entryType, original: original),
                    deviceId: "peer", operationId: "upsert"
                ), deletedID: "dictionary:\(entryType.rawValue):\(key)")
            }
        }
        for (upsert, deletedID) in cases {
            XCTAssertNotEqual(upsert.itemId, deletedID)
            for isLocal in [true, false] {
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncOlderIDs")
                defer { TestSupport.remove(folder) }
                // The item is either stored here or known from an upsert in the folder.
                if !isLocal { try Self.writeOperation(upsert, to: folder) }
                try Self.writeOperation(.delete(
                    collection: upsert.collection, itemID: deletedID, deviceId: "windows",
                    deletedAt: Self.date(20), operationId: "delete"
                ), to: folder)
                let store = InMemoryUserDataSyncStore(
                    dictionaryEntries: isLocal ? [upsert.dictionary].compactMap(\.self) : [],
                    snippets: isLocal ? [upsert.snippet].compactMap(\.self) : []
                )
                var state = CloudFolderSyncState(deviceId: "mac")

                _ = try await Self.sync(folder, store, &state, at: 30)

                XCTAssertTrue(store.snippets.isEmpty, "\(deletedID), local: \(isLocal)")
                XCTAssertTrue(store.dictionaryEntries.isEmpty, "\(deletedID), local: \(isLocal)")
            }
        }
    }

    @MainActor
    func testDeleteUnderAnAmbiguousWindowsIDKeepsTheEntriesItMayNotMean() async throws {
        // Windows dropped the voicing mark, so its key for "が" was "か", the current key of
        // another entry, and "ßが" and "ßか" shared the old key "ßか".
        let cases = [
            (deletedID: "snippet:44GL", triggers: ["\u{304C}"], remaining: ["\u{304C}"]),
            (deletedID: "snippet:44GL", triggers: ["\u{304C}", "\u{304B}"], remaining: ["\u{304C}"]),
            (deletedID: "snippet:w5_jgYs", triggers: ["\u{DF}\u{304C}", "\u{DF}\u{304B}"], remaining: ["\u{DF}\u{304C}", "\u{DF}\u{304B}"]),
            (deletedID: "snippet:w5_jgYs", triggers: ["\u{DF}\u{304C}"], remaining: []),
        ]
        for (deletedID, triggers, remaining) in cases {
            let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncAmbiguousID")
            defer { TestSupport.remove(folder) }
            try Self.writeOperation(.delete(
                collection: .snippets, itemID: deletedID, deviceId: "peer",
                deletedAt: Self.date(20), operationId: "delete"
            ), to: folder)
            let store = InMemoryUserDataSyncStore(snippets: triggers.map {
                Self.snippet(trigger: $0, replacement: "Text", updatedAt: Self.date(10))
            })
            var state = CloudFolderSyncState(deviceId: "mac")
            _ = try await Self.sync(folder, store, &state, at: 30)
            XCTAssertEqual(store.snippets.map(\.trigger), remaining, "\(deletedID) \(triggers)")
        }
    }

    @MainActor
    func testOperationsDatedInTheFutureWaitUntilTheirDate() async throws {
        let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncFutureOperations")
        defer { TestSupport.remove(folder) }
        let itemID = UserDataSyncIdentity.snippetItemID(trigger: ";sig")
        try Self.writeOperation(.delete(
            collection: .snippets, itemID: itemID, deviceId: "peer", deletedAt: Self.date(5000), operationId: "future-delete"
        ), to: folder)
        try Self.writeOperation(.upsertSnippet(
            Self.snippet(trigger: ";soon", replacement: "Soon", updatedAt: Self.date(299)),
            itemID: UserDataSyncIdentity.snippetItemID(trigger: ";soon"), deviceId: "peer", operationId: "within-tolerance"
        ), to: folder)
        // Only the payload carries the later date.
        let current = CloudFolderSyncOperation.upsertSnippet(
            Self.snippet(trigger: ";payload", replacement: "Payload", updatedAt: Self.date(10)),
            itemID: UserDataSyncIdentity.snippetItemID(trigger: ";payload"), deviceId: "peer", operationId: "future-payload"
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Self.entitlementEncoder.encode(current)) as? [String: Any]
        )
        var payload = try XCTUnwrap(object["snippet"] as? [String: Any])
        payload["updatedAt"] = "2099-01-01T00:00:00.000Z"
        object["snippet"] = payload
        try JSONSerialization.data(withJSONObject: object).write(
            to: CloudFolderSyncEngine.packageURL(for: folder).appendingPathComponent("ops/peer/future-payload.json")
        )
        let store = InMemoryUserDataSyncStore(snippets: [
            Self.snippet(trigger: ";sig", replacement: "Regards", updatedAt: Self.date(-10)),
        ])
        var state = CloudFolderSyncState(deviceId: "mac")

        let result = try await Self.sync(folder, store, &state, at: 0)

        XCTAssertEqual(store.snippets.map(\.trigger).sorted(), [";sig", ";soon"])
        XCTAssertTrue(state.appliedOperationIDs.contains("within-tolerance"))
        XCTAssertTrue(state.appliedOperationIDs.isDisjoint(with: ["future-delete", "future-payload"]))
        XCTAssertEqual(result.diagnostics, [])
        // Without other changes, the controller syncs again once the delete is due.
        XCTAssertEqual(result.heldBackUntil, Self.date(4700))

        _ = try await Self.sync(folder, store, &state, at: 4701)
        XCTAssertEqual(store.snippets.map(\.trigger), [";soon"])
        XCTAssertTrue(state.appliedOperationIDs.contains("future-delete"))
    }

    @MainActor
    func testLocalItemDatedInTheFutureLosesAgainstAnyOperation() async throws {
        let itemID = UserDataSyncIdentity.snippetItemID(trigger: ";sig")
        let pinned = Self.snippet(trigger: ";sig", replacement: "Wrong clock", updatedAt: Self.date(1_000_000))
        // Before dates were checked, the Mac skipped an older edit but counted it as applied.
        for wasCountedAsApplied in [false, true] {
            for wasEditedHere in [false, true] {
                let context = "applied: \(wasCountedAsApplied), edited here: \(wasEditedHere)"
                let folder = try TestSupport.makeTemporaryDirectory(prefix: "CloudFolderSyncPinnedItem")
                defer { TestSupport.remove(folder) }
                try Self.writeOperation(.upsertSnippet(
                    pinned, itemID: itemID, deviceId: wasEditedHere ? "mac" : "wrong-clock", operationId: "pinned"
                ), to: folder)
                try Self.writeOperation(.upsertSnippet(
                    Self.snippet(trigger: ";sig", replacement: "Current", updatedAt: Self.date(10)),
                    itemID: itemID, deviceId: "peer", operationId: "current"
                ), to: folder)
                let store = InMemoryUserDataSyncStore(snippets: [pinned])
                var state = CloudFolderSyncState(
                    deviceId: "mac",
                    knownLocalItemIDs: [itemID],
                    exportedItemVersions: [itemID: "2023-11-26T12:00:00.000Z"],
                    appliedOperationIDs: wasCountedAsApplied ? ["pinned", "current"] : ["pinned"]
                )

                let result = try await Self.sync(folder, store, &state, at: 20)

                // An edit made on this Mac only gives way to an operation it has not seen.
                let keepsEdit = wasCountedAsApplied && wasEditedHere
                XCTAssertEqual(store.snippets.map(\.replacement), [keepsEdit ? "Wrong clock" : "Current"], context)
                XCTAssertEqual(result.operationsWritten, 0, context)
                let repeated = try await Self.sync(folder, store, &state, at: 30)
                XCTAssertEqual(repeated.mutationsApplied, 0, context)
                XCTAssertEqual(repeated.operationsWritten, 0, context)
            }
        }
    }

    private static func dictionaryEntry(
        entryType: UserDataSyncDictionaryEntryType = .term,
        original: String,
        replacement: String? = nil,
        source: DictionaryEntrySource? = nil,
        updatedAt: Date,
        ctcMinSimilarity: Float? = nil,
        ctcMinSimilarityFieldPresent: Bool? = nil,
        isRegex: Bool = false,
        isRegexFieldPresent: Bool? = nil,
        createdAt: Date = date(1)
    ) -> UserDataSyncDictionaryEntry {
        UserDataSyncDictionaryEntry(
            entryType: entryType,
            original: original,
            replacement: replacement,
            caseSensitive: false,
            isEnabled: true,
            isRegex: isRegex,
            isRegexFieldPresent: isRegexFieldPresent,
            source: source,
            ctcMinSimilarity: ctcMinSimilarity,
            ctcMinSimilarityFieldPresent:
                ctcMinSimilarityFieldPresent,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    private static func ignoredOperationEnvelope(category: String) -> [String: Any] {
        let history = category == "history"
        var object: [String: Any] = [
            "schemaVersion": history ? 1 : 3,
            "operationId": "ignored", "deviceId": "peer", "itemId": "history:00000000-0000-0000-0000-000000000001",
            "collection": history ? "history" : "dictionary", "kind": "upsert", "updatedAt": "2023-11-14T22:13:25Z",
        ]
        if history {
            object["historyPayloadVersion"] = 1
            object["historyGeneration"] = "history-v1"
            object["historyComponent"] = "summary"
            object["historySummary"] = ["recordID": "00000000-0000-0000-0000-000000000001", "text": "Summary"]
        } else if category == "future-unknown" {
            object["collection"] = "futureCollection"
            object["kind"] = "futureKind"
        } else if category == "future-numeric" {
            object["collection"] = 17
            object["kind"] = 23
        }
        return object
    }

    private static func writeLegacyOperation(
        _ operation: CloudFolderSyncOperation,
        to folder: URL
    ) throws {
        let directory = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent(
                "ops/\(operation.deviceId)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let encoded = try entitlementEncoder.encode(operation)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        var dictionary = try XCTUnwrap(
            object["dictionary"] as? [String: Any]
        )
        dictionary.removeValue(forKey: "ctcMinSimilarity")
        object["dictionary"] = dictionary
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(
            to: directory.appendingPathComponent("legacy.json"),
            options: [.atomic]
        )
    }

    private static func snippet(
        trigger: String,
        replacement: String,
        updatedAt: Date
    ) -> UserDataSyncSnippet {
        UserDataSyncSnippet(
            trigger: trigger,
            replacement: replacement,
            caseSensitive: false,
            isEnabled: true,
            createdAt: date(1),
            updatedAt: updatedAt
        )
    }

    private static func historyRecord(
        recordID: UUID,
        finalText: String,
        contentUpdatedAt: Date,
        inboxState: String,
        inboxUpdatedAt: Date
    ) -> UserDataSyncHistoryRecord {
        UserDataSyncHistoryRecord(
            content: UserDataSyncHistoryContentV1(
                recordID: recordID,
                createdAt: date(1),
                updatedAt: contentUpdatedAt,
                originDeviceID: "watch-origin",
                originPlatform: "watchOS",
                source: "appleWatch",
                processingState: "ready",
                rawTranscript: finalText,
                finalText: finalText,
                durationSeconds: 4,
                detectedLanguage: "en",
                engineDisplayName: "Apple Speech"
            ),
            inbox: UserDataSyncHistoryInboxV1(
                recordID: recordID,
                updatedAt: inboxUpdatedAt,
                state: inboxState,
                kind: "watchRecording",
                completionPolicy: .onOpen,
                completedAt: nil,
                safeAction: nil
            ),
            audio: nil,
            localAudioFileURL: nil,
            audioEligible: false
        )
    }

    @MainActor
    private static func makeAutomaticSyncController(
        suiteName: String,
        defaults: UserDefaults,
        folder: URL,
        store: any UserDataSyncStore,
        mode: PremiumSyncMode = .automaticICloud,
        bridge: RecordingPremiumICloudBridge? = nil,
        historyService: HistoryService? = nil,
        historySyncPreferences: HistorySyncPreferences? = nil,
        automaticPollInterval: Duration = .seconds(30)
    ) throws -> CloudFolderSyncController {
        let privateKey = P256.Signing.PrivateKey()
        defaults.set(
            try entitlementEncoder.encode(signedEntitlement(privateKey: privateKey)),
            forKey: "premium.account.cachedEntitlement"
        )
        defaults.set(mode.rawValue, forKey: "premiumSync.mode")
        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: suiteName,
            entitlementPublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
            isSignedInOverride: true,
            automaticallyRefresh: false
        )
        return CloudFolderSyncController(
            premiumAccountService: account,
            syncStore: store,
            historyService: historyService,
            historySyncPreferences: historySyncPreferences,
            defaults: defaults,
            automaticICloudBridge: bridge ?? RecordingPremiumICloudBridge(localFolderURL: folder),
            automaticICloudAvailable: true,
            automaticPollInterval: automaticPollInterval
        )
    }

    private static func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_700_000_000 + seconds)
    }

    private static func makeBridgeRoots() throws -> (local: URL, remote: URL) {
        (
            try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeLocal"),
            try TestSupport.makeTemporaryDirectory(prefix: "ICloudBridgeRemote")
        )
    }

    /// Locks folders, deepest first: a locked folder cannot be listed or looked into, as a
    /// dataless iCloud Drive folder cannot until something fetches its listing.
    private static func lock(_ folders: [URL]) throws {
        for folder in folders {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        }
    }

    /// Unlocks every folder below `root`, so the test can remove it.
    private static func unlockTree(_ root: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let children = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []
        for child in children where (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            unlockTree(child)
        }
    }

    private static func bridgeFileURL(_ path: String, in root: URL) -> URL {
        root.appendingPathComponent("typewhisper-sync", isDirectory: true)
            .appendingPathComponent(path)
    }

    private static func bridgeFileExists(_ path: String, in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: bridgeFileURL(path, in: root).path)
    }

    private static func writeBridgeFile(
        _ path: String,
        in root: URL,
        contents: String? = nil,
        seconds: TimeInterval
    ) throws {
        let file = bridgeFileURL(path, in: root)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data((contents ?? path).utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: date(seconds)],
            ofItemAtPath: file.path
        )
    }

    private static func signedEntitlement(
        privateKey: P256.Signing.PrivateKey,
        expiresAt: Date? = nil
    ) throws -> CrossDevicePremiumEntitlement {
        let entitlement = CrossDevicePremiumEntitlement(
            status: "active",
            tier: "individual",
            source: "polar",
            isLifetime: expiresAt == nil,
            expiresAt: expiresAt,
            deviceLimit: 3,
            verifiedAt: date(10),
            signature: nil
        )
        let payload = try entitlementEncoder.encode(entitlement.signedClaims)
        let signature = try privateKey.signature(for: payload)
        return CrossDevicePremiumEntitlement(
            status: entitlement.status,
            tier: entitlement.tier,
            source: entitlement.source,
            isLifetime: entitlement.isLifetime,
            expiresAt: entitlement.expiresAt,
            deviceLimit: entitlement.deviceLimit,
            verifiedAt: entitlement.verifiedAt,
            signature: "\(base64URL(payload)).\(base64URL(signature.rawRepresentation))"
        )
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func operationFiles(folder: URL, deviceId: String) -> [URL] {
        let directory = CloudFolderSyncEngine.packageURL(for: folder)
            .appendingPathComponent("ops", isDirectory: true)
            .appendingPathComponent(deviceId, isDirectory: true)

        return (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
    }

    private static func decodeFixture<T: Decodable>(_ name: String) throws -> T {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PremiumSync/\(name).json")
        return try fixtureDecoder.decode(T.self, from: Data(contentsOf: fixtureURL))
    }

    private static let fixtureDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = formatter.date(from: value) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: value))
            }
            return date
        }
        return decoder
    }()

    private static let entitlementEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [
                .withInternetDateTime,
                .withFractionalSeconds,
            ]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }()

    private static let stateEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let stateDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// A failing background sync is announced once, and again after a sync succeeded.
final class SyncErrorAnnouncementFilterTests: XCTestCase {
    func testRepeatedErrorIsAnnouncedOnceUntilASyncSucceeds() {
        var filter = SyncErrorAnnouncementFilter()

        XCTAssertTrue(filter.shouldAnnounce("The network connection was lost."))
        // Each retry clears the error first; the same failure is not repeated.
        XCTAssertFalse(filter.shouldAnnounce(nil))
        XCTAssertFalse(filter.shouldAnnounce("The network connection was lost."))
        XCTAssertTrue(filter.shouldAnnounce("The sync folder is not available."))

        // After a successful sync the same failure is new again.
        filter.reset()
        XCTAssertTrue(filter.shouldAnnounce("The sync folder is not available."))
    }
}
