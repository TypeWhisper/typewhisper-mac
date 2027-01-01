import Foundation
@_spi(Testing) import TypeWhisperPluginSDK
import TypeWhisperPluginSDKTesting
import XCTest
@testable import OpenAIVectorMemoryPlugin

final class OpenAIVectorMemoryPluginTests: XCTestCase {
    private var server: StubServer!

    override func setUp() {
        super.setUp()
        let server = StubServer()
        self.server = server
        PluginHTTPClient.configureForTesting { _ in server }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
    }

    override func tearDown() {
        PluginHTTPClient.resetTestingHooks()
        server = nil
        super.tearDown()
    }

    private func memories(_ count: Int, _ name: String = "memory") -> [MemoryEntry] {
        (0..<count).map { MemoryEntry(content: "\(name)-\($0);", type: .fact) }
    }

    private func activePlugin(_ host: PluginTestHostServices) -> OpenAIVectorMemoryPlugin {
        let plugin = OpenAIVectorMemoryPlugin()
        plugin.activate(host: host)
        return plugin
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    func testNothingIsCreatedBeforeMemoriesAreUploaded() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        plugin.setApiKey("another-test-key")

        XCTAssertTrue(plugin.isReady, "otherwise the app offers it no memories")
        let results = try await plugin.search(MemoryQuery(text: "anything"))
        XCTAssertTrue(results.isEmpty)
        try await plugin.store(memories(9))
        try await plugin.deleteAll()
        // Work the plugin might have started in the background gets the time to show up.
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(server.requests, [])
        XCTAssertNil(host.userDefault(forKey: "vectorStoreId"))
    }

