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

    /// Posted after every round of deletions in the user's account.
    static let deletionRoundEnded = Notification.Name("OpenAIVectorMemoryPlugin.deletionRoundEnded")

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
        var pendingDeletionsURL: URL?
        var vectorStoreId: String?
        /// The running creation of the vector store. Uploads that need it meanwhile wait for it.
        var storeCreation: Task<String, Error>?
        var runningUploads = 0
        var entries: [MemoryEntry] = []
        var unsyncedIds: Set<UUID> = []
        /// The ones among them that were already waiting at the start. They go with the next
        /// upload, but do not cause one.
        var unsyncedIdsAtStart: Set<UUID> = []
        var fileMapping: [UUID: String] = [:]
        /// What still has to be deleted from the user's account. An entry goes only once
        /// OpenAI confirmed it, so what is left can be tried again.
        var pendingDeletions: [PendingDeletion] = []
        /// Whether OpenAI did not find the store when a file was attached. After a change to a
        /// key of another project, the files are spread over both projects.
        var hasUnattachedFiles = false
        /// The last started round of deletions. The next one waits for it.
        var deletionRound: Task<Void, Never>?
    }

    /// Uploaded files to delete, by the vector store they were uploaded for.
    private struct PendingDeletion: Codable {
        let storeId: String?
        var fileIds: Set<String>
        var deletesStore: Bool
        var mayMixProjects: Bool
        /// Set by Clear All until the emptied memories are saved as well.
        var clearsMemories: Bool
        /// The other memories in a file, by its ID. They are only searchable there until each
        /// of them is in a new file, so the old one stays that long.
        /// Nil in notes saved before there was this value.
        var memoriesToReplace: [String: Set<UUID>]?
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
    /// How often a new file is asked for until OpenAI finished processing it, at most 30 times.
    var processingPollInterval: Duration = .seconds(1)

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
        let hasUnattachedFiles = host.userDefault(forKey: "hasUnattachedFiles") as? Bool ?? false
        let forgetsStore = lock.withLock { () -> Bool in
            state.host = host
            state.apiKey = apiKey
            state.memories = memories
            // The shared state of an upload is newer than the files and the host's value.
            guard !isUploading else { return false }
            memories.localEntriesURL = directory.appendingPathComponent("entries.json")
            memories.fileMappingURL = directory.appendingPathComponent("file-mapping.json")
            memories.pendingDeletionsURL = directory.appendingPathComponent("pending-deletions.json")
            memories.vectorStoreId = vectorStoreId
            memories.hasUnattachedFiles = hasUnattachedFiles
            loadLocalData()
            // The app quit during Clear All, before the store ID was removed.
            guard memories.pendingDeletions.contains(where: { $0.deletesStore && $0.storeId == vectorStoreId }) else {
                return false
            }
            memories.vectorStoreId = nil
            memories.hasUnattachedFiles = false
            return true
        }
        if forgetsStore {
            host.setUserDefault(nil, forKey: "vectorStoreId")
            host.setUserDefault(nil, forKey: "hasUnattachedFiles")
        }
    }

    func deactivate() {
        // Taken before the host and the key are gone.
        let upload = lock.withLock { () -> Upload? in
            defer {
                state.host = nil
                state.apiKey = nil
            }
            let memories = state.memories
            return memories.unsyncedIds.isSubset(of: memories.unsyncedIdsAtStart) ? nil : claimUnsyncedEntries()
        }
        if let upload {
            Task { try? await self.sendAndDeleteReplaced(upload) }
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
            try await sendAndDeleteReplaced(upload)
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
        try await finish(try removeEntries(ids))
    }

    func update(_ entry: MemoryEntry) async throws {
        try await finish(try replaceEntry(entry))
    }

    /// The files a change made outdated, and the round that replaces them.
    private struct FileReplacement {
        let fileIds: Set<String>
        let round: Task<Void, Never>
    }

    private func removeEntries(_ ids: [UUID]) throws -> FileReplacement? {
        try changeEntries { memories in
            memories.entries.removeAll { ids.contains($0.id) }
            memories.unsyncedIds.subtract(ids)
            return ids
        }
    }

    private func replaceEntry(_ entry: MemoryEntry) throws -> FileReplacement? {
        try changeEntries { memories in
            guard let index = memories.entries.firstIndex(where: { $0.id == entry.id }) else { return [] }
            let old = memories.entries[index]
            memories.entries[index] = entry
            return Self.uploadedText(old) == Self.uploadedText(entry) ? [] : [entry.id]
        }
    }

    /// Changes the memories on this Mac. A file holds several memories, so the others in the
    /// files of the changed ones are uploaded again in a new file, and the old files deleted.
    /// Nothing changes if the old files cannot be noted for deletion.
    /// - Parameter change: Returns the memories whose uploaded text is outdated.
    private func changeEntries(_ change: (Memories) -> [UUID]) throws -> FileReplacement? {
        let (fileIds, upload) = try lock.withLock { () -> (Set<String>, Upload?) in
            let memories = state.memories
            let previous = (memories.entries, memories.unsyncedIds)
            let changed = change(memories)
            // The text can also be in a file that still waits for its replacement.
            var fileIds = Set(changed.compactMap { memories.fileMapping[$0] })
            for (fileId, ids) in memories.pendingDeletions.flatMap({ $0.memoriesToReplace ?? [:] }) where !ids.isDisjoint(with: changed) {
                fileIds.insert(fileId)
            }
            let affected = memories.fileMapping.filter { fileIds.contains($0.value) }
            let currentIds = Set(memories.entries.map(\.id))
            let remaining = Dictionary(grouping: affected.keys.filter(currentIds.contains)) { affected[$0]! }.mapValues(Set.init)
            do {
                if !fileIds.isEmpty {
                    try saveNoteForDeletion(fileIds, storeId: memories.vectorStoreId, memoriesToReplace: remaining)
                }
            } catch {
                (memories.entries, memories.unsyncedIds) = previous
                throw error
            }
            for id in affected.keys { memories.fileMapping[id] = nil }
            for ids in remaining.values { memories.unsyncedIds.formUnion(ids) }
            saveLocalData()
            return (fileIds, fileIds.contains(where: isWaitingForReplacement) ? claimUnsyncedEntries() : nil)
        }
        guard !fileIds.isEmpty else { return nil }
        return FileReplacement(fileIds: fileIds, round: startDeletions(after: upload))
    }

    private func finish(_ replacement: FileReplacement?) async throws {
        guard let replacement else { return }
        await replacement.round.value
        let isIncomplete = lock.withLock {
            state.memories.pendingDeletions.contains { !$0.fileIds.isDisjoint(with: replacement.fileIds) }
        }
        if isIncomplete { throw PluginError.deletionIncomplete }
    }

    func listAll(offset: Int, limit: Int) async throws -> [MemoryEntry] {
        let sorted = getAllMemories()
        let start = min(offset, sorted.count)
        return Array(sorted[start..<min(start + limit, sorted.count)])
    }

    func deleteAll() async throws {
        let host = try lock.withLock { () -> HostServices? in
            let storeId = state.memories.vectorStoreId
            try saveNoteForDeletion(
                Set(state.memories.fileMapping.values), storeId: storeId, deletesStore: storeId != nil, clearsMemories: true
            )
            state.memories.entries.removeAll()
            state.memories.unsyncedIds.removeAll()
            state.memories.fileMapping.removeAll()
            state.memories.vectorStoreId = nil
            state.memories.hasUnattachedFiles = false
            saveLocalData()
            return state.host
        }
        host?.setUserDefault(nil, forKey: "vectorStoreId")
        host?.setUserDefault(nil, forKey: "hasUnattachedFiles")
        await startDeletions().value
        if lock.withLock({ !state.memories.pendingDeletions.isEmpty }) { throw PluginError.deletionIncomplete }
    }

    // MARK: - Deletion in the user's account

    /// Notes and saves what to delete before its IDs are removed elsewhere. Without the saved
    /// note they would be lost with the next restart. Call it with the lock held.
    private func saveNoteForDeletion(
        _ fileIds: Set<String>, storeId: String?, deletesStore: Bool = false, clearsMemories: Bool = false,
        memoriesToReplace: [String: Set<UUID>] = [:]
    ) throws {
        let previous = state.memories.pendingDeletions
        noteForDeletion(
            fileIds, storeId: storeId, deletesStore: deletesStore, clearsMemories: clearsMemories, memoriesToReplace: memoriesToReplace
        )
        guard savePendingDeletions() else {
            state.memories.pendingDeletions = previous
            throw PluginError.deletionNotSaved
        }
    }

    /// Call it with the lock held, and save afterwards.
    private func noteForDeletion(
        _ fileIds: Set<String>, storeId: String?, deletesStore: Bool = false, isAttached: Bool = true, clearsMemories: Bool = false,
        memoriesToReplace: [String: Set<UUID>] = [:]
    ) {
        guard !fileIds.isEmpty || deletesStore else { return }
        let mayMixProjects = state.memories.hasUnattachedFiles || !isAttached
        if let index = state.memories.pendingDeletions.firstIndex(where: { $0.storeId == storeId }) {
            state.memories.pendingDeletions[index].fileIds.formUnion(fileIds)
            if deletesStore { state.memories.pendingDeletions[index].deletesStore = true }
            if mayMixProjects { state.memories.pendingDeletions[index].mayMixProjects = true }
            if clearsMemories { state.memories.pendingDeletions[index].clearsMemories = true }
            state.memories.pendingDeletions[index].memoriesToReplace = memoriesToReplace
                .merging(state.memories.pendingDeletions[index].memoriesToReplace ?? [:]) { $0.union($1) }
        } else {
            state.memories.pendingDeletions.append(PendingDeletion(
                storeId: storeId, fileIds: fileIds, deletesStore: deletesStore, mayMixProjects: mayMixProjects,
                clearsMemories: clearsMemories, memoriesToReplace: memoriesToReplace
            ))
        }
    }

    /// Whether a file noted for deletion still holds memories that are in no other file. The
    /// search would miss them without it. Call it with the lock held.
    private func isWaitingForReplacement(_ fileId: String) -> Bool {
        let memories = state.memories
        let ids = memories.pendingDeletions.reduce(into: Set<UUID>()) { $0.formUnion($1.memoriesToReplace?[fileId] ?? []) }
        return memories.entries.contains { ids.contains($0.id) && memories.fileMapping[$0.id] == nil }
    }

    /// Call it with the lock held.
    private func filesWaitingForReplacement() -> [String] {
        state.memories.pendingDeletions.flatMap { ($0.memoriesToReplace ?? [:]).keys }.filter(isWaitingForReplacement)
    }

    /// Starts deleting everything noted for deletion. An upload passes its own key, because
    /// the plugin can be turned off by then.
    /// - Parameter upload: Replaces files to delete. It goes first, so the search misses
    ///   nothing meanwhile. If it fails, they stay until another upload replaces them.
    @discardableResult
    private func startDeletions(apiKey: String? = nil, after upload: Upload? = nil) -> Task<Void, Never> {
        lock.withLock {
            let key = apiKey ?? state.apiKey
            let previous = state.memories.deletionRound
            let round = Task {
                await previous?.value
                if let upload { try? await self.send(upload) }
                if let key { await self.deletePending(apiKey: key) }
                NotificationCenter.default.post(name: Self.deletionRoundEnded, object: nil)
            }
            state.memories.deletionRound = round
            return round
        }
    }

    /// OpenAI also answers 404 for a file or store of another project, so after a change of
    /// the API key it does not prove that something is gone. It does if the key reaches the
    /// project, which a confirmed deletion or the files' store shows. That is why the store
    /// is deleted last.
    private func deletePending(apiKey: String) async {
        for pending in lock.withLock({ state.memories.pendingDeletions }) {
            var missing: Set<String> = []
            var hasFailures = false
            var reachesProject = false
            for fileId in pending.fileIds.sorted() {
                if lock.withLock({ isWaitingForReplacement(fileId) }) { continue }
                switch await requestDeletion("files/\(fileId)", apiKey: apiKey) {
                case .confirmed:
                    confirmDeletion([fileId], storeId: pending.storeId)
                    reachesProject = !pending.mayMixProjects
                case .notFound: missing.insert(fileId)
                case .failed: hasFailures = true
                case .unavailable: return
                }
            }
            if reachesProject { confirmDeletion(missing, storeId: pending.storeId) }
            guard let storeId = pending.storeId else { continue }

            if pending.deletesStore {
                guard !hasFailures else { continue }
                switch await requestDeletion("vector_stores/\(storeId)", apiKey: apiKey) {
                case .confirmed:
                    confirmDeletion(pending.mayMixProjects ? [] : missing, storeId: storeId, storeIsDeleted: true)
                case .notFound:
                    if reachesProject { confirmDeletion([], storeId: storeId, storeIsDeleted: true) }
                case .failed: continue
                case .unavailable: return
                }
            } else if !missing.isEmpty, !reachesProject, !pending.mayMixProjects,
                      await canReachStore(storeId, apiKey: apiKey) {
                confirmDeletion(missing, storeId: storeId)
            }
        }
    }

    private func confirmDeletion(_ fileIds: Set<String>, storeId: String?, storeIsDeleted: Bool = false) {
        lock.withLock {
            guard let index = state.memories.pendingDeletions.firstIndex(where: { $0.storeId == storeId }) else { return }
            state.memories.pendingDeletions[index].fileIds.subtract(fileIds)
            for fileId in fileIds { state.memories.pendingDeletions[index].memoriesToReplace?[fileId] = nil }
            if storeIsDeleted { state.memories.pendingDeletions[index].deletesStore = false }
            let pending = state.memories.pendingDeletions[index]
            if pending.fileIds.isEmpty, !pending.deletesStore { state.memories.pendingDeletions.remove(at: index) }
            saveLocalData()
        }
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
        state.memories.unsyncedIdsAtStart.removeAll()
        state.memories.runningUploads += 1
        return Upload(ids: ids, apiKey: apiKey, host: state.host)
    }

    /// For uploads outside a round of deletions. They can replace files that waited for it.
    private func sendAndDeleteReplaced(_ upload: Upload) async throws {
        let waiting = lock.withLock { filesWaitingForReplacement() }
        try await send(upload)
        if lock.withLock({ waiting.contains { !isWaitingForReplacement($0) } }) { startDeletions(apiKey: upload.apiKey) }
    }

    private func send(_ upload: Upload) async throws {
        defer { lock.withLock { state.memories.runningUploads -= 1 } }
        do {
            let storeId = try await vectorStoreId(for: upload)
            var isOutdated = false
            while true {
                // Memories deleted while the store was created are not uploaded.
                let entries = lock.withLock { state.memories.entries.filter { upload.ids.contains($0.id) } }
                guard !entries.isEmpty else { break }
                if try await uploadAndAttach(entries: entries, upload: upload, storeId: storeId) { break }
                isOutdated = true
            }
            if isOutdated { startDeletions(apiKey: upload.apiKey) }
        } catch {
            if lock.withLock({ !state.memories.pendingDeletions.isEmpty }) { startDeletions(apiKey: upload.apiKey) }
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

    private static func uploadedText(_ entry: MemoryEntry) -> String { "[\(entry.type.rawValue)] \(entry.content)" }

    /// Returns false if a memory was changed or deleted during the upload. The file is then
    /// noted for deletion and the memories have to be uploaded again.
    private func uploadAndAttach(entries: [MemoryEntry], upload: Upload, storeId: String) async throws -> Bool {
        let apiKey = upload.apiKey
        let content = entries.map(Self.uploadedText).joined(separator: "\n\n")
        let fileId = try await uploadFile(content: content, apiKey: apiKey)
        do {
            if try await !attachFileToStore(fileId: fileId, storeId: storeId, apiKey: apiKey) {
                lock.withLock { state.memories.hasUnattachedFiles = true }
                upload.host?.setUserDefault(true, forKey: "hasUnattachedFiles")
            }
        } catch {
            // The next upload sends these memories in a new file.
            lock.withLock {
                noteForDeletion([fileId], storeId: storeId, isAttached: false)
                saveLocalData()
            }
            throw error
        }
        return lock.withLock {
            let ids = Set(entries.map(\.id))
            let current = state.memories.entries.filter { ids.contains($0.id) }
            let isCurrent = current.map(Self.uploadedText) == entries.map(Self.uploadedText)
            if isCurrent {
                for id in ids { state.memories.fileMapping[id] = fileId }
            } else {
                noteForDeletion([fileId], storeId: storeId)
            }
            saveLocalData()
            return isCurrent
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

    /// Returns false if the key does not reach the store. Another attempt would not help then,
    /// so it is no error. Otherwise each new memory would upload everything again.
    /// OpenAI processes the file afterwards. Only then it can be searched, so this waits for it.
    private func attachFileToStore(fileId: String, storeId: String, apiKey: String) async throws -> Bool {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/vector_stores/\(storeId)/files")!)
        request.httpMethod = "POST"
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("assistants=v2", forHTTPHeaderField: "OpenAI-Beta")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["file_id": fileId])
        request.timeoutInterval = 15
        var (data, response) = try await PluginHTTPClient.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return false }
        for poll in 0...30 {
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
            if json["status"] as? String == "completed" { return true }
            guard json["status"] as? String == "in_progress", poll < 30 else { break }
            try await Task.sleep(for: processingPollInterval)
            (data, response) = try await PluginHTTPClient.data(
                for: self.request("GET", "vector_stores/\(storeId)/files/\(fileId)", apiKey: apiKey)
            )
        }
        throw PluginError.uploadFailed
    }

    private enum DeletionResult {
        case confirmed, notFound, failed
        /// Offline, rate limited or refused: the other requests would fail as well.
        case unavailable
    }

    private func requestDeletion(_ path: String, apiKey: String) async -> DeletionResult {
        guard let (data, response) = try? await PluginHTTPClient.data(for: request("DELETE", path, apiKey: apiKey)) else {
            return .unavailable
        }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return json?["deleted"] as? Bool == true ? .confirmed : .failed
        case 404: return .notFound
        case 401, 403, 429: return .unavailable
        default: return .failed
        }
    }

    private func canReachStore(_ storeId: String, apiKey: String) async -> Bool {
        let result = try? await PluginHTTPClient.data(for: request("GET", "vector_stores/\(storeId)", apiKey: apiKey))
        return (result?.1 as? HTTPURLResponse)?.statusCode == 200
    }

    private func request(_ method: String, _ path: String, apiKey: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/\(path)")!)
        request.httpMethod = method
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if path.hasPrefix("vector_stores") { request.addValue("assistants=v2", forHTTPHeaderField: "OpenAI-Beta") }
        request.timeoutInterval = 10
        return request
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
        state.memories.pendingDeletions = []
        if let url = state.memories.pendingDeletionsURL, let data = try? Data(contentsOf: url) {
            state.memories.pendingDeletions = (try? JSONDecoder().decode([PendingDeletion].self, from: data)) ?? []
        }
        defer {
            let memories = state.memories
            let waiting = Set(memories.entries.map(\.id)).subtracting(memories.fileMapping.keys)
            memories.unsyncedIdsAtStart.formUnion(waiting.subtracting(memories.unsyncedIds))
            memories.unsyncedIds = waiting
        }
        // The app quit during Clear All, before the emptied memories were saved.
        guard !state.memories.pendingDeletions.contains(where: \.clearsMemories) else {
            saveLocalData()
            return
        }
        if let url = state.memories.localEntriesURL, let data = try? Data(contentsOf: url) {
            state.memories.entries = (try? JSONDecoder.memoryDecoder.decode([MemoryEntry].self, from: data)) ?? []
        }
        if let url = state.memories.fileMappingURL, let data = try? Data(contentsOf: url) {
            let raw = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
            // The app can quit after it noted a file for deletion and before it saved this mapping.
            let pendingIds = state.memories.pendingDeletions.reduce(into: Set()) { $0.formUnion($1.fileIds) }
            state.memories.fileMapping = Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
                .filter { !pendingIds.contains($0.value) }
        }
    }

    /// Returns false if pending deletions could not be saved. Call it with the lock held.
    @discardableResult
    private func savePendingDeletions() -> Bool {
        guard let url = state.memories.pendingDeletionsURL else { return true }
        guard !state.memories.pendingDeletions.isEmpty else {
            do {
                try FileManager.default.removeItem(at: url)
                return true
            } catch {
                return (error as? CocoaError)?.code == .fileNoSuchFile
            }
        }
        do {
            try JSONEncoder().encode(state.memories.pendingDeletions).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Call it with the lock held.
    private func saveLocalData() {
        savePendingDeletions()
        if let url = state.memories.localEntriesURL, let data = try? JSONEncoder.memoryEncoder.encode(state.memories.entries) {
            let isSaved = (try? data.write(to: url, options: .atomic)) != nil
            if isSaved, state.memories.pendingDeletions.contains(where: \.clearsMemories) {
                for index in state.memories.pendingDeletions.indices { state.memories.pendingDeletions[index].clearsMemories = false }
                savePendingDeletions()
            }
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

    /// Removes the memory at once. The returned task ends when its file is replaced.
    fileprivate func deleteMemory(_ id: UUID) throws -> Task<Void, Never>? {
        try removeEntries([id])?.round
    }

    /// Whether something is still to be deleted once the running deletions are over.
    func hasUnconfirmedDeletions() async -> Bool {
        await lock.withLock { state.memories.deletionRound }?.value
        return lock.withLock { !state.memories.pendingDeletions.isEmpty }
    }

    func retryDeletions() async {
        let upload = lock.withLock { filesWaitingForReplacement().isEmpty ? nil : claimUnsyncedEntries() }
        await startDeletions(after: upload).value
    }

    /// Forgets what could not be deleted. The user looks after it in the OpenAI account.
    func discardPendingDeletions() throws {
        try lock.withLock {
            let previous = state.memories.pendingDeletions
            state.memories.pendingDeletions = []
            guard savePendingDeletions() else {
                state.memories.pendingDeletions = previous
                throw PluginError.deletionNotSaved
            }
        }
    }

    fileprivate func updateMemoryContent(_ id: UUID, newContent: String) throws -> Task<Void, Never>? {
        guard var entry = lock.withLock({ state.memories.entries.first { $0.id == id } }) else { return nil }
        entry.content = newContent
        entry.lastAccessedAt = Date()
        return try replaceEntry(entry)?.round
    }

    fileprivate var statusText: String {
        if !isReady { return String(localized: "Not configured", bundle: openAIVectorMemoryLocalizationBundle) }
        return getStoreId() == nil
            ? String(localized: "API key saved. The vector store is created with the first upload.", bundle: openAIVectorMemoryLocalizationBundle)
            : String(localized: "Connected", bundle: openAIVectorMemoryLocalizationBundle)
    }

    fileprivate enum PluginError: Error { case uploadFailed, storeCreationFailed, deletionIncomplete, deletionNotSaved }
}

// MARK: - Settings View

private struct OpenAIVectorMemorySettingsView: View {
    let plugin: OpenAIVectorMemoryPlugin
    @State private var apiKey = ""
    @State private var memories: [MemoryEntry] = []
    @State private var isKeyVisible = false
    @State private var searchText = ""
    @State private var hasUnconfirmedDeletions = false
    @State private var couldNotSave = false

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
                Button(role: .destructive) {
                    memories = []
                    couldNotSave = false
                    Task {
                        do {
                            try await plugin.deleteAll()
                        } catch OpenAIVectorMemoryPlugin.PluginError.deletionNotSaved {
                            couldNotSave = true
                        } catch {
                            // The notice about unconfirmed deletions covers it.
                        }
                        memories = plugin.getAllMemories()
                        await refreshDeletionState()
                    }
                } label: {
                    Image(systemName: "trash").font(.caption)
                }.buttonStyle(.borderless).disabled(memories.isEmpty)
                    .accessibilityLabel(Text("Clear All", bundle: openAIVectorMemoryLocalizationBundle))
            }

            if couldNotSave {
                Label(String(localized: "The change could not be saved on this Mac, so nothing was changed or deleted.", bundle: openAIVectorMemoryLocalizationBundle), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }

            if hasUnconfirmedDeletions {
                HStack {
                    Label(String(localized: "Some uploaded data could not be confirmed as deleted from your OpenAI account. If you dismiss this, check Storage in your OpenAI account yourself.", bundle: openAIVectorMemoryLocalizationBundle), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button(String(localized: "Try Again", bundle: openAIVectorMemoryLocalizationBundle)) {
                        hasUnconfirmedDeletions = false
                        Task {
                            await plugin.retryDeletions()
                            await refreshDeletionState()
                        }
                    }.controlSize(.small)
                    Button(String(localized: "Dismiss", bundle: openAIVectorMemoryLocalizationBundle)) {
                        couldNotSave = (try? plugin.discardPendingDeletions()) == nil
                        hasUnconfirmedDeletions = couldNotSave
                    }.buttonStyle(.borderless).controlSize(.small)
                }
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
                            onDelete: {
                                showChange { try plugin.deleteMemory(memory.id) }
                            },
                            onSave: { content in showChange { try plugin.updateMemoryContent(memory.id, newContent: content) } }
                        )
                    }
                }.listStyle(.inset)
            }
        }
        .padding()
        .frame(minHeight: 400)
        .onAppear { apiKey = plugin.getApiKey(); memories = plugin.getAllMemories() }
        .task { await refreshDeletionState() }
        // An upload that ends later can leave files to delete as well.
        .onReceive(
            NotificationCenter.default.publisher(for: OpenAIVectorMemoryPlugin.deletionRoundEnded)
                .receive(on: DispatchQueue.main)
        ) { _ in
            Task { await refreshDeletionState() }
        }
    }

    private func showChange(_ change: () throws -> Task<Void, Never>?) {
        var replacement: Task<Void, Never>?
        couldNotSave = false
        do { replacement = try change() } catch { couldNotSave = true }
        memories = plugin.getAllMemories()
        Task { [replacement] in
            await replacement?.value
            await refreshDeletionState()
        }
    }

    private func refreshDeletionState() async {
        hasUnconfirmedDeletions = await plugin.hasUnconfirmedDeletions()
    }
}
