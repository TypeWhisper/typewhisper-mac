import Foundation
import SwiftUI
import TypeWhisperPluginSDK

private let openAIVectorMemoryLocalizationBundle: Bundle = {
    Bundle(for: OpenAIVectorMemoryPlugin.self)
}()

// MARK: - Plugin Entry Point

@objc(OpenAIVectorMemoryPlugin)
final class OpenAIVectorMemoryPlugin: NSObject, TypeWhisperPlugin, MemoryStoragePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.memory.openai-vector"
    static let pluginName = "OpenAI Vector Memory"

    var storageName: String { String(localized: "OpenAI Vector Store", bundle: openAIVectorMemoryLocalizationBundle) }
    /// The vector store is created with the first upload, so a key is all it takes.
    var isReady: Bool { lock.withLock { state.apiKey } != nil }
    var memoryCount: Int { lock.withLock { state.memories.entries.count } }

    /// Memories can be saved, searched and deleted at the same time, so all of it is read
    /// and changed with the lock held. The host is called without the lock.
    private struct State {
        var host: HostServices?
        var apiKey: String?
        var memories = Memories()
    }

    /// The saved memories and their vector store. An upload can go on after the plugin is
    /// turned off. Turned on again meanwhile, the new instance shares this with the old one,
    /// so there is one vector store and neither overwrites what the other saved.
    private final class Memories: @unchecked Sendable {
        var localEntriesURL: URL?
        var fileMappingURL: URL?
        var vectorStoreId: String?
        /// The running creation of the vector store. Uploads that need it meanwhile wait for it.
        var storeCreation: Task<String, Error>?
        var runningUploads = 0
        var entries: [MemoryEntry] = []
        var unsyncedIds: Set<UUID> = []
        var fileMapping: [UUID: String] = [:]
    }

    private struct WeakMemories {
        weak var memories: Memories?
    }

    /// One lock for all instances, because they can share their memories.
    private static let lock = NSLock()
    /// The memories in use, by the plugin's data directory.
    nonisolated(unsafe) private static var memoriesInUse: [URL: WeakMemories] = [:]

    private var lock: NSLock { Self.lock }
    private var state = State()
    private let batchSize = 10

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        let directory = host.pluginDataDirectory
        // Joined before the host is asked: an upload that ends meanwhile changes its value.
        let (memories, isUploading) = lock.withLock { () -> (Memories, Bool) in
            let memories = Self.memoriesInUse[directory]?.memories ?? Memories()
            Self.memoriesInUse[directory] = WeakMemories(memories: memories)
            return (memories, memories.runningUploads > 0)
        }
        let apiKey = host.loadSecret(key: "api-key")
        let vectorStoreId = host.userDefault(forKey: "vectorStoreId") as? String
        lock.withLock {
            state.host = host
            state.apiKey = apiKey
            state.memories = memories
            // The shared state of an upload is newer than the files and the host's value.
            guard !isUploading else { return }
            memories.localEntriesURL = directory.appendingPathComponent("entries.json")
            memories.fileMappingURL = directory.appendingPathComponent("file-mapping.json")
            memories.vectorStoreId = vectorStoreId
            loadLocalData()
        }
    }

    func deactivate() {
        // Taken before the host and the key are gone.
        let upload = lock.withLock { () -> Upload? in
            defer {
                state.host = nil
                state.apiKey = nil
            }
            return claimUnsyncedEntries()
        }
        if let upload {
            Task { try? await self.send(upload) }
        }
    }

    var settingsView: AnyView? {
        AnyView(OpenAIVectorMemorySettingsView(plugin: self))
    }

    // MARK: - MemoryStoragePlugin

    func store(_ entries: [MemoryEntry]) async throws {
        let upload = lock.withLock { () -> Upload? in
            state.memories.entries.append(contentsOf: entries)
            state.memories.unsyncedIds.formUnion(entries.map(\.id))
            saveLocalData()
            return state.memories.unsyncedIds.count >= batchSize ? claimUnsyncedEntries() : nil
        }
        if let upload {
            try await send(upload)
        }
    }

    func search(_ query: MemoryQuery) async throws -> [MemorySearchResult] {
        let (apiKey, vectorStoreId) = lock.withLock { (state.apiKey, state.memories.vectorStoreId) }
        guard let key = apiKey, let storeId = vectorStoreId else { return [] }

        let url = URL(string: "https://api.openai.com/v1/vector_stores/\(storeId)/search")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("assistants=v2", forHTTPHeaderField: "OpenAI-Beta")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": query.text, "max_num_results": query.maxResults
        ])
        request.timeoutInterval = 15

        let (data, response) = try await PluginHTTPClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["data"] as? [[String: Any]] else {
            return fallbackLocalSearch(query)
        }

        let localEntries = lock.withLock { state.memories.entries }
        let contentIndex = Dictionary(localEntries.map { ($0.content, $0) }, uniquingKeysWith: { first, _ in first })

        return results.compactMap { result -> MemorySearchResult? in
            guard let score = result["score"] as? Double,
                  let content = result["content"] as? [[String: Any]],
                  let text = content.first?["text"] as? String else { return nil }
            let entry = contentIndex[text] ?? MemoryEntry(content: text, type: .fact, confidence: score)
            return MemorySearchResult(entry: entry, relevanceScore: score)
        }
        .filter { $0.entry.confidence >= query.minConfidence }
    }

    func delete(_ ids: [UUID]) async throws {
        for fileId in removeLocally(ids) {
            try? await deleteFile(fileId)
        }
    }

    /// Removes the memories from this Mac and returns their uploaded files.
    private func removeLocally(_ ids: [UUID]) -> [String] {
        lock.withLock {
            let fileIds = ids.compactMap { state.memories.fileMapping.removeValue(forKey: $0) }
            state.memories.unsyncedIds.subtract(ids)
            state.memories.entries.removeAll { ids.contains($0.id) }
            saveLocalData()
            return fileIds
        }
    }

    func update(_ entry: MemoryEntry) async throws {
        lock.withLock {
            guard let index = state.memories.entries.firstIndex(where: { $0.id == entry.id }) else { return }
            state.memories.entries[index] = entry
            saveLocalData()
        }
    }

    func listAll(offset: Int, limit: Int) async throws -> [MemoryEntry] {
        let sorted = getAllMemories()
        let start = min(offset, sorted.count)
        return Array(sorted[start..<min(start + limit, sorted.count)])
    }

    func deleteAll() async throws {
        let (storeId, host) = lock.withLock { () -> (String?, HostServices?) in
            let storeId = state.memories.vectorStoreId
            state.memories.entries.removeAll()
            state.memories.unsyncedIds.removeAll()
            state.memories.fileMapping.removeAll()
            state.memories.vectorStoreId = nil
            saveLocalData()
            return (storeId, state.host)
        }
        host?.setUserDefault(nil, forKey: "vectorStoreId")
        if let storeId { try? await deleteVectorStore(storeId) }
    }

    // MARK: - Upload

    /// Memories one upload took over, with what it needs once the plugin is deactivated.
    private struct Upload {
        let ids: Set<UUID>
        let apiKey: String
        let host: HostServices?
    }

    /// Takes the memories that are not uploaded yet, so no other upload sends them too.
    /// Call it with the lock held.
    private func claimUnsyncedEntries() -> Upload? {
        guard let apiKey = state.apiKey, !state.memories.unsyncedIds.isEmpty else { return nil }
        let ids = state.memories.unsyncedIds
        state.memories.unsyncedIds.removeAll()
        state.memories.runningUploads += 1
        return Upload(ids: ids, apiKey: apiKey, host: state.host)
    }

    private func send(_ upload: Upload) async throws {
        defer { lock.withLock { state.memories.runningUploads -= 1 } }
        do {
            let storeId = try await vectorStoreId(for: upload)
            // Memories deleted while the store was created are not uploaded.
            let entries = lock.withLock { state.memories.entries.filter { upload.ids.contains($0.id) } }
            guard !entries.isEmpty else { return }
            try await uploadAndAttach(entries: entries, apiKey: upload.apiKey, storeId: storeId)
        } catch {
            // The next upload sends them again.
            lock.withLock {
                state.memories.unsyncedIds.formUnion(state.memories.entries.map(\.id).filter(upload.ids.contains))
            }
            throw error
        }
    }

    // MARK: - Vector Store API

    /// The vector store in the user's account, created if there is none. Uploads that ask
    /// for it at the same time share one creation.
    private func vectorStoreId(for upload: Upload) async throws -> String {
        let creation = lock.withLock { () -> Task<String, Error> in
            if let storeId = state.memories.vectorStoreId { return Task { storeId } }
            if let running = state.memories.storeCreation { return running }
            let creation = Task {
                let result: Result<String, Error>
                do {
                    result = .success(try await self.createVectorStore(apiKey: upload.apiKey))
                } catch {
                    result = .failure(error)
                }
                self.lock.withLock {
                    self.state.memories.storeCreation = nil
                    if case .success(let storeId) = result { self.state.memories.vectorStoreId = storeId }
                }
                let storeId = try result.get()
                upload.host?.setUserDefault(storeId, forKey: "vectorStoreId")
                return storeId
            }
            state.memories.storeCreation = creation
            return creation
        }
        return try await creation.value
    }

    private func createVectorStore(apiKey: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/vector_stores")!)
        request.httpMethod = "POST"
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("assistants=v2", forHTTPHeaderField: "OpenAI-Beta")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["name": "TypeWhisper Memories"])
        request.timeoutInterval = 15

        // Sent once: a repeated request could leave a second store in the account.
        let (data, response) = try await PluginHTTPClient.dataSentOnce(for: request, resourceTimeout: nil)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let storeId = json["id"] as? String else { throw PluginError.storeCreationFailed }
        return storeId
    }

    private func uploadAndAttach(entries: [MemoryEntry], apiKey: String, storeId: String) async throws {
        let content = entries.map { "[\($0.type.rawValue)] \($0.content)" }.joined(separator: "\n\n")
        let fileId = try await uploadFile(content: content, apiKey: apiKey)
        try await attachFileToStore(fileId: fileId, storeId: storeId, apiKey: apiKey)
        lock.withLock {
            let present = Set(state.memories.entries.map(\.id))
            for entry in entries where present.contains(entry.id) { state.memories.fileMapping[entry.id] = fileId }
            saveLocalData()
        }
    }

    private func uploadFile(content: String, apiKey: String) async throws -> String {
        let boundary = UUID().uuidString
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/files")!)
        request.httpMethod = "POST"
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.addValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30

        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"purpose\"\r\n\r\nassistants\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"memories-\(UUID().uuidString.prefix(8)).txt\"\r\nContent-Type: text/plain\r\n\r\n".data(using: .utf8)!)
        body.append(content.data(using: .utf8)!)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        let (data, _) = try await PluginHTTPClient.data(for: request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fileId = json["id"] as? String else { throw PluginError.uploadFailed }
        return fileId
    }

    private func attachFileToStore(fileId: String, storeId: String, apiKey: String) async throws {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/vector_stores/\(storeId)/files")!)
        request.httpMethod = "POST"
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("assistants=v2", forHTTPHeaderField: "OpenAI-Beta")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["file_id": fileId])
        request.timeoutInterval = 15
        _ = try await PluginHTTPClient.data(for: request)
    }

    private func deleteFile(_ fileId: String) async throws {
        guard let key = lock.withLock({ state.apiKey }) else { return }
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/files/\(fileId)")!)
        request.httpMethod = "DELETE"
        request.addValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        _ = try? await PluginHTTPClient.data(for: request)
    }

    private func deleteVectorStore(_ storeId: String) async throws {
        guard let key = lock.withLock({ state.apiKey }) else { return }
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/vector_stores/\(storeId)")!)
        request.httpMethod = "DELETE"
        request.addValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.addValue("assistants=v2", forHTTPHeaderField: "OpenAI-Beta")
        request.timeoutInterval = 10
        _ = try? await PluginHTTPClient.data(for: request)
    }

    // MARK: - Fallback Local Search

    private func fallbackLocalSearch(_ query: MemoryQuery) -> [MemorySearchResult] {
        let queryTokens = Set(query.text.lowercased().split(separator: " ").map(String.init))
        return Array(lock.withLock { state.memories.entries }
            .filter { $0.confidence >= query.minConfidence }
            .compactMap { entry -> MemorySearchResult? in
                let content = entry.content.lowercased()
                guard queryTokens.contains(where: { content.contains($0) }) else { return nil }
                return MemorySearchResult(entry: entry, relevanceScore: 0.5 * entry.confidence)
            }
            .sorted { $0.relevanceScore > $1.relevanceScore }
            .prefix(query.maxResults))
    }

    // MARK: - Local Persistence

    /// Call it with the lock held.
    private func loadLocalData() {
        // Shared memories can still hold what was in files that are gone by now.
        state.memories.entries = []
        state.memories.fileMapping = [:]
        defer { state.memories.unsyncedIds.formIntersection(state.memories.entries.map(\.id)) }
        if let url = state.memories.localEntriesURL, let data = try? Data(contentsOf: url) {
            state.memories.entries = (try? JSONDecoder.memoryDecoder.decode([MemoryEntry].self, from: data)) ?? []
        }
        if let url = state.memories.fileMappingURL, let data = try? Data(contentsOf: url) {
            let raw = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
            state.memories.fileMapping = Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
        }
    }

    /// Call it with the lock held.
    private func saveLocalData() {
        if let url = state.memories.localEntriesURL, let data = try? JSONEncoder.memoryEncoder.encode(state.memories.entries) {
            try? data.write(to: url, options: .atomic)
        }
        if let url = state.memories.fileMappingURL {
            let raw = Dictionary(uniqueKeysWithValues: state.memories.fileMapping.map { ($0.key.uuidString, $0.value) })
            if let data = try? JSONEncoder().encode(raw) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - Settings View Accessors

    func setApiKey(_ key: String) {
        let host = lock.withLock { () -> HostServices? in
            state.apiKey = key.isEmpty ? nil : key
            return state.host
        }
        try? host?.storeSecret(key: "api-key", value: key)
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func getApiKey() -> String { lock.withLock { state.apiKey } ?? "" }
    fileprivate func getStoreId() -> String? { lock.withLock { state.memories.vectorStoreId } }
    fileprivate func getAllMemories() -> [MemoryEntry] {
        lock.withLock { state.memories.entries }.sorted { $0.createdAt > $1.createdAt }
    }

    fileprivate func deleteMemory(_ id: UUID) {
        let fileIds = removeLocally([id])
        Task {
            for fileId in fileIds { try? await deleteFile(fileId) }
        }
    }

    fileprivate func updateMemoryContent(_ id: UUID, newContent: String) {
        lock.withLock {
            guard let index = state.memories.entries.firstIndex(where: { $0.id == id }) else { return }
            state.memories.entries[index].content = newContent
            state.memories.entries[index].lastAccessedAt = Date()
            saveLocalData()
        }
    }

    fileprivate var statusText: String {
        if !isReady { return String(localized: "Not configured", bundle: openAIVectorMemoryLocalizationBundle) }
        return getStoreId() == nil
            ? String(localized: "API key saved. The vector store is created with the first upload.", bundle: openAIVectorMemoryLocalizationBundle)
            : String(localized: "Connected", bundle: openAIVectorMemoryLocalizationBundle)
    }

    fileprivate func clearAllSync() {
        Task { try? await deleteAll() }
    }

    private enum PluginError: Error { case uploadFailed, storeCreationFailed }
}

// MARK: - Settings View

private struct OpenAIVectorMemorySettingsView: View {
    let plugin: OpenAIVectorMemoryPlugin
    @State private var apiKey = ""
    @State private var memories: [MemoryEntry] = []
    @State private var isKeyVisible = false
    @State private var searchText = ""

    var filteredMemories: [MemoryEntry] {
        if searchText.isEmpty { return memories }
        return memories.filter { $0.content.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if isKeyVisible {
                    TextField("sk-...", text: $apiKey).textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("API Key", bundle: openAIVectorMemoryLocalizationBundle))
                } else {
                    SecureField("sk-...", text: $apiKey).textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("API Key", bundle: openAIVectorMemoryLocalizationBundle))
                }
                Button { isKeyVisible.toggle() } label: {
                    Image(systemName: isKeyVisible ? "eye.slash" : "eye")
                }.buttonStyle(.borderless)
                    .accessibilityLabel(isKeyVisible ? Text("Hide API key", bundle: openAIVectorMemoryLocalizationBundle) : Text("Show API key", bundle: openAIVectorMemoryLocalizationBundle))
                Button(String(localized: "Save", bundle: openAIVectorMemoryLocalizationBundle)) { plugin.setApiKey(apiKey) }
                    .accessibilityLabel(Text("Save API key", bundle: openAIVectorMemoryLocalizationBundle))
            }

            HStack {
                Image(systemName: plugin.isReady ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(plugin.isReady ? .green : .red).font(.caption)
                    .accessibilityHidden(true)
                Text(plugin.statusText).font(.caption)
                if let storeId = plugin.getStoreId() {
                    Text("(\(storeId.prefix(12))...)").font(.caption).foregroundStyle(.tertiary)
                }
                Spacer()
                Label("\(memories.count)", systemImage: "brain.filled.head.profile").font(.caption).foregroundStyle(.secondary)
                Button(role: .destructive) { plugin.clearAllSync(); memories = [] } label: {
                    Image(systemName: "trash").font(.caption)
                }.buttonStyle(.borderless).disabled(memories.isEmpty)
                    .accessibilityLabel(Text("Clear All", bundle: openAIVectorMemoryLocalizationBundle))
            }

            TextField(String(localized: "Search memories...", bundle: openAIVectorMemoryLocalizationBundle), text: $searchText).textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text("Search memories...", bundle: openAIVectorMemoryLocalizationBundle))

            if filteredMemories.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "No Memories", bundle: openAIVectorMemoryLocalizationBundle), systemImage: "brain")
                } description: {
                    Text(searchText.isEmpty
                         ? String(localized: "Memories will appear here after transcriptions are processed.", bundle: openAIVectorMemoryLocalizationBundle)
                         : String(localized: "No memories match your search.", bundle: openAIVectorMemoryLocalizationBundle))
                }.frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(filteredMemories) { memory in
                        MemoryRowView(
                            memory: memory,
                            onDelete: { plugin.deleteMemory(memory.id); memories = plugin.getAllMemories() },
                            onSave: { plugin.updateMemoryContent(memory.id, newContent: $0); memories = plugin.getAllMemories() }
                        )
                    }
                }.listStyle(.inset)
            }
        }
        .padding()
        .frame(minHeight: 400)
        .onAppear { apiKey = plugin.getApiKey(); memories = plugin.getAllMemories() }
    }
}