    func testTheFirstUploadCreatesTheStore() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)

        try await plugin.store(memories(10))
        try await plugin.store(memories(10, "later"))

        XCTAssertEqual(server.requests, [
            "POST /v1/vector_stores", "POST /v1/files", "POST /v1/vector_stores/vs_1/files",
            "POST /v1/files", "POST /v1/vector_stores/vs_1/files",
        ])
        XCTAssertEqual(host.userDefault(forKey: "vectorStoreId") as? String, "vs_1")
    }

    func testTwoFirstUploadsAtOnceShareOneStore() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        server.holdsStoreCreation = true

        let firstMemories = memories(10, "first"), secondMemories = memories(10, "second")
        async let first: Void = plugin.store(firstMemories)
        async let second: Void = plugin.store(secondMemories)
        try await waitUntil { plugin.memoryCount == 20 && !server.requests.isEmpty }
        // Both saves wait for the store now; a second creation would show up here.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.requests, ["POST /v1/vector_stores"])
        server.holdsStoreCreation = false
        _ = try await (first, second)

        XCTAssertEqual(server.requests.filter { $0 == "POST /v1/vector_stores" }.count, 1)
        for memory in firstMemories + secondMemories {
            XCTAssertEqual(server.uploads.filter { $0.contains(memory.content) }.count, 1, memory.content)
        }
    }

    func testAnExistingStoreStaysInUse() async throws {
        let host = try PluginTestHostServices(
            defaults: ["vectorStoreId": "vs_existing"], secrets: ["api-key": "test-key"]
        )
        let plugin = activePlugin(host)

        try await plugin.store(memories(10))

        XCTAssertEqual(server.requests, ["POST /v1/files", "POST /v1/vector_stores/vs_existing/files"])
        XCTAssertEqual(host.userDefault(forKey: "vectorStoreId") as? String, "vs_existing")
    }

    func testAFailedCreationIsRetriedWithTheNextMemory() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        server.failsStoreCreation = true
        do {
            try await plugin.store(memories(10))
            XCTFail("the failed upload has to be reported")
        } catch {}
        XCTAssertEqual(server.requests, ["POST /v1/vector_stores"], "sent once, a repeat could create a second store")
        XCTAssertEqual(plugin.memoryCount, 10)
        XCTAssertNil(host.userDefault(forKey: "vectorStoreId"))

        server.failsStoreCreation = false
        try await plugin.store(memories(1, "next"))

        XCTAssertEqual(server.uploads.count, 1)
        for memory in memories(10) + memories(1, "next") {
            XCTAssertTrue(server.uploads[0].contains(memory.content), memory.content)
        }
    }

    func testMemoriesWaitingWhenThePluginStopsAreUploaded() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        try await plugin.store(memories(3))

        plugin.deactivate()
        try await waitUntil { server.requests.count == 3 }

        XCTAssertEqual(server.requests, [
            "POST /v1/vector_stores", "POST /v1/files", "POST /v1/vector_stores/vs_1/files",
        ])
        XCTAssertEqual(host.userDefault(forKey: "vectorStoreId") as? String, "vs_1")
    }

    func testAPluginTurnedOnAgainDuringTheStoreCreationUsesThatStore() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let stopped = activePlugin(host)
        try await stopped.store(memories(3))
        server.holdsStoreCreation = true
        stopped.deactivate()
        try await waitUntil { !server.requests.isEmpty }

        let plugin = activePlugin(host)
        let laterMemories = memories(10, "later")
        async let later: Void = plugin.store(laterMemories)
        // The later upload waits for the store now; a second creation would show up here.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.requests, ["POST /v1/vector_stores"])
        server.holdsStoreCreation = false
        try await later
        try await waitUntil { server.requests.count == 5 }

        XCTAssertEqual(server.requests.filter { $0 == "POST /v1/vector_stores" }.count, 1)
        XCTAssertEqual(server.requests.filter { $0 == "POST /v1/vector_stores/vs_1/files" }.count, 2)
        _ = try await plugin.search(MemoryQuery(text: "memory"))
        XCTAssertEqual(server.requests.last, "POST /v1/vector_stores/vs_1/search")
    }

    func testAnUploadEndingWhileThePluginTurnsOnAgainKeepsItsStore() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let stopped = activePlugin(host)
        try await stopped.store(memories(3))
        server.holdsStoreCreation = true
        stopped.deactivate()
        try await waitUntil { !server.requests.isEmpty }

        let plugin = OpenAIVectorMemoryPlugin()
        // The upload ends after the plugin read that there is no store yet.
        plugin.activate(host: HostWithSlowDefaults(base: host) { [server] in
            server?.holdsStoreCreation = false
            let mappingURL = host.pluginDataDirectory.appendingPathComponent("file-mapping.json")
            for _ in 0..<500 where ((try? Data(contentsOf: mappingURL))?.count ?? 0) <= 2 {
                Thread.sleep(forTimeInterval: 0.01)
            }
            Thread.sleep(forTimeInterval: 0.1)
        })
        XCTAssertEqual(server.requests.count, 3, "the upload has to be over by now")
        try await plugin.store(memories(10, "later"))

        XCTAssertEqual(server.requests.filter { $0 == "POST /v1/vector_stores" }.count, 1)
        XCTAssertEqual(server.requests.last, "POST /v1/vector_stores/vs_1/files")
        XCTAssertEqual(plugin.memoryCount, 13)
    }

    func testAnUploadOfTheStoppedPluginKeepsMemoriesSavedMeanwhile() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let stopped = activePlugin(host)
        let uploaded = memories(3)
        try await stopped.store(uploaded)
        server.holdsStoreCreation = true
        stopped.deactivate()
        try await waitUntil { !server.requests.isEmpty }

        let plugin = activePlugin(host)
        try await plugin.store(memories(1, "later"))
        try await plugin.delete([uploaded[0].id])
        server.holdsStoreCreation = false
        let mappingURL = host.pluginDataDirectory.appendingPathComponent("file-mapping.json")
        func mapping() -> [String: String] {
            (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: mappingURL))) ?? [:]
        }
        try await waitUntil { !mapping().isEmpty }

        XCTAssertEqual(Set(mapping().keys), Set(uploaded.dropFirst().map(\.id.uuidString)))
        let entriesURL = host.pluginDataDirectory.appendingPathComponent("entries.json")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: entriesURL)) as? [[String: Any]])
        XCTAssertEqual(saved.compactMap { $0["content"] as? String }, ["memory-1;", "memory-2;", "later-0;"])
        // The turned-on plugin knows the uploaded files, so it can delete them.
        try await plugin.delete([uploaded[1].id])
        XCTAssertEqual(server.requests.last, "DELETE /v1/files/file_1")
    }

    // MARK: - Deletion in the user's account

    /// Two uploaded files in the store vs_1. The requests start after that.
    private func pluginWithTwoUploads(_ host: PluginTestHostServices) async throws -> OpenAIVectorMemoryPlugin {
        let plugin = activePlugin(host)
        try await plugin.store(memories(10))
        try await plugin.store(memories(10, "later"))
        server.forgetRequests()
        return plugin
    }

    private func assertIncomplete(_ deletion: () async throws -> Void, line: UInt = #line) async {
        do {
            try await deletion()
            XCTFail("what is still there must not be reported as deleted", line: line)
        } catch {}
    }

    private let allDeletions = [
        "DELETE /v1/files/file_1", "DELETE /v1/files/file_2", "DELETE /v1/vector_stores/vs_1",
    ]

    func testClearAllDeletesTheUploadedFilesAndTheStore() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = try await pluginWithTwoUploads(host)

        try await plugin.deleteAll()

        XCTAssertEqual(server.requests, allDeletions)
        XCTAssertEqual(plugin.memoryCount, 0)
        let hasUnconfirmedDeletions = await plugin.hasUnconfirmedDeletions()
        XCTAssertFalse(hasUnconfirmedDeletions)
    }

    func testClearAllKeepsWhatFailedForTheNextAttemptAfterARestart() async throws {
        // 0 is offline. The store stays as well, it shows later whether a missing file is gone.
        for status in [0, 400, 401, 429, 500] {
            server.reset()
            let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
            let plugin = try await pluginWithTwoUploads(host)
            server.statuses = ["/v1/files/file_2": status]

            await assertIncomplete { try await plugin.deleteAll() }
            XCTAssertEqual(Set(server.requests), Set(allDeletions.prefix(2)), "status \(status)")
            plugin.deactivate()

            server.statuses = [:]
            server.forgetRequests()
            let restarted = activePlugin(host)
            let isPending = await restarted.hasUnconfirmedDeletions()
            XCTAssertTrue(isPending, "status \(status)")
            try await restarted.deleteAll()
            XCTAssertEqual(server.requests, Array(allDeletions.dropFirst()), "status \(status)")
        }
    }

    func testClearAllWithoutAKeyKeepsTheFilesForLater() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = try await pluginWithTwoUploads(host)
        plugin.setApiKey("")

        await assertIncomplete { try await plugin.deleteAll() }
        XCTAssertEqual(server.requests, [])

        plugin.setApiKey("test-key")
        await plugin.retryDeletions()
        XCTAssertEqual(server.requests, allDeletions)
    }

    func testAMissingFileCountsAsDeletedWhenItsStoreIsReachable() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = try await pluginWithTwoUploads(host)
        server.statuses = ["/v1/files/file_1": 404]

        try await plugin.deleteAll()

        XCTAssertEqual(server.requests, allDeletions)
    }

    func testMissingFilesOfAnotherProjectAreKept() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = try await pluginWithTwoUploads(host)
        plugin.setApiKey("key-of-another-project")
        server.statuses = ["/v1/files/file_1": 404, "/v1/files/file_2": 404, "/v1/vector_stores/vs_1": 404]

        await assertIncomplete { try await plugin.deleteAll() }

        plugin.setApiKey("test-key")
        server.statuses = [:]
        server.forgetRequests()
        try await plugin.deleteAll()
        XCTAssertEqual(server.requests, allDeletions)
    }

    func testAStoreDeletedByTheUserCountsAsDeletedAfterAConfirmedFile() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = try await pluginWithTwoUploads(host)
        server.statuses = ["/v1/files/file_2": 404, "/v1/vector_stores/vs_1": 404]

        try await plugin.deleteAll()

        let isPending = await plugin.hasUnconfirmedDeletions()
        XCTAssertFalse(isPending)
    }

    func testFilesOfTwoProjectsDoNotVouchForEachOther() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let first = activePlugin(host)
        try await first.store(memories(10))
        // The new key belongs to another project, which does not have the store.
        first.setApiKey("key-of-another-project")
        server.statuses = ["/v1/vector_stores/vs_1/files": 404]
        try await first.store(memories(10, "later"))
        first.deactivate()
        let plugin = activePlugin(host)
        server.statuses = ["/v1/files/file_1": 404, "/v1/vector_stores/vs_1": 404]

        await assertIncomplete { try await plugin.deleteAll() }

        plugin.setApiKey("test-key")
        server.statuses = [:]
        server.forgetRequests()
        try await plugin.deleteAll()
        XCTAssertEqual(server.requests, ["DELETE /v1/files/file_1", "DELETE /v1/vector_stores/vs_1"])
    }

    func testAFileThatFailedToAttachDoesNotVouchForOthers() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        let saved = memories(10)
        try await plugin.store(saved)
        server.statuses = ["/v1/files/file_1": 0]
        await assertIncomplete { try await plugin.delete([saved[0].id]) }

        // The new key belongs to another project, and the connection fails during its upload.
        plugin.setApiKey("key-of-another-project")
        server.statuses = [
            "/v1/files/file_1": 404, "/v1/vector_stores/vs_1": 404, "/v1/vector_stores/vs_1/files": 0,
        ]
        await assertIncomplete { try await plugin.store(memories(10, "later")) }
        let isPending = await plugin.hasUnconfirmedDeletions()
        XCTAssertTrue(isPending)

        plugin.setApiKey("test-key")
        server.statuses = [:]
        server.forgetRequests()
        await plugin.retryDeletions()
        XCTAssertEqual(server.requests, ["DELETE /v1/files/file_1"])
    }

    func testNothingIsClearedIfTheIDsCannotBeSaved() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        let saved = memories(10)
        try await plugin.store(saved)
        server.forgetRequests()
        let directory = host.pluginDataDirectory.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }

        var edited = saved[0]
        edited.content = "corrected;"
        await assertIncomplete { try await plugin.update(edited) }
        await assertIncomplete { try await plugin.delete([saved[0].id]) }
        await assertIncomplete { try await plugin.deleteAll() }

        XCTAssertEqual(server.requests, [])
        let kept = try await plugin.listAll(offset: 0, limit: 10)
        XCTAssertEqual(Set(kept.map(\.content)), Set(saved.map(\.content)))
        XCTAssertEqual(host.userDefault(forKey: "vectorStoreId") as? String, "vs_1")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        try await plugin.deleteAll()
        XCTAssertEqual(server.requests, ["DELETE /v1/files/file_1", "DELETE /v1/vector_stores/vs_1"])
    }

    func testAQuitDuringClearAllDoesNotKeepTheDeletedStore() async throws {
        let host = try PluginTestHostServices(
            defaults: ["vectorStoreId": "vs_old"], secrets: ["api-key": "test-key"]
        )
        // Only the note was saved. The memory, its file ID and the store ID are still there.
        let memory = memories(1, "old")[0]
        let directory = host.pluginDataDirectory
        try JSONEncoder.memoryEncoder.encode([memory]).write(to: directory.appendingPathComponent("entries.json"))
        try JSONEncoder().encode([memory.id.uuidString: "file_old"])
            .write(to: directory.appendingPathComponent("file-mapping.json"))
        let note = #"[{"storeId":"vs_old","fileIds":["file_old"],"deletesStore":true,"mayMixProjects":false,"clearsMemories":true}]"#
        try Data(note.utf8).write(to: directory.appendingPathComponent("pending-deletions.json"))

        var plugin = activePlugin(host)
        XCTAssertEqual(plugin.memoryCount, 0)
        XCTAssertNil(host.userDefault(forKey: "vectorStoreId"))
        await plugin.retryDeletions()
        XCTAssertEqual(server.requests, ["DELETE /v1/files/file_old", "DELETE /v1/vector_stores/vs_old"])

        try await plugin.store(memories(10))
        XCTAssertEqual(server.requests.last, "POST /v1/vector_stores/vs_1/files")
        XCTAssertEqual(server.uploads.count, 1)
        XCTAssertFalse(server.uploads.contains { $0.contains("old") })

        // The new memories stay after the next restart.
        plugin = activePlugin(host)
        XCTAssertEqual(plugin.memoryCount, 10)
    }

    /// The files are still to be deleted, but the memories saved since then are new.
    func testMemoriesSavedAfterAnUnfinishedClearAllAreKept() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        var plugin = try await pluginWithTwoUploads(host)
        server.statuses = ["/v1/files/file_1": 0]
        await assertIncomplete { try await plugin.deleteAll() }
        try await plugin.store(memories(1, "new"))

        plugin = activePlugin(host)
        XCTAssertEqual(plugin.memoryCount, 1)
        let isPending = await plugin.hasUnconfirmedDeletions()
        XCTAssertTrue(isPending)
    }

    func testAFailedCleanupAfterClearAllIsAnnounced() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        server.holdsAttachment = true
        let saved = memories(10)
        async let upload: Void = plugin.store(saved)
        try await waitUntil { server.requests.last == "POST /v1/vector_stores/vs_1/files" }
        try await plugin.deleteAll()

        let announced = expectation(forNotification: OpenAIVectorMemoryPlugin.deletionRoundEnded, object: nil)
        server.statuses = ["/v1/files/file_1": 0]
        server.holdsAttachment = false
        try await upload
        await fulfillment(of: [announced], timeout: 5)
        let isPending = await plugin.hasUnconfirmedDeletions()
        XCTAssertTrue(isPending)
    }

    func testOnlyTheUserDiscardsUnconfirmedDeletions() async throws {
        for status in [0, 401, 403, 404, 429] {
            server.reset()
            let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
            let plugin = try await pluginWithTwoUploads(host)
            server.statuses = Dictionary(uniqueKeysWithValues: [
                "/v1/files/file_1", "/v1/files/file_2", "/v1/vector_stores/vs_1",
            ].map { ($0, status) })
            await assertIncomplete { try await plugin.deleteAll() }
            await plugin.retryDeletions()
            var isPending = await plugin.hasUnconfirmedDeletions()
            XCTAssertTrue(isPending, "status \(status)")

            // A note that stays on the disk would bring the notice back with the next start.
            let directory = host.pluginDataDirectory.path
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory)
            XCTAssertThrowsError(try plugin.discardPendingDeletions())
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
            isPending = await plugin.hasUnconfirmedDeletions()
            XCTAssertTrue(isPending, "status \(status)")

            try plugin.discardPendingDeletions()
            plugin.deactivate()
            let restarted = activePlugin(host)
            isPending = await restarted.hasUnconfirmedDeletions()
            XCTAssertFalse(isPending, "status \(status)")
            server.forgetRequests()
            await restarted.retryDeletions()
            XCTAssertEqual(server.requests, [], "status \(status)")
        }
    }

    func testAFailedDeletionOfOneMemoryIsRepeated() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        let saved = memories(10)
        try await plugin.store(saved)
        server.statuses = ["/v1/files/file_1": 0]

        await assertIncomplete { try await plugin.delete([saved[0].id]) }

        server.statuses = [:]
        server.forgetRequests()
        await plugin.retryDeletions()
        XCTAssertEqual(server.requests, ["DELETE /v1/files/file_1"], "the store stays in use")
        XCTAssertEqual(server.uploads.count, 2)
        XCTAssertEqual(plugin.memoryCount, 9)
    }

    func testAFileUploadedDuringClearAllIsDeleted() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        server.holdsAttachment = true
        let saved = memories(10)
        async let upload: Void = plugin.store(saved)
        try await waitUntil { server.requests.last == "POST /v1/vector_stores/vs_1/files" }

        try await plugin.deleteAll()
        server.holdsAttachment = false
        try await upload
        try await waitUntil { server.requests.contains("DELETE /v1/files/file_1") }
    }

    // MARK: - Changes to uploaded memories

    private let replacement = [
        "POST /v1/files", "POST /v1/vector_stores/vs_1/files", "DELETE /v1/files/file_1",
    ]

    func testDeletingMemoriesUploadsTheOthersOfTheirFileOnce() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        let saved = memories(10)
        try await plugin.store(saved)
        server.forgetRequests()

        try await plugin.delete(saved.prefix(3).map(\.id))

        XCTAssertEqual(server.requests, replacement)
        for (index, memory) in saved.enumerated() {
            XCTAssertEqual(server.upload(1).contains(memory.content), index >= 3, memory.content)
        }
        server.forgetRequests()
        try await plugin.delete(saved.dropFirst(3).map(\.id))
        XCTAssertEqual(server.requests, ["DELETE /v1/files/file_2"], "nothing is left to upload")
    }

    func testAFileStaysUntilItsOwnReplacementIsUploaded() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        let first = memories(10, "first")
        let second = memories(10, "second")
        try await plugin.store(first)
        try await plugin.store(second)
        server.forgetRequests()

        server.holdsAttachment = true
        async let firstDeletion: Void = plugin.delete([first[0].id])
        try await waitUntil { server.requests.last == "POST /v1/vector_stores/vs_1/files" }
        async let secondDeletion: Void = plugin.delete([second[0].id])
        try await waitUntil { plugin.memoryCount == 18 }
        server.holdsAttachment = false
        try await firstDeletion
        try await secondDeletion

        XCTAssertEqual(server.requests, [
            "POST /v1/files", "POST /v1/vector_stores/vs_1/files", "DELETE /v1/files/file_1",
            "POST /v1/files", "POST /v1/vector_stores/vs_1/files", "DELETE /v1/files/file_2"
        ])
    }

    func testAnEditedMemoryReplacesItsFile() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        let saved = memories(10)
        try await plugin.store(saved)
        server.forgetRequests()

        var edited = saved[0]
        edited.lastAccessedAt = Date()
        try await plugin.update(edited)
        XCTAssertEqual(server.requests, [], "the uploaded text is the same")
        edited.content = "corrected;"
        try await plugin.update(edited)

        XCTAssertEqual(server.requests, replacement)
        XCTAssertTrue(server.upload(1).contains("corrected;"))
        XCTAssertFalse(server.upload(1).contains(saved[0].content))
        XCTAssertTrue(server.upload(1).contains(saved[9].content))
    }

    func testAFailedReplacementKeepsTheOldFile() async throws {
        for (path, status) in [("/v1/files", 0), ("/v1/vector_stores/vs_1/files", 429)] {
            server.reset()
            let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
            let plugin = activePlugin(host)
            let saved = memories(10)
            try await plugin.store(saved)
            server.statuses = [path: status]

            await assertIncomplete { try await plugin.delete([saved[0].id]) }
            let isPending = await plugin.hasUnconfirmedDeletions()
            XCTAssertTrue(isPending, path)
            XCTAssertFalse(server.requests.contains("DELETE /v1/files/file_1"), path)

            // The next upload replaces the file as well.
            server.statuses = [:]
            try await plugin.store(memories(1, "next"))
            XCTAssertTrue(server.uploads.last?.contains(saved[9].content) == true, path)
            XCTAssertFalse(server.uploads.last?.contains(saved[0].content) == true, path)
            let isStillPending = await plugin.hasUnconfirmedDeletions()
            XCTAssertFalse(isStillPending, path)
            XCTAssertEqual(server.requests.last, "DELETE /v1/files/file_1", path)
        }
    }

    /// Without a key nothing can replace the file, so it stays, also after a restart.
    func testAMemoryDeletedWithoutAKeyIsReplacedWithTryAgain() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        var plugin = activePlugin(host)
        let saved = memories(10)
        let others = memories(10, "other")
        try await plugin.store(saved)
        try await plugin.store(others)
        server.forgetRequests()
        plugin.setApiKey("")
        await assertIncomplete { try await plugin.delete([saved[0].id]) }

        plugin = activePlugin(host)
        plugin.setApiKey("test-key")
        try await plugin.delete(others.map(\.id))
        XCTAssertEqual(server.requests, ["DELETE /v1/files/file_2"], "file_1 has no replacement yet")
        var isPending = await plugin.hasUnconfirmedDeletions()
        XCTAssertTrue(isPending)

        server.forgetRequests()
        await plugin.retryDeletions()
        XCTAssertEqual(server.requests, [
            "POST /v1/files", "POST /v1/vector_stores/vs_1/files", "DELETE /v1/files/file_1",
        ])
        XCTAssertTrue(server.upload(2).contains(saved[9].content))
        XCTAssertFalse(server.upload(2).contains(saved[0].content))
        isPending = await plugin.hasUnconfirmedDeletions()
        XCTAssertFalse(isPending)
    }

    /// The text of a deleted memory must not stay in the old file unnoticed.
    func testMemoriesDeletedFromAFileThatWaitsForItsReplacement() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        let saved = memories(10)
        try await plugin.store(saved)
        server.forgetRequests()
        plugin.setApiKey("")
        await assertIncomplete { try await plugin.delete([saved[0].id]) }
        await assertIncomplete { try await plugin.delete([saved[1].id]) }

        plugin.setApiKey("test-key")
        try await plugin.delete(saved.map(\.id))
        XCTAssertEqual(server.requests, ["DELETE /v1/files/file_1"], "nothing is left to upload")
        let isPending = await plugin.hasUnconfirmedDeletions()
        XCTAssertFalse(isPending)
    }

    func testAReplacementCountsOnlyAfterItWasProcessed() async throws {
        for result in ["completed", "failed", "cancelled"] {
            server.reset()
            let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
            let plugin = activePlugin(host)
            plugin.processingPollInterval = .milliseconds(1)
            let saved = memories(10)
            try await plugin.store(saved)
            server.forgetRequests()
            server.processing = ["in_progress", "in_progress", result]

            if result == "completed" {
                try await plugin.delete([saved[0].id])
            } else {
                await assertIncomplete { try await plugin.delete([saved[0].id]) }
            }

            let poll = "GET /v1/vector_stores/vs_1/files/file_2"
            XCTAssertEqual(Array(server.requests.prefix(5)), [
                "POST /v1/files", "POST /v1/vector_stores/vs_1/files", poll, poll,
                "DELETE /v1/files/\(result == "completed" ? "file_1" : "file_2")",
            ], result)
            try await plugin.store(memories(1, "next"))
            let isSentAgain = server.uploads.last?.contains("next-0;") == true
            XCTAssertEqual(isSentAgain, result != "completed", result)
            // The round that deletes file_1 must not reach into the next pass.
            let isPending = await plugin.hasUnconfirmedDeletions()
            XCTAssertFalse(isPending, result)
        }
    }

    func testTheLastAnswerAboutTheProcessingCounts() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        plugin.processingPollInterval = .milliseconds(1)
        server.processing = Array(repeating: "in_progress", count: 30)

        try await plugin.store(memories(10))
        XCTAssertEqual(server.requests.filter { $0.hasPrefix("GET") }.count, 30)
        XCTAssertFalse(server.requests.contains { $0.hasPrefix("DELETE") })
    }

    func testAFileThatIsNeverProcessedIsSentAgain() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        plugin.processingPollInterval = .milliseconds(1)
        server.processing = Array(repeating: "in_progress", count: 31)

        await assertIncomplete { try await plugin.store(memories(10)) }
        try await waitUntil { server.requests.last == "DELETE /v1/files/file_1" }

        server.processing = []
        try await plugin.store(memories(1, "next"))
        XCTAssertTrue(server.upload(1).contains("memory-9;"))
    }

    func testAQuitDuringAReplacementUploadsTheMemoriesAgain() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let first = activePlugin(host)
        let saved = memories(10)
        try await first.store(saved)
        first.deactivate()
        // Only the note was saved. The memories still have the ID of the old file.
        let note = #"[{"storeId":"vs_1","fileIds":["file_1"],"deletesStore":false,"mayMixProjects":false,"clearsMemories":false}]"#
        try Data(note.utf8).write(to: host.pluginDataDirectory.appendingPathComponent("pending-deletions.json"))

        let plugin = activePlugin(host)
        try await plugin.store(memories(1, "next"))

        XCTAssertEqual(server.uploads.count, 2)
        XCTAssertTrue(server.upload(1).contains(saved[9].content))
    }

    func testAMemoryEditedDuringItsUploadIsUploadedAgain() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        let saved = memories(10)
        server.holdsAttachment = true
        async let upload: Void = plugin.store(saved)
        try await waitUntil { server.requests.last == "POST /v1/vector_stores/vs_1/files" }

        var edited = saved[0]
        edited.content = "corrected;"
        try await plugin.update(edited)
        server.holdsAttachment = false
        try await upload
        try await waitUntil { server.requests.last == "DELETE /v1/files/file_1" }

        XCTAssertEqual(server.uploads.count, 2)
        XCTAssertTrue(server.upload(1).contains("corrected;"))
        XCTAssertFalse(server.upload(1).contains(saved[0].content))
        try await plugin.delete(saved.map(\.id))
        XCTAssertEqual(server.requests.last, "DELETE /v1/files/file_2")
    }

    func testMemoriesWithoutAFileWaitForTheNextUpload() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let waiting = memories(12)
        try JSONEncoder.memoryEncoder.encode(waiting)
            .write(to: host.pluginDataDirectory.appendingPathComponent("entries.json"))

        let first = activePlugin(host)
        // All that opening the settings asks for.
        _ = await first.hasUnconfirmedDeletions()
        first.deactivate()
        let plugin = activePlugin(host)
        // An upload started in the background gets the time to show up.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.requests, [])

        try await plugin.store(memories(1, "next"))
        XCTAssertEqual(server.uploads.count, 1)
        for memory in waiting + memories(1, "next") {
            XCTAssertTrue(server.upload(0).contains(memory.content), memory.content)
        }
    }

    func testAFileThatCouldNotBeAttachedIsDeleted() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "test-key"])
        let plugin = activePlugin(host)
        for (number, status) in [0, 429, 500].enumerated() {
            server.statuses = ["/v1/vector_stores/vs_1/files": status]
            await assertIncomplete { try await plugin.store(memories(10, "status-\(status)")) }
            try await waitUntil { server.requests.contains("DELETE /v1/files/file_\(number + 1)") }
        }

        server.statuses = [:]
        try await plugin.store(memories(1, "next"))
        for name in ["status-0", "status-429", "status-500"] {
            XCTAssertTrue(server.uploads.last?.contains("\(name)-9;") == true, "\(name) has to be sent again")
        }
    }
}

