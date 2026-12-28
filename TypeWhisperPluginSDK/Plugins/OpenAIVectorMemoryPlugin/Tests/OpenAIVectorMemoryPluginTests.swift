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
    }

    private let lock = NSLock()
    private var state = State()

    var requests: [String] { lock.withLock { state.requests } }
    var uploads: [String] { lock.withLock { state.uploads } }
    var holdsStoreCreation: Bool {
        get { lock.withLock { state.holdsStoreCreation } }
        set { lock.withLock { state.holdsStoreCreation = newValue } }
    }
    var failsStoreCreation: Bool {
        get { lock.withLock { state.failsStoreCreation } }
        set { lock.withLock { state.failsStoreCreation = newValue } }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        lock.withLock { state.requests.append("\(request.httpMethod ?? "GET") \(url.path)") }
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