/// Runs work between reading the vector store ID and returning it.
private final class HostWithSlowDefaults: HostServices, @unchecked Sendable {
    private let base: PluginTestHostServices
    private let afterReading: () -> Void

    init(base: PluginTestHostServices, afterReading: @escaping () -> Void) {
        self.base = base
        self.afterReading = afterReading
    }

    func userDefault(forKey key: String) -> Any? {
        let value = base.userDefault(forKey: key)
        if key == "vectorStoreId" { afterReading() }
        return value
    }

    func setUserDefault(_ value: Any?, forKey key: String) { base.setUserDefault(value, forKey: key) }
    func storeSecret(key: String, value: String) throws { try base.storeSecret(key: key, value: value) }
    func loadSecret(key: String) -> String? { base.loadSecret(key: key) }
    var pluginDataDirectory: URL { base.pluginDataDirectory }
    var activeAppBundleId: String? { base.activeAppBundleId }
    var activeAppName: String? { base.activeAppName }
    var eventBus: EventBusProtocol { base.eventBus }
    var availableRuleNames: [String] { base.availableRuleNames }
    var availableWorkflows: [PluginWorkflowInfo] { base.availableWorkflows }
    func notifyCapabilitiesChanged() { base.notifyCapabilitiesChanged() }
    func openPluginSettings() { base.openPluginSettings() }
    func setStreamingDisplayActive(_ active: Bool) { base.setStreamingDisplayActive(active) }
}

/// Answers like the OpenAI API for the requests the plugin makes. Nothing leaves the Mac.
private final class StubServer: PluginHTTPClientSession, @unchecked Sendable {
    private struct State {
        var requests: [String] = []
        var uploads: [String] = []
        var createdStores = 0
        var holdsStoreCreation = false
        var failsStoreCreation = false
        var holdsAttachment = false
        var statuses: [String: Int] = [:]
        var processing: [String] = []
    }

    private let lock = NSLock()
    private var state = State()

    var requests: [String] { lock.withLock { state.requests } }
    var uploads: [String] { lock.withLock { state.uploads } }
    /// Empty if there was no such upload.
    func upload(_ index: Int) -> String { uploads.dropFirst(index).first ?? "" }
    var holdsStoreCreation: Bool {
        get { lock.withLock { state.holdsStoreCreation } }
        set { lock.withLock { state.holdsStoreCreation = newValue } }
    }
    var failsStoreCreation: Bool {
        get { lock.withLock { state.failsStoreCreation } }
        set { lock.withLock { state.failsStoreCreation = newValue } }
    }

    var holdsAttachment: Bool {
        get { lock.withLock { state.holdsAttachment } }
        set { lock.withLock { state.holdsAttachment = newValue } }
    }
    /// The status a path answers with instead of its usual response, 0 for no connection.
    var statuses: [String: Int] {
        get { lock.withLock { state.statuses } }
        set { lock.withLock { state.statuses = newValue } }
    }

    /// The next states of attached files, completed after that.
    var processing: [String] {
        get { lock.withLock { state.processing } }
        set { lock.withLock { state.processing = newValue } }
    }

    func forgetRequests() { lock.withLock { state.requests = [] } }
    func reset() { lock.withLock { state = State() } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        lock.withLock { state.requests.append("\(request.httpMethod ?? "GET") \(url.path)") }
        if let status = statuses[url.path] {
            if status == 0 { throw URLError(.notConnectedToInternet) }
            return response(url, status: status, ["error": "refused"])
        }
        if request.httpMethod == "DELETE" { return response(url, ["id": url.lastPathComponent, "deleted": true]) }
        if url.path.hasPrefix("/v1/vector_stores/vs"), url.path.contains("/files") {
            while holdsAttachment { try await Task.sleep(for: .milliseconds(5)) }
            let status = lock.withLock { state.processing.isEmpty ? "completed" : state.processing.removeFirst() }
            return response(url, ["id": "file", "status": status])
        }
        switch url.path {
        case "/v1/vector_stores":
            while holdsStoreCreation { try await Task.sleep(for: .milliseconds(5)) }
            if failsStoreCreation { return response(url, status: 500, ["error": "unavailable"]) }
            let number = lock.withLock { () -> Int in
                state.createdStores += 1
                return state.createdStores
            }
            return response(url, ["id": "vs_\(number)"])
        case "/v1/files":
            let number = lock.withLock { () -> Int in
                state.uploads.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
                return state.uploads.count
            }
            return response(url, ["id": "file_\(number)"])
        default:
            return response(url, ["id": "ok", "data": [[String: String]]()])
        }
    }

    func finishTasksAndInvalidate() {}

    private func response(_ url: URL, status: Int = 200, _ body: [String: Any]) -> (Data, URLResponse) {
        (
            (try? JSONSerialization.data(withJSONObject: body)) ?? Data(),
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        )
    }
}
