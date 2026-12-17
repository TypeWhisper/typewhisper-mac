import Foundation
import SwiftUI
import TypeWhisperPluginSDK
import os

// MARK: - Plugin Entry Point

@objc(ObsidianPlugin)
final class ObsidianPlugin: NSObject, ActionPlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.obsidian"
    static let pluginName = "Obsidian"
    private static let historySyncActionID = "com.typewhisper.history.transcription-updated"
    private static let liveSyncEntryRetention: TimeInterval = 30 * 24 * 60 * 60
    private static let liveSyncEntryLimit = 500
    private static let recorderNoteLimit = 500

    var actionName: String { String(localized: "Save to Obsidian", bundle: pluginModuleBundle) }
    var actionId: String { "obsidian-save-note" }
    var actionIcon: String { "doc.text" }

    fileprivate var host: HostServices?
    private var subscriptionId: UUID?

    // Settings (cached from UserDefaults)
    fileprivate var _vaultPath: String = ""
    #if APPSTORE
    /// Security-scoped URL resolved from the vault bookmark. The sandbox only
    /// grants access to folders the user picked, so the path alone is not enough.
    fileprivate var _vaultURL: URL?
    #endif
    fileprivate var _subfolder: String = "TypeWhisper"
    fileprivate var _filenameTemplate: String = "{{DATE}} {{TIME}} {{APP}}"
    fileprivate var _noteTemplate: String = "{{TRANSCRIPT}}"
    fileprivate var _dailyNoteEnabled: Bool = false
    fileprivate var _dailyNoteFormat: String = "{{DATE}}"
    fileprivate var _dailyNoteAppendTemplate: String = "## {{TIME}}\n\n{{TEXT}}"
    fileprivate var _frontmatterEnabled: Bool = true
    fileprivate var _frontmatterTags: [String] = ["typewhisper"]
    fileprivate var _autoExportEnabled: Bool = false
    /// Auto-export of dictations; on by default, as before recordings could be exported.
    fileprivate var _exportDictations: Bool = true
    /// Auto-export of Recorder transcripts, off by default.
    fileprivate var _exportRecordings: Bool = false
    /// File name of new notes of Recorder transcripts; empty names them like the audio file.
    fileprivate var _recordingFilenameTemplate: String = ""
    fileprivate var _liveSyncEnabled: Bool = true
    private let liveSyncEntries = OSAllocatedUnfairLock(initialState: [String: LiveSyncEntry]())
    /// Note of each exported recording, by recording ID, so a retranscription updates it.
    private let recorderNotes = OSAllocatedUnfairLock(initialState: [String: RecorderNoteEntry]())

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        loadSettings()
        updateAutoExportSubscription()
    }

    func deactivate() {
        if let id = subscriptionId {
            host?.eventBus.unsubscribe(id: id)
            subscriptionId = nil
        }
        host = nil
    }

    var isConfigured: Bool {
        #if APPSTORE
        _vaultURL != nil
        #else
        !_vaultPath.isEmpty
        #endif
    }

    // MARK: - Settings Persistence

    fileprivate func loadSettings() {
        _vaultPath = host?.userDefault(forKey: "vaultPath") as? String ?? ""
        _subfolder = host?.userDefault(forKey: "subfolder") as? String ?? "TypeWhisper"
        _filenameTemplate = host?.userDefault(forKey: "filenameTemplate") as? String ?? "{{DATE}} {{TIME}} {{APP}}"
        _noteTemplate = host?.userDefault(forKey: "noteTemplate") as? String ?? "{{TRANSCRIPT}}"
        _dailyNoteEnabled = host?.userDefault(forKey: "dailyNoteEnabled") as? Bool ?? false
        _dailyNoteFormat = host?.userDefault(forKey: "dailyNoteFormat") as? String ?? "{{DATE}}"
        _dailyNoteAppendTemplate = host?.userDefault(forKey: "dailyNoteAppendTemplate") as? String ?? DailyNoteAppendPreset.timestamp.template
        _frontmatterEnabled = host?.userDefault(forKey: "frontmatterEnabled") as? Bool ?? true
        _frontmatterTags = host?.userDefault(forKey: "frontmatterTags") as? [String] ?? ["typewhisper"]
        _autoExportEnabled = host?.userDefault(forKey: "autoExportEnabled") as? Bool ?? false
        _exportDictations = host?.userDefault(forKey: "exportDictations") as? Bool ?? true
        _exportRecordings = host?.userDefault(forKey: "exportRecordings") as? Bool ?? false
        _recordingFilenameTemplate = host?.userDefault(forKey: "recordingFilenameTemplate") as? String ?? ""
        if let data = host?.userDefault(forKey: "recorderNotes") as? Data,
           let notes = try? JSONDecoder().decode([String: RecorderNoteEntry].self, from: data) {
            recorderNotes.withLock { $0 = notes }
        }
        _liveSyncEnabled = host?.userDefault(forKey: "liveSyncEnabled") as? Bool ?? true
        let storedEntries: [String: LiveSyncEntry]
        if let data = host?.userDefault(forKey: "liveSyncEntries") as? Data,
           let entries = try? JSONDecoder().decode([String: LiveSyncEntry].self, from: data) {
            storedEntries = entries
        } else {
            storedEntries = [:]
        }
        liveSyncEntries.withLock { entries in
            entries = storedEntries
            persistLiveSyncEntries(&entries)
        }

        #if APPSTORE
        resolveVaultBookmark()
        #else
        // Auto-detect vault if none set
        if _vaultPath.isEmpty {
            if let vaults = Self.detectVaults(), let first = vaults.first {
                _vaultPath = first.path
                host?.setUserDefault(_vaultPath, forKey: "vaultPath")
            }
        }
        #endif
    }

    fileprivate func saveSetting(_ value: Any, forKey key: String) {
        host?.setUserDefault(value, forKey: key)
    }

    fileprivate func updateAutoExportSubscription() {
        // Remove existing subscription
        if let id = subscriptionId {
            host?.eventBus.unsubscribe(id: id)
            subscriptionId = nil
        }

        guard _autoExportEnabled || _liveSyncEnabled else { return }

        subscriptionId = host?.eventBus.subscribe { [weak self] event in
            switch event {
            case .transcriptionCompleted(let payload):
                if self?._autoExportEnabled == true, self?._exportDictations == true {
                    await self?.autoExport(payload: payload)
                } else if self?._liveSyncEnabled == true {
                    await self?.adoptMatchingActionExport(payload: payload)
                }
            case .recorderTranscriptReady(let payload):
                guard self?._autoExportEnabled == true, self?._exportRecordings == true else { return }
                await self?.exportRecording(payload: payload)
            case .recorderTranscriptUpdated(let payload):
                // Changed speakers or a changed meeting replace the note exported before; no note is added.
                guard self?._liveSyncEnabled == true else { return }
                await self?.exportRecording(payload: payload, createsNote: false)
            case .actionCompleted(let payload) where payload.actionId == Self.historySyncActionID:
                guard self?._liveSyncEnabled == true else { return }
                await self?.liveSync(payload: payload)
            default:
                break
            }
        }
    }

    // MARK: - Vault Detection

    struct VaultInfo: Identifiable {
        let id: String
        let path: String
        let name: String
        let timestamp: Int
    }

    #if !APPSTORE
    static func detectVaults() -> [VaultInfo]? {
        let obsidianConfigPath = NSHomeDirectory() + "/Library/Application Support/obsidian/obsidian.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: obsidianConfigPath)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vaults = json["vaults"] as? [String: [String: Any]] else {
            return nil
        }

        var result: [VaultInfo] = []
        for (hash, info) in vaults {
            guard let path = info["path"] as? String else { continue }
            let name = (path as NSString).lastPathComponent
            let ts = info["ts"] as? Int ?? 0
            result.append(VaultInfo(id: hash, path: path, name: name, timestamp: ts))
        }
        return result.sorted { $0.timestamp > $1.timestamp }
    }
    #endif

    #if APPSTORE
    // MARK: - Vault Access

    /// Stores the folder picked in the open panel as an app-scoped
    /// security-scoped bookmark so the vault stays writable across launches.
    fileprivate func selectVault(at url: URL) throws {
        let bookmark = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        _vaultURL = url
        _vaultPath = url.path
        saveSetting(bookmark, forKey: "vaultBookmark")
        saveSetting(url.path, forKey: "vaultPath")
    }

    private func resolveVaultBookmark() {
        _vaultURL = nil
        guard let bookmark = host?.userDefault(forKey: "vaultBookmark") as? Data else { return }

        var isStale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            print("[ObsidianPlugin] Failed to resolve the vault bookmark: \(error)")
            return
        }

        if isStale {
            // The vault was moved or renamed. Recreate the bookmark while the
            // resolved URL is still accessible.
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let refreshed = try url.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                saveSetting(refreshed, forKey: "vaultBookmark")
            } catch {
                print("[ObsidianPlugin] Failed to refresh the stale vault bookmark: \(error)")
                return
            }
        }

        _vaultURL = url
        if _vaultPath != url.path {
            _vaultPath = url.path
            saveSetting(url.path, forKey: "vaultPath")
        }
    }
    #endif

    /// Opens the security scope of the vault bookmark in the App Store edition.
    /// Call the returned closure when the file access is done.
    private func beginVaultAccess() -> () -> Void {
        #if APPSTORE
        guard let vaultURL = _vaultURL, vaultURL.startAccessingSecurityScopedResource() else {
            return {}
        }
        return { vaultURL.stopAccessingSecurityScopedResource() }
        #else
        return {}
        #endif
    }

    // MARK: - File Writing

    private struct HistorySyncPayload: Codable, Sendable {
        let id: UUID
        let rawText: String
        let finalText: String
        let language: String?
        let engineUsed: String
        let modelUsed: String?
        let durationSeconds: Double
        let appName: String?
        let bundleIdentifier: String?
        let url: String?
        let pipelineSteps: [String]
    }

    private struct NoteContext: Codable, Sendable {
        let timestamp: Date
        let rawText: String
        let finalText: String
        let appName: String?
        let bundleIdentifier: String?
        let url: String?
        let language: String?
        let engineUsed: String?
        let modelUsed: String?
        let durationSeconds: Double?
        let pipelineSteps: [String]
        /// A Recorder recording and its word timestamps, for tools that cut the audio by
        /// the transcript.
        var audioFilePath: String?
        var timestampsFilePath: String?
        /// The speakers of a Recorder transcript and who said what, from speaker detection.
        var speakers: [String]?
        var speakerTranscript: String?

        init(input: String, actionContext: ActionContext) {
            timestamp = Date()
            rawText = actionContext.originalText.isEmpty ? input : actionContext.originalText
            finalText = input
            appName = actionContext.appName
            bundleIdentifier = actionContext.bundleIdentifier
            url = actionContext.url
            language = actionContext.language
            engineUsed = nil
            modelUsed = nil
            durationSeconds = nil
            pipelineSteps = []
        }

        init(_ payload: TranscriptionCompletedPayload) {
            timestamp = payload.timestamp
            rawText = payload.rawText
            finalText = payload.finalText
            appName = payload.appName
            bundleIdentifier = payload.bundleIdentifier
            url = payload.url
            language = payload.language
            engineUsed = payload.engineUsed
            modelUsed = payload.modelUsed
            durationSeconds = payload.durationSeconds
            pipelineSteps = []
        }

        init(recording payload: RecorderTranscriptReadyPayload, speakers: RecordingSpeakers?) {
            // When it was recorded, so a later retranscription keeps the note's date.
            timestamp = payload.recordedAt ?? payload.completedAt
            rawText = payload.text
            finalText = payload.text
            appName = "Recorder"
            bundleIdentifier = nil
            url = nil
            language = nil
            engineUsed = nil
            modelUsed = nil
            durationSeconds = payload.durationSeconds
            pipelineSteps = []
            audioFilePath = payload.audioFilePath
            timestampsFilePath = ObsidianPlugin.timestampsFilePath(forAudio: payload.audioFilePath)
            self.speakers = speakers?.names
            speakerTranscript = speakers?.transcript
        }

        init(_ payload: HistorySyncPayload, timestamp: Date) {
            self.timestamp = timestamp
            rawText = payload.rawText
            finalText = payload.finalText
            appName = payload.appName
            bundleIdentifier = payload.bundleIdentifier
            url = payload.url
            language = payload.language
            engineUsed = payload.engineUsed
            modelUsed = payload.modelUsed
            durationSeconds = payload.durationSeconds
            pipelineSteps = payload.pipelineSteps
        }
    }

    private struct LiveSyncEntry: Codable, Sendable {
        let path: String
        let context: NoteContext
        let awaitingCompletion: Bool
    }

    private struct RecorderNoteEntry: Codable, Sendable {
        let path: String
        let completedAt: Date
        /// Title of the meeting the note was named for, empty without one; nil for a note
        /// saved before the plugin kept it, which is not renamed until the meeting is known.
        var meetingTitle: String?
    }

    private struct WrittenNote {
        let name: String
        let path: String
    }

    private func resolveTemplate(
        _ template: String,
        context: NoteContext,
        timeFormat: String = "HH-mm-ss",
        additionalValues: [String: String] = [:]
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let timeFormatter = DateFormatter()
        timeFormatter.calendar = Calendar(identifier: .gregorian)
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = timeFormat

        let duration = context.durationSeconds.map {
            String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), $0)
        } ?? ""
        let values: [String: String] = additionalValues.merging([
            "APP": context.appName ?? "Unknown",
            "BUNDLE_ID": context.bundleIdentifier ?? "",
            "DATE": dateFormatter.string(from: context.timestamp),
            "DURATION": duration,
            "ENGINE": context.engineUsed ?? "",
            "LANG": context.language ?? "unknown",
            "LANGUAGE": context.language ?? "unknown",
            "MODEL": context.modelUsed ?? "",
            "PROCESSING": context.pipelineSteps.joined(separator: ", "),
            "RAW_TRANSCRIPT": context.rawText,
            "SPEAKERS": (context.speakers ?? []).joined(separator: ", "),
            "TEXT": context.speakerTranscript ?? context.finalText,
            "TIME": timeFormatter.string(from: context.timestamp),
            "TRANSCRIPT": context.speakerTranscript ?? context.finalText,
            "URL": context.url ?? "",
            "WORDS": String(context.finalText.split(whereSeparator: { $0.isWhitespace }).count),
        ]) { _, builtIn in builtIn }
        // One pass over the template, so a value that contains a placeholder, such as a
        // meeting called "Review {{title}}", stays as it is. `{{DATE}}` and `{{date}}` work;
        // other spellings stay as they are.
        let placeholder = try! Regex(#"\{\{([A-Za-z_]+)\}\}"#)
        return template.replacing(placeholder) { match in
            let whole = String(template[match.range])
            guard let name = match.output[1].substring.map(String.init),
                  name == name.uppercased() || name == name.lowercased(),
                  let value = values[name.uppercased()] else { return whole }
            return value
        }
    }

    private func resolveDailyNoteAppendTemplate(_ template: String, context: NoteContext) -> String {
        resolveTemplate(template, context: context, timeFormat: "HH:mm")
    }

    private func sanitizeFilename(_ name: String) -> String {
        let illegal = CharacterSet(charactersIn: "/:\\*?\"<>|[]")
            .union(.controlCharacters)
        return name
            .components(separatedBy: illegal)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func buildFrontmatter(context: NoteContext, includeAppMetadata: Bool = true) -> String {
        var lines = ["---"]
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        lines.append("date: \(formatter.string(from: context.timestamp))")
        lines += recordingFrontmatterLines(audioFilePath: context.audioFilePath, timestampsFilePath: context.timestampsFilePath)
        if includeAppMetadata, let app = context.appName { lines.append("app: \(yamlScalar(app))") }
        if includeAppMetadata, let bid = context.bundleIdentifier { lines.append("bundleId: \(yamlScalar(bid))") }
        if includeAppMetadata, let url = context.url { lines.append("url: \(yamlScalar(url))") }
        if let language = context.language { lines.append("language: \(yamlScalar(language))") }
        if let engine = context.engineUsed { lines.append("engine: \(yamlScalar(engine))") }
        if let model = context.modelUsed { lines.append("model: \(yamlScalar(model))") }
        if let duration = context.durationSeconds {
            lines.append("duration: \(String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), duration))")
        }
        lines.append("words: \(context.finalText.split(whereSeparator: { $0.isWhitespace }).count)")
        lines += speakerFrontmatterLines(context.speakers ?? [])
        if !context.pipelineSteps.isEmpty {
            lines.append("processing:")
            for step in context.pipelineSteps {
                lines.append("  - \(yamlScalar(step))")
            }
        }
        if !_frontmatterTags.isEmpty {
            lines.append("tags:")
            for tag in _frontmatterTags {
                lines.append("  - \(yamlScalar(tag))")
            }
        }
        lines.append("---")
        return lines.joined(separator: "\n")
    }

    private func yamlScalar(_ value: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let encoded = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return encoded
    }

    private func renderNote(context: NoteContext) -> String {
        var content = ""
        if _frontmatterEnabled {
            content += buildFrontmatter(context: context)
            content += "\n\n"
        }
        let template = _noteTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "{{TRANSCRIPT}}"
            : _noteTemplate
        content += resolveTemplate(template, context: context)
        return content
    }

    private func writeNote(context: NoteContext) throws -> WrittenNote {
        guard !_vaultPath.isEmpty else {
            throw NSError(
                domain: "ObsidianPlugin",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "No vault configured", bundle: pluginModuleBundle)]
            )
        }

        let fm = FileManager.default
        let subfolder = _subfolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderPath: String
        if subfolder.isEmpty {
            folderPath = _vaultPath
        } else {
            folderPath = (_vaultPath as NSString).appendingPathComponent(subfolder)
        }

        try fm.createDirectory(atPath: folderPath, withIntermediateDirectories: true)

        if _dailyNoteEnabled {
            return try writeDailyNote(context: context, folderPath: folderPath)
        } else {
            return try writeNewNote(context: context, folderPath: folderPath)
        }
    }

    private func writeNewNote(context: NoteContext, folderPath: String) throws -> WrittenNote {
        let resolvedName = resolveTemplate(_filenameTemplate, context: context)
        let sanitized = sanitizeFilename(resolvedName)
        let filename = sanitized.isEmpty ? "Note" : sanitized
        let filePath = (folderPath as NSString).appendingPathComponent("\(filename).md")

        // Handle duplicate filenames
        let finalPath = uniquePath(for: filePath)
        try renderNote(context: context).write(toFile: finalPath, atomically: true, encoding: .utf8)

        let name = ((finalPath as NSString).lastPathComponent as NSString).deletingPathExtension
        return WrittenNote(name: name, path: finalPath)
    }

    private func writeDailyNote(context: NoteContext, folderPath: String) throws -> WrittenNote {
        let resolvedName = resolveTemplate(_dailyNoteFormat, context: context)
        let sanitized = sanitizeFilename(resolvedName)
        let filename = sanitized.isEmpty ? "Daily" : sanitized
        let filePath = (folderPath as NSString).appendingPathComponent("\(filename).md")

        let fm = FileManager.default
        let appendContent = resolveDailyNoteAppendTemplate(
            _dailyNoteAppendTemplate,
            context: context
        )

        if fm.fileExists(atPath: filePath) {
            // Append to existing daily note
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: filePath))
            handle.seekToEndOfFile()
            let separator: String
            if _dailyNoteAppendTemplate == DailyNoteAppendPreset.timestamp.template {
                // Preserve the legacy timestamp-section layout for existing daily notes.
                separator = "\n\n---\n\n\(appendContent)"
            } else if _dailyNoteAppendTemplate == DailyNoteAppendPreset.bullet.template {
                separator = "\n\(appendContent)"
            } else {
                separator = "\n\n\(appendContent)"
            }
            if let data = separator.data(using: .utf8) {
                handle.write(data)
            }
            handle.closeFile()
        } else {
            // Create new daily note
            var content = ""
            if _frontmatterEnabled {
                let includeAppMeta = _dailyNoteFormat.contains("{{APP}}")
                content += buildFrontmatter(context: context, includeAppMetadata: includeAppMeta)
                content += "\n\n"
            }
            content += appendContent
            try content.write(toFile: filePath, atomically: true, encoding: .utf8)
        }

        return WrittenNote(name: filename, path: filePath)
    }

    private func liveSyncKey(for timestamp: Date) -> String {
        String(timestamp.timeIntervalSinceReferenceDate.bitPattern, radix: 16)
    }

    @discardableResult
    private func pruneLiveSyncEntries(_ entries: inout [String: LiveSyncEntry], now: Date = Date()) -> Bool {
        let originalCount = entries.count
        let cutoff = now.addingTimeInterval(-Self.liveSyncEntryRetention)
        entries = entries.filter { $0.value.context.timestamp >= cutoff }

        if entries.count > Self.liveSyncEntryLimit {
            entries = Dictionary(
                uniqueKeysWithValues: entries
                    .sorted { lhs, rhs in
                        if lhs.value.context.timestamp == rhs.value.context.timestamp {
                            return lhs.key < rhs.key
                        }
                        return lhs.value.context.timestamp > rhs.value.context.timestamp
                    }
                    .prefix(Self.liveSyncEntryLimit)
                    .map { ($0.key, $0.value) }
            )
        }
        return entries.count != originalCount
    }

    private func persistLiveSyncEntries(_ entries: inout [String: LiveSyncEntry]) {
        pruneLiveSyncEntries(&entries)
        guard let data = try? JSONEncoder().encode(entries) else {
            print("[ObsidianPlugin] Failed to persist live sync entries")
            return
        }
        saveSetting(data, forKey: "liveSyncEntries")
    }

    private func storeLiveSyncEntry(
        path: String,
        context: NoteContext,
        awaitingCompletion: Bool,
        entries: inout [String: LiveSyncEntry]
    ) {
        entries[liveSyncKey(for: context.timestamp)] = LiveSyncEntry(
            path: path,
            context: context,
            awaitingCompletion: awaitingCompletion
        )
        persistLiveSyncEntries(&entries)
    }

    private func removeLiveSyncEntry(forKey key: String, entries: inout [String: LiveSyncEntry]) {
        entries.removeValue(forKey: key)
        persistLiveSyncEntries(&entries)
    }

    private func matchingEntryKey(
        for context: NoteContext,
        requireMatchingFinalText: Bool,
        requireAwaitingCompletion: Bool = false,
        entries: [String: LiveSyncEntry]
    ) -> String? {
        let exactKey = liveSyncKey(for: context.timestamp)
        if let exactEntry = entries[exactKey],
           entryMatches(
               exactEntry,
               context: context,
               requireMatchingFinalText: requireMatchingFinalText,
               requireAwaitingCompletion: requireAwaitingCompletion
           ) {
            return exactKey
        }

        return entries
            .filter { _, entry in
                abs(entry.context.timestamp.timeIntervalSince(context.timestamp)) <= 60
                    && entryMatches(
                        entry,
                        context: context,
                        requireMatchingFinalText: requireMatchingFinalText,
                        requireAwaitingCompletion: requireAwaitingCompletion
                    )
            }
            .min { lhs, rhs in
                abs(lhs.value.context.timestamp.timeIntervalSince(context.timestamp))
                    < abs(rhs.value.context.timestamp.timeIntervalSince(context.timestamp))
            }?
            .key
    }

    private func entryMatches(
        _ entry: LiveSyncEntry,
        context: NoteContext,
        requireMatchingFinalText: Bool,
        requireAwaitingCompletion: Bool
    ) -> Bool {
        entry.context.rawText == context.rawText
            && entry.context.bundleIdentifier == context.bundleIdentifier
            && (!requireMatchingFinalText || entry.context.finalText == context.finalText)
            && (!requireAwaitingCompletion || entry.awaitingCompletion)
    }

    private func isInsideConfiguredVault(_ path: String) -> Bool {
        guard !_vaultPath.isEmpty else { return false }
        let vaultURL = URL(fileURLWithPath: _vaultPath, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let noteURL = URL(fileURLWithPath: path, isDirectory: false)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let vaultComponents = vaultURL.pathComponents
        let noteComponents = noteURL.pathComponents
        guard noteComponents.count > vaultComponents.count,
              noteURL.pathExtension.compare("md", options: .caseInsensitive) == .orderedSame else {
            return false
        }

        let volumeIsCaseSensitive = (try? vaultURL.resourceValues(
            forKeys: [.volumeSupportsCaseSensitiveNamesKey]
        ).volumeSupportsCaseSensitiveNames) ?? true
        return zip(vaultComponents, noteComponents).allSatisfy { vaultComponent, noteComponent in
            if volumeIsCaseSensitive {
                return vaultComponent == noteComponent
            }
            return vaultComponent.compare(noteComponent, options: .caseInsensitive) == .orderedSame
        }
    }

    /// `path`, or the first free `<name> 1.md`, `<name> 2.md`; the note at `ignoring`
    /// counts as free, so a note being renamed does not take a number because of itself.
    private func uniquePath(for path: String, ignoring ownPath: String? = nil) -> String {
        let fm = FileManager.default
        func isFree(_ candidate: String) -> Bool {
            !fm.fileExists(atPath: candidate) || ownPath.map { Self.isSameFile(candidate, $0) } == true
        }
        guard !isFree(path) else { return path }

        let dir = (path as NSString).deletingLastPathComponent
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let ext = (path as NSString).pathExtension

        var counter = 1
        while true {
            let candidate = (dir as NSString).appendingPathComponent("\(name) \(counter).\(ext)")
            if isFree(candidate) {
                return candidate
            }
            counter += 1
        }
    }

    /// Also true for two spellings of one file, such as on a volume that ignores case.
    private static func isSameFile(_ path: String, _ otherPath: String) -> Bool {
        if path == otherPath { return true }
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let identifier = try? URL(fileURLWithPath: path).resourceValues(forKeys: key).fileResourceIdentifier,
              let otherIdentifier = try? URL(fileURLWithPath: otherPath).resourceValues(forKeys: key).fileResourceIdentifier
        else { return false }
        return identifier.isEqual(otherIdentifier)
    }

    // MARK: - ActionPlugin

    func execute(input: String, context: ActionContext) async throws -> ActionResult {
        guard isConfigured else {
            return ActionResult(
                success: false,
                message: String(localized: "No Obsidian vault configured", bundle: pluginModuleBundle)
            )
        }

        do {
            let noteContext = NoteContext(input: input, actionContext: context)
            let endVaultAccess = beginVaultAccess()
            defer { endVaultAccess() }
            let note = try liveSyncEntries.withLock { entries in
                let note = try writeNote(context: noteContext)
                if _liveSyncEnabled, !_dailyNoteEnabled {
                    storeLiveSyncEntry(
                        path: note.path,
                        context: noteContext,
                        awaitingCompletion: true,
                        entries: &entries
                    )
                }
                return note
            }
            return ActionResult(
                success: true,
                message: note.name,
                icon: "checkmark.circle.fill",
                displayDuration: 3
            )
        } catch {
            return ActionResult(success: false, message: error.localizedDescription)
        }
    }

    // MARK: - Auto-Export

    private func autoExport(payload: TranscriptionCompletedPayload) async {
        guard isConfigured else { return }
        let text = payload.finalText
        guard !text.isEmpty else { return }

        do {
            let endVaultAccess = beginVaultAccess()
            defer { endVaultAccess() }
            try liveSyncEntries.withLock { entries in
                if _liveSyncEnabled,
                   !_dailyNoteEnabled,
                   adoptMatchingActionExport(payload: payload, entries: &entries) {
                    return
                }
                let noteContext = NoteContext(payload)
                let note = try writeNote(context: noteContext)
                if _liveSyncEnabled, !_dailyNoteEnabled {
                    storeLiveSyncEntry(
                        path: note.path,
                        context: noteContext,
                        awaitingCompletion: false,
                        entries: &entries
                    )
                }
            }
        } catch {
            print("[ObsidianPlugin] Auto-export failed: \(error)")
        }
    }

    @discardableResult
    private func adoptMatchingActionExport(payload: TranscriptionCompletedPayload) async -> Bool {
        let endVaultAccess = beginVaultAccess()
        defer { endVaultAccess() }
        return liveSyncEntries.withLock { entries in
            adoptMatchingActionExport(payload: payload, entries: &entries)
        }
    }

    private func adoptMatchingActionExport(
        payload: TranscriptionCompletedPayload,
        entries: inout [String: LiveSyncEntry]
    ) -> Bool {
        guard !_dailyNoteEnabled, isConfigured else { return false }
        let didPrune = pruneLiveSyncEntries(&entries)
        let completedContext = NoteContext(payload)
        guard let oldKey = matchingEntryKey(
            for: completedContext,
            requireMatchingFinalText: true,
            requireAwaitingCompletion: true,
            entries: entries
        ),
              let existingEntry = entries[oldKey] else {
            if didPrune {
                persistLiveSyncEntries(&entries)
            }
            return false
        }

        let newKey = liveSyncKey(for: completedContext.timestamp)
        let adoptedEntry = LiveSyncEntry(
            path: existingEntry.path,
            context: completedContext,
            awaitingCompletion: false
        )
        guard isInsideConfiguredVault(adoptedEntry.path),
              FileManager.default.fileExists(atPath: adoptedEntry.path) else {
            removeLiveSyncEntry(forKey: oldKey, entries: &entries)
            return false
        }

        do {
            try rewriteLiveSyncEntry(adoptedEntry)
            entries.removeValue(forKey: oldKey)
            entries[newKey] = adoptedEntry
            persistLiveSyncEntries(&entries)
            return true
        } catch {
            print("[ObsidianPlugin] Failed to associate an action export with its transcription: \(error)")
            return false
        }
    }

    private func liveSync(payload: ActionCompletedPayload) async {
        guard !_dailyNoteEnabled,
              payload.success,
              let data = payload.message.data(using: .utf8),
              let update = try? JSONDecoder().decode(HistorySyncPayload.self, from: data) else { return }

        let updatedContext = NoteContext(update, timestamp: payload.timestamp)
        let endVaultAccess = beginVaultAccess()
        defer { endVaultAccess() }
        liveSyncEntries.withLock { entries in
            let didPrune = pruneLiveSyncEntries(&entries)
            guard let oldKey = matchingEntryKey(
                for: updatedContext,
                requireMatchingFinalText: false,
                entries: entries
            ),
                  let existingEntry = entries[oldKey] else {
                if didPrune {
                    persistLiveSyncEntries(&entries)
                }
                return
            }
            guard isInsideConfiguredVault(existingEntry.path) else {
                removeLiveSyncEntry(forKey: oldKey, entries: &entries)
                print("[ObsidianPlugin] Live sync ignored a note path outside the configured vault")
                return
            }

            do {
                let updatedEntry = LiveSyncEntry(
                    path: existingEntry.path,
                    context: updatedContext,
                    awaitingCompletion: false
                )
                try rewriteLiveSyncEntry(updatedEntry)
                let newKey = liveSyncKey(for: updatedContext.timestamp)
                entries.removeValue(forKey: oldKey)
                entries[newKey] = updatedEntry
                persistLiveSyncEntries(&entries)
            } catch {
                print("[ObsidianPlugin] Live sync failed: \(error)")
            }
        }
    }

    private func rewriteLiveSyncEntry(_ entry: LiveSyncEntry) throws {
        let noteURL = URL(fileURLWithPath: entry.path)
        try FileManager.default.createDirectory(
            at: noteURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try renderNote(context: entry.context).write(
            to: noteURL,
            atomically: true,
            encoding: .utf8
        )
    }

    // MARK: - Recorder Transcripts

    /// Saves a Recorder transcript as its own note, also in daily note mode. A
    /// calendar recording keeps the Markdown the Recorder wrote, with title and
    /// attendees in its frontmatter. With Live Sync, a retranscription or a change
    /// of its speakers or its meeting replaces the note it exported before, and a changed
    /// meeting renames it; with `createsNote` false, a recording without such a note gets none.
    private func exportRecording(payload: RecorderTranscriptReadyPayload, createsNote: Bool = true) async {
        guard isConfigured, !payload.text.isEmpty else { return }
        let content = recordingNoteContent(payload)
        let endVaultAccess = beginVaultAccess()
        defer { endVaultAccess() }
        do {
            try recorderNotes.withLock { notes in
                let key = payload.recordingID.uuidString
                // Events can arrive out of order; an older transcript never replaces a newer one.
                if let existing = notes[key], existing.completedAt > payload.completedAt { return }
                let meetingTitle = Self.meetingTitle(of: payload)
                if _liveSyncEnabled, let existing = notes[key],
                   isInsideConfiguredVault(existing.path),
                   FileManager.default.fileExists(atPath: existing.path) {
                    // A note still at the path saved for it is renamed when its meeting
                    // changes; a changed template alone renames nothing. A note the user
                    // renamed or moved in Obsidian is not at that path: as before, an update
                    // leaves it alone and a new transcription saves a new note.
                    // The content goes in before the move, so a write that fails leaves the
                    // note where its entry says it is.
                    try content.write(toFile: existing.path, atomically: true, encoding: .utf8)
                    var entry = RecorderNoteEntry(
                        path: existing.path,
                        completedAt: payload.completedAt,
                        meetingTitle: existing.meetingTitle ?? meetingTitle
                    )
                    // After a failed move, the next update tries again.
                    if let namedFor = existing.meetingTitle, namedFor != meetingTitle,
                       let path = renameRecordingNote(at: existing.path, for: payload) {
                        entry = RecorderNoteEntry(path: path, completedAt: payload.completedAt, meetingTitle: meetingTitle)
                    }
                    notes[key] = entry
                } else {
                    guard createsNote else { return }
                    let folderPath = try noteFolderPath()
                    let name = recordingNoteName(for: payload, template: _recordingFilenameTemplate)
                    let filePath = uniquePath(for: (folderPath as NSString).appendingPathComponent("\(name).md"))
                    try content.write(toFile: filePath, atomically: true, encoding: .utf8)
                    notes[key] = RecorderNoteEntry(
                        path: filePath,
                        completedAt: payload.completedAt,
                        meetingTitle: meetingTitle
                    )
                }
                persistRecorderNotes(&notes)
            }
        } catch {
            print("[ObsidianPlugin] Recording export failed: \(error)")
        }
    }

    /// The file name, without `.md`, of a new note of a recording: the audio file's name, or
    /// `template` resolved like the dictation file name. `{{DATE}}` and `{{TIME}}` give when
    /// the recording started; `{{TITLE}}` the meeting's title, or else the audio file's name
    /// without the date the Recorder puts in front (`yyyyMMdd - `).
    fileprivate func recordingNoteName(for payload: RecorderTranscriptReadyPayload, template: String) -> String {
        let audioName = sanitizeFilename(
            ((payload.audioFilePath as NSString).lastPathComponent as NSString).deletingPathExtension
        )
        let fallback = audioName.isEmpty ? "Recording" : Self.cappedNoteName(audioName)
        guard !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallback }
        let meetingTitle = Self.meetingTitle(of: payload)
        let title = meetingTitle.isEmpty ? Self.removingRecorderDatePrefix(from: fallback) : meetingTitle
        let name = Self.cappedNoteName(sanitizeFilename(resolveTemplate(
            template,
            context: NoteContext(recording: payload, speakers: nil),
            additionalValues: ["TITLE": title]
        )))
        return name.isEmpty ? fallback : name
    }

    /// Moves the note of a recording whose meeting changed to the name it gets now: from
    /// the template, or else `yyyyMMdd - <meeting>` as the Recorder names a meeting's
    /// audio file, or the audio file's name when the meeting was removed. Returns the
    /// note's path, unchanged when the name stays the same, or nil when the move failed.
    private func renameRecordingNote(at path: String, for payload: RecorderTranscriptReadyPayload) -> String? {
        let title = Self.meetingTitle(of: payload)
        var name = recordingNoteName(for: payload, template: _recordingFilenameTemplate)
        if _recordingFilenameTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !title.isEmpty {
            let meetingName = Self.cappedNoteName(sanitizeFilename("\(Self.recorderDatePrefix(of: payload)) - \(title)"))
            if !meetingName.isEmpty { name = meetingName }
        }
        let directory = (path as NSString).deletingLastPathComponent
        let newPath = uniquePath(for: (directory as NSString).appendingPathComponent("\(name).md"), ignoring: path)
        guard newPath != path else { return path }
        do {
            try FileManager.default.moveItem(atPath: path, toPath: newPath)
            return newPath
        } catch {
            print("[ObsidianPlugin] Renaming the recording note failed: \(error)")
            return nil
        }
    }

    /// The meeting's title with its spaces collapsed, or empty for a recording without one.
    private static func meetingTitle(of payload: RecorderTranscriptReadyPayload) -> String {
        payload.calendarEvent?.title.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
    }

    /// The date the Recorder put in front of the audio file's name, or else the day the
    /// recording started.
    private static func recorderDatePrefix(of payload: RecorderTranscriptReadyPayload) -> String {
        let audioName = ((payload.audioFilePath as NSString).lastPathComponent as NSString).deletingPathExtension
        if let range = audioName.range(of: #"^\d{8}(?= - )"#, options: .regularExpression) {
            return String(audioName[range])
        }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"
        return formatter.string(from: payload.recordedAt ?? payload.completedAt)
    }

    /// File names hold at most 255 bytes, counted here in the decomposed form macOS passes
    /// to the file system; this leaves room for `.md` and a number that tells notes of the
    /// same name apart. Leading dots go: Obsidian hides such a file and does not open it as a
    /// note, so a meeting called `.NET planning` gets `NET planning`.
    static func cappedNoteName(_ name: String) -> String {
        var result = ""
        var byteCount = 0
        for character in name.drop(while: { $0 == "." || $0.isWhitespace }) {
            byteCount += String(character).decomposedStringWithCanonicalMapping.utf8.count
            guard byteCount <= 240 else { break }
            result.append(character)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `Weekly sync` of `20261216 - Weekly sync`, the Recorder's name for a recording.
    static func removingRecorderDatePrefix(from name: String) -> String {
        guard let range = name.range(of: #"^\d{8} - "#, options: .regularExpression),
              range.upperBound < name.endIndex else { return name }
        return String(name[range.upperBound...])
    }

    /// With finished speaker detection, the note shows who said what instead of the
    /// plain transcript.
    private func recordingNoteContent(_ payload: RecorderTranscriptReadyPayload) -> String {
        let speakers = RecordingSpeakers(payload)
        if let markdown = calendarRecordingMarkdown(payload) {
            let document = speakers.map { replacingTranscript(of: markdown, with: $0.transcript) } ?? markdown
            guard _frontmatterEnabled else { return markdownBody(of: document) }
            let recordingLines = recordingFrontmatterLines(
                audioFilePath: payload.audioFilePath,
                timestampsFilePath: Self.timestampsFilePath(forAudio: payload.audioFilePath)
            ) + speakerFrontmatterLines(speakers?.names ?? [])
            return addingFrontmatterLines(recordingLines, to: document)
        }
        return renderNote(context: NoteContext(recording: payload, speakers: speakers))
    }

    /// The Markdown the Recorder wrote for a calendar recording, or the same from the
    /// event's calendar data when the file cannot be read; nil for other recordings.
    private func calendarRecordingMarkdown(_ payload: RecorderTranscriptReadyPayload) -> String? {
        if let markdownPath = payload.markdownFilePath,
           let markdown = try? String(contentsOfFile: markdownPath, encoding: .utf8),
           !markdown.isEmpty {
            return markdown
        }
        return payload.calendarEvent.map { calendarMarkdown($0, text: payload.text) }
    }

    /// The layout of the Recorder's Markdown for a calendar recording: the meeting in the
    /// frontmatter, its title as the heading, the transcript below.
    private func calendarMarkdown(
        _ event: RecorderCalendarEvent,
        text: String,
        timeZone: TimeZone = .current
    ) -> String {
        func formatter(_ format: String) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            return formatter
        }
        func participant(_ participant: RecorderCalendarParticipant) -> String {
            let identity = switch (participant.name, participant.email) {
            case let (name?, email?): "\(name) <\(email)>"
            case let (name?, nil): name
            case let (nil, email?): email
            case (nil, nil): "Unnamed participant"
            }
            let details = [participant.status, participant.isCurrentUser ? "current-user" : nil].compactMap { $0 }
            return details.isEmpty ? identity : "\(identity) (\(details.joined(separator: ", ")))"
        }
        let dateTime = formatter("yyyy-MM-dd'T'HH:mm:ss")
        var lines = [
            "---",
            "type: \"meeting-transcript\"",
            "title: \(yamlScalar(event.title))",
            "date: \(formatter("yyyy-MM-dd").string(from: event.start))",
            "startDate: \(dateTime.string(from: event.start))",
            "endDate: \(dateTime.string(from: event.end))",
            "timeZone: \(yamlScalar(timeZone.identifier))",
            "location: \(yamlScalar(event.location ?? ""))",
            "organizer: \(yamlScalar(event.organizer.map(participant) ?? ""))",
        ]
        if event.attendees.isEmpty {
            lines.append("attendees: []")
        } else {
            lines.append("attendees:")
            lines += event.attendees.map { "  - \(yamlScalar(participant($0)))" }
        }
        lines.append("---")
        let title = event.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return lines.joined(separator: "\n") + "\n\n# \(title.isEmpty ? "Meeting Transcript" : title)\n\n\(text)\n"
    }

    /// The Recorder's Markdown with `transcript` below its frontmatter and title, in place
    /// of the plain text.
    private func replacingTranscript(of markdown: String, with transcript: String) -> String {
        var frontmatter = ""
        var body = Substring(markdown)
        if markdown.hasPrefix("---\n"),
           let end = markdown.range(of: "\n---\n", range: markdown.index(markdown.startIndex, offsetBy: 3)..<markdown.endIndex) {
            frontmatter = String(markdown[..<end.upperBound]) + "\n"
            body = markdown[end.upperBound...]
        }
        body = body.drop(while: \.isNewline)
        let heading = body.hasPrefix("# ") ? String(body.prefix { !$0.isNewline }) + "\n\n" : ""
        return frontmatter + heading + transcript + "\n"
    }

    /// `speakers:` of a recording's note: its speakers in order of first appearance.
    private func speakerFrontmatterLines(_ names: [String]) -> [String] {
        names.isEmpty ? [] : ["speakers:"] + names.map { "  - \(yamlScalar($0))" }
    }

    /// `<recording>.timestamps.json` next to the recording, when TypeWhisper wrote one.
    static func timestampsFilePath(forAudio audioFilePath: String) -> String? {
        let path = (audioFilePath as NSString).deletingPathExtension + ".timestamps.json"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// `audio:` and `timestamps:` of a recording's note: a manuscript that links the note
    /// leads tools such as the TypeWhisper REAPER scripts to the recording and the times
    /// of its words.
    private func recordingFrontmatterLines(audioFilePath: String?, timestampsFilePath: String?) -> [String] {
        var lines: [String] = []
        if let audioFilePath { lines.append("audio: \(yamlScalar(audioFilePath))") }
        if let timestampsFilePath { lines.append("timestamps: \(yamlScalar(timestampsFilePath))") }
        return lines
    }

    /// The Recorder's Markdown with the recording's lines and the configured tags added
    /// to its frontmatter.
    private func addingFrontmatterLines(_ recordingLines: [String], to markdown: String) -> String {
        let tagLines = _frontmatterTags.isEmpty ? [] : ["tags:"] + _frontmatterTags.map { "  - \(yamlScalar($0))" }
        let lines = recordingLines + tagLines
        guard !lines.isEmpty, markdown.hasPrefix("---\n"),
              let end = markdown.range(of: "\n---\n", range: markdown.index(markdown.startIndex, offsetBy: 3)..<markdown.endIndex)
        else { return markdown }
        var result = markdown
        result.insert(contentsOf: "\n" + lines.joined(separator: "\n"), at: end.lowerBound)
        return result
    }

    private func markdownBody(of markdown: String) -> String {
        guard markdown.hasPrefix("---\n"),
              let end = markdown.range(of: "\n---\n", range: markdown.index(markdown.startIndex, offsetBy: 3)..<markdown.endIndex)
        else { return markdown }
        return String(markdown[end.upperBound...]).trimmingCharacters(in: .newlines)
    }

    private func noteFolderPath() throws -> String {
        guard !_vaultPath.isEmpty else {
            throw NSError(
                domain: "ObsidianPlugin",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "No vault configured", bundle: pluginModuleBundle)]
            )
        }
        let subfolder = _subfolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderPath = subfolder.isEmpty ? _vaultPath : (_vaultPath as NSString).appendingPathComponent(subfolder)
        try FileManager.default.createDirectory(atPath: folderPath, withIntermediateDirectories: true)
        return folderPath
    }

    private func persistRecorderNotes(_ notes: inout [String: RecorderNoteEntry]) {
        if notes.count > Self.recorderNoteLimit {
            let kept = notes.sorted { $0.value.completedAt > $1.value.completedAt }.prefix(Self.recorderNoteLimit)
            notes = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(notes) {
            host?.setUserDefault(data, forKey: "recorderNotes")
        }
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(ObsidianSettingsView(plugin: self))
    }
}

// MARK: - Recorder Speakers

/// Who said what in a Recorder transcript, laid out like TypeWhisper's Markdown export
/// of a speaker transcript: a paragraph per turn under the speaker's name and start time.
struct RecordingSpeakers {
    /// In order of first appearance.
    let names: [String]
    let transcript: String

    /// Nil unless speaker detection finished with at least one passage.
    init?(_ payload: RecorderTranscriptReadyPayload) {
        guard payload.speakerState == "ready", let segments = payload.speakerSegments else { return nil }
        // Consecutive passages of a speaker form one turn; a passage without a speaker
        // joins the turn before it, as in TypeWhisper's speaker view.
        var turns: [(speaker: String, start: Double, text: String)] = []
        for segment in segments {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = turns.last, segment.speaker == nil || segment.speaker == last.speaker {
                turns[turns.count - 1].text += " " + text
            } else {
                turns.append((segment.speaker ?? "S1", segment.start, text))
            }
        }
        guard !turns.isEmpty else { return nil }
        let speakers = payload.speakers ?? []
        var names: [String: String] = [:]
        var order: [String] = []
        for turn in turns where names[turn.speaker] == nil {
            names[turn.speaker] = Self.name(of: turn.speaker, in: speakers)
            order.append(turn.speaker)
        }
        self.names = order.compactMap { names[$0] }
        transcript = turns
            .map { "**\(names[$0.speaker] ?? $0.speaker)** (\(Self.timestamp($0.start)))\n\n\($0.text)" }
            .joined(separator: "\n\n")
    }

    /// The speaker's name. A name a voice profile only suggested (`suggestedName`) is a
    /// guess and never shown. TypeWhisper calls unnamed speakers `Speaker N` in English
    /// for scripts; the note uses the app's language, as TypeWhisper does.
    static func name(of speakerID: String, in speakers: [RecorderSpeaker]) -> String {
        let number = speakerID.first == "S" ? Int(speakerID.dropFirst()) : nil
        let name = speakers.first { $0.id == speakerID }?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !name.isEmpty, name != number.map({ "Speaker \($0)" }) { return name }
        guard let number else { return name.isEmpty ? speakerID : name }
        return String(localized: "Speaker \(number)", bundle: pluginModuleBundle)
    }

    /// `m:ss`, or `h:mm:ss` from an hour on.
    static func timestamp(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Settings View

private struct ObsidianSettingsView: View {
    let plugin: ObsidianPlugin
    @State private var vaultPath: String = ""
    @State private var detectedVaults: [ObsidianPlugin.VaultInfo] = []
    @State private var subfolder: String = "TypeWhisper"
    @State private var filenameTemplate: String = "{{DATE}} {{TIME}} {{APP}}"
    @State private var noteTemplate: String = "{{TRANSCRIPT}}"
    @State private var dailyNoteEnabled: Bool = false
    @State private var dailyNoteFormat: String = "{{DATE}}"
    @State private var dailyNoteAppendTemplate: String = DailyNoteAppendPreset.timestamp.template
    @State private var appendFormatSelection: String = DailyNoteAppendPreset.timestamp.template
    @State private var frontmatterEnabled: Bool = true
    @State private var tagsInput: String = "typewhisper"
    @State private var autoExportEnabled: Bool = false
    @State private var exportDictations: Bool = true
    @State private var exportRecordings: Bool = false
    @State private var recordingFilenameTemplate: String = ""
    @State private var liveSyncEnabled: Bool = true
    private let bundle = pluginModuleBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Vault Selection
            VStack(alignment: .leading, spacing: 8) {
                Text("Vault", bundle: bundle)
                    .font(.headline)

                #if !APPSTORE
                if !detectedVaults.isEmpty || !vaultPath.isEmpty {
                    Picker(String(localized: "Detected Vaults", bundle: bundle), selection: $vaultPath) {
                        Text("Select vault...", bundle: bundle).tag("")
                        ForEach(detectedVaults) { vault in
                            Text(vault.name).tag(vault.path)
                        }
                        if !vaultPath.isEmpty && !detectedVaults.contains(where: { $0.path == vaultPath }) {
                            let customName = (vaultPath as NSString).lastPathComponent
                            Text(customName).tag(vaultPath)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: vaultPath) { _, newValue in
                        plugin._vaultPath = newValue
                        plugin.saveSetting(newValue, forKey: "vaultPath")
                        plugin.host?.notifyCapabilitiesChanged()
                    }
                }
                #endif

                HStack(spacing: 8) {
                    Text(vaultPath.isEmpty ? String(localized: "No vault selected", bundle: bundle) : vaultPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer()

                    Button(String(localized: "Browse...", bundle: bundle)) {
                        selectVaultFolder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                #if APPSTORE
                if !vaultPath.isEmpty && !plugin.isConfigured {
                    Text("TypeWhisper can no longer access this vault. Choose it again with Browse.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                #endif
            }

            if !vaultPath.isEmpty {
                Divider()

                // File Organization
                VStack(alignment: .leading, spacing: 8) {
                    Text("File Organization", bundle: bundle)
                        .font(.headline)

                    HStack {
                        Text("Subfolder:", bundle: bundle)
                            .frame(width: 100, alignment: .trailing)
                        TextField("TypeWhisper", text: $subfolder)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: subfolder) { _, newValue in
                                plugin._subfolder = newValue
                                plugin.saveSetting(newValue, forKey: "subfolder")
                            }
                            .accessibilityLabel(Text("Subfolder:", bundle: bundle))
                    }

                    HStack {
                        Text("Filename:", bundle: bundle)
                            .frame(width: 100, alignment: .trailing)
                        TextField("{{DATE}} {{TIME}} {{APP}}", text: $filenameTemplate)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                            .onChange(of: filenameTemplate) { _, newValue in
                                plugin._filenameTemplate = newValue
                                plugin.saveSetting(newValue, forKey: "filenameTemplate")
                            }
                            .accessibilityLabel(Text("Filename:", bundle: bundle))
                    }

                    Text("Preview: \(previewFilename).md", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 108)

                    Text("Placeholders: {{DATE}}, {{TIME}}, {{APP}}, {{LANGUAGE}}", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 108)

                    if !dailyNoteEnabled {
                        Text("Note Template", bundle: bundle)
                            .font(.subheadline.weight(.medium))
                            .padding(.top, 4)

                        TextEditor(text: $noteTemplate)
                            .font(.system(.body, design: .monospaced))
                            .frame(height: 112)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                            .onChange(of: noteTemplate) { _, newValue in
                                plugin._noteTemplate = newValue
                                plugin.saveSetting(newValue, forKey: "noteTemplate")
                            }
                            .accessibilityLabel(Text("Note Template", bundle: bundle))

                        Text("Placeholders: {{TRANSCRIPT}}, {{RAW_TRANSCRIPT}}, {{SPEAKERS}}, {{DATE}}, {{TIME}}, {{APP}}, {{LANGUAGE}}, {{URL}}, {{ENGINE}}, {{MODEL}}, {{DURATION}}, {{WORDS}}", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                Divider()

                // Daily Note
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $dailyNoteEnabled) {
                        VStack(alignment: .leading) {
                            Text("Daily Note Mode", bundle: bundle)
                                .font(.headline)
                            Text("Append all transcriptions to a single daily file instead of creating individual notes.", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: dailyNoteEnabled) { _, newValue in
                        plugin._dailyNoteEnabled = newValue
                        plugin.saveSetting(newValue, forKey: "dailyNoteEnabled")
                    }

                    if dailyNoteEnabled {
                        HStack {
                            Text("Filename:", bundle: bundle)
                                .frame(width: 100, alignment: .trailing)
                            TextField("{{DATE}}", text: $dailyNoteFormat)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .onChange(of: dailyNoteFormat) { _, newValue in
                                    plugin._dailyNoteFormat = newValue
                                    plugin.saveSetting(newValue, forKey: "dailyNoteFormat")
                                }
                                .accessibilityLabel(Text("Daily note filename", bundle: bundle))
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Append format:", bundle: bundle)
                                    .frame(width: 100, alignment: .trailing)
                                Picker(String(localized: "Append format:", bundle: bundle), selection: $appendFormatSelection) {
                                    Text("Timestamp section", bundle: bundle).tag(DailyNoteAppendPreset.timestamp.template)
                                    Text("Plain append", bundle: bundle).tag(DailyNoteAppendPreset.plain.template)
                                    Text("Bullet list", bundle: bundle).tag(DailyNoteAppendPreset.bullet.template)
                                    Text("Custom", bundle: bundle).tag(DailyNoteAppendPreset.customSelection)
                                }
                                .labelsHidden()
                                .onChange(of: appendFormatSelection) { _, newValue in
                                    guard newValue != DailyNoteAppendPreset.customSelection else { return }
                                    dailyNoteAppendTemplate = newValue
                                }
                            }

                            TextEditor(text: $dailyNoteAppendTemplate)
                                .font(.system(.body, design: .monospaced))
                                .frame(height: 84)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                                .onChange(of: dailyNoteAppendTemplate) { _, newValue in
                                    plugin._dailyNoteAppendTemplate = newValue
                                    plugin.saveSetting(newValue, forKey: "dailyNoteAppendTemplate")
                                    appendFormatSelection = DailyNoteAppendPreset.selection(for: newValue)
                                }
                                .accessibilityLabel(Text("Custom append format", bundle: bundle))

                            Text("Placeholders: {{TEXT}}, {{TIME}}, {{DATE}}, {{APP}}, {{LANGUAGE}}, {{URL}}", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .padding(.leading, 108)
                        }
                    }
                }

                Divider()

                // Frontmatter
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $frontmatterEnabled) {
                        VStack(alignment: .leading) {
                            Text("YAML Frontmatter", bundle: bundle)
                                .font(.headline)
                            Text("Add metadata (date, app, language, tags) to each note.", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: frontmatterEnabled) { _, newValue in
                        plugin._frontmatterEnabled = newValue
                        plugin.saveSetting(newValue, forKey: "frontmatterEnabled")
                    }

                    if frontmatterEnabled {
                        HStack {
                            Text("Tags:", bundle: bundle)
                                .frame(width: 100, alignment: .trailing)
                            TextField("typewhisper, meeting, voice", text: $tagsInput)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: tagsInput) { _, newValue in
                                    let tags = newValue.components(separatedBy: ",")
                                        .map { $0.trimmingCharacters(in: .whitespaces) }
                                        .filter { !$0.isEmpty }
                                    plugin._frontmatterTags = tags
                                    plugin.saveSetting(tags, forKey: "frontmatterTags")
                                }
                                .accessibilityLabel(Text("Tags:", bundle: bundle))
                        }
                    }
                }

                Divider()

                // Auto-Export
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $autoExportEnabled) {
                        VStack(alignment: .leading) {
                            Text("Auto-Export", bundle: bundle)
                                .font(.headline)
                            Text("Automatically save the transcriptions selected below to Obsidian.", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: autoExportEnabled) { _, newValue in
                        plugin._autoExportEnabled = newValue
                        plugin.saveSetting(newValue, forKey: "autoExportEnabled")
                        plugin.updateAutoExportSubscription()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(isOn: $exportDictations) {
                            Text("Dictations", bundle: bundle)
                        }
                        .onChange(of: exportDictations) { _, newValue in
                            plugin._exportDictations = newValue
                            plugin.saveSetting(newValue, forKey: "exportDictations")
                        }

                        Toggle(isOn: $exportRecordings) {
                            VStack(alignment: .leading) {
                                Text("Recorder transcripts", bundle: bundle)
                                Text("Saves each finished recording as its own note, also in daily note mode. Calendar recordings keep their title and attendees in the frontmatter. With speaker detection, the note shows who said what. With Live Sync, a new transcription of the recording and changes to its speakers or its meeting update its note.", bundle: bundle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .onChange(of: exportRecordings) { _, newValue in
                            plugin._exportRecordings = newValue
                            plugin.saveSetting(newValue, forKey: "exportRecordings")
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Note name:", bundle: bundle)
                                TextField(String(localized: "Name of the audio file", bundle: bundle), text: $recordingFilenameTemplate)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.body, design: .monospaced))
                                    .onChange(of: recordingFilenameTemplate) { _, newValue in
                                        plugin._recordingFilenameTemplate = newValue
                                        plugin.saveSetting(newValue, forKey: "recordingFilenameTemplate")
                                    }
                                    .accessibilityLabel(Text("Note name:", bundle: bundle))
                            }

                            Text("Preview: \(previewRecordingFilename).md", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Text("Placeholders: {{DATE}}, {{TIME}}, {{TITLE}}", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.tertiary)

                            Text("Empty names the note like the audio file. {{DATE}} and {{TIME}} are when the recording started, {{TITLE}} is the meeting's title or else the audio file's name without its date. A changed template leaves notes already exported as they are. With Live Sync, setting or changing a recording's meeting later renames its note, unless you renamed or moved it in Obsidian. Obsidian does not update links to a note renamed this way.", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.leading, 20)
                        .disabled(!exportRecordings)
                    }
                    .padding(.leading, 20)
                    .disabled(!autoExportEnabled)

                    Toggle(isOn: $liveSyncEnabled) {
                        VStack(alignment: .leading) {
                            Text("Live Sync History Edits", bundle: bundle)
                                .font(.headline)
                            Text("Keep exported individual notes up to date when their transcript is edited in TypeWhisper. External Obsidian edits may be overwritten.", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    // In daily note mode it still updates the separate notes of recordings.
                    .disabled(dailyNoteEnabled && !(autoExportEnabled && exportRecordings))
                    .onChange(of: liveSyncEnabled) { _, newValue in
                        plugin._liveSyncEnabled = newValue
                        plugin.saveSetting(newValue, forKey: "liveSyncEnabled")
                        plugin.updateAutoExportSubscription()
                    }

                    if dailyNoteEnabled && autoExportEnabled && exportRecordings {
                        Text("In daily note mode, Live Sync only updates the notes of Recorder transcripts.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if dailyNoteEnabled {
                        Text("Live Sync is available for individual notes only.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                // Recommended workflow instruction
                VStack(alignment: .leading, spacing: 4) {
                    Text("Workflow Instruction", bundle: bundle)
                        .font(.headline)

                    Text("Create a Custom Workflow, paste this into Instruction, and set Action Target to \"Save to Obsidian\".", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    let prompt = String(
                        localized: "You are an assistant that formats spoken dictation into a clean Obsidian-compatible markdown note. Structure the text with appropriate headings, bullet points, and paragraphs. Fix grammar and remove filler words while preserving the original meaning. Output only the formatted markdown, no explanations.",
                        bundle: bundle
                    )
                    Text(prompt)
                        .font(.system(.caption, design: .monospaced))
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(6)

                    Button(String(localized: "Copy Instruction", bundle: bundle)) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding()
        .onAppear {
            vaultPath = plugin._vaultPath
            subfolder = plugin._subfolder
            filenameTemplate = plugin._filenameTemplate
            noteTemplate = plugin._noteTemplate
            dailyNoteEnabled = plugin._dailyNoteEnabled
            dailyNoteFormat = plugin._dailyNoteFormat
            dailyNoteAppendTemplate = plugin._dailyNoteAppendTemplate
            appendFormatSelection = DailyNoteAppendPreset.selection(for: dailyNoteAppendTemplate)
            frontmatterEnabled = plugin._frontmatterEnabled
            tagsInput = plugin._frontmatterTags.joined(separator: ", ")
            autoExportEnabled = plugin._autoExportEnabled
            exportDictations = plugin._exportDictations
            exportRecordings = plugin._exportRecordings
            recordingFilenameTemplate = plugin._recordingFilenameTemplate
            liveSyncEnabled = plugin._liveSyncEnabled
            #if !APPSTORE
            detectedVaults = ObsidianPlugin.detectVaults() ?? []
            #endif
        }
    }

    private var previewFilename: String {
        let now = Date()
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let timeFormatter = DateFormatter()
        timeFormatter.calendar = Calendar(identifier: .gregorian)
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH-mm-ss"

        let template = dailyNoteEnabled ? dailyNoteFormat : filenameTemplate
        return template
            .replacingOccurrences(of: "{{DATE}}", with: dateFormatter.string(from: now))
            .replacingOccurrences(of: "{{TIME}}", with: timeFormatter.string(from: now))
            .replacingOccurrences(of: "{{APP}}", with: "Safari")
            .replacingOccurrences(of: "{{LANGUAGE}}", with: "en")
            .replacingOccurrences(of: "{{LANG}}", with: "en")
    }

    /// A meeting called Weekly sync that starts now.
    private var previewRecordingFilename: String {
        let now = Date()
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"
        let title = String(localized: "Weekly sync", bundle: bundle)
        let audioName = "\(formatter.string(from: now)) - \(title)"
        return plugin.recordingNoteName(
            for: RecorderTranscriptReadyPayload(
                recordingID: UUID(),
                completedAt: now,
                text: "",
                audioFilePath: "/\(audioName).m4a",
                transcriptFilePath: "/\(audioName).txt",
                recordedAt: now,
                calendarEvent: RecorderCalendarEvent(title: title, start: now, end: now.addingTimeInterval(1800))
            ),
            template: recordingFilenameTemplate
        )
    }

    private func selectVaultFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Select your Obsidian vault folder", bundle: bundle)
        if panel.runModal() == .OK, let url = panel.url {
            #if APPSTORE
            do {
                try plugin.selectVault(at: url)
            } catch {
                print("[ObsidianPlugin] Failed to store the vault bookmark: \(error)")
                return
            }
            vaultPath = url.path
            #else
            vaultPath = url.path
            plugin._vaultPath = url.path
            plugin.saveSetting(url.path, forKey: "vaultPath")
            #endif
            plugin.host?.notifyCapabilitiesChanged()
        }
    }
}

private enum DailyNoteAppendPreset {
    case timestamp
    case plain
    case bullet

    static let customSelection = "custom"

    static var templates: [String] {
        [timestamp.template, plain.template, bullet.template]
    }

    static func selection(for template: String) -> String {
        templates.contains(template) ? template : customSelection
    }

    var template: String {
        switch self {
        case .timestamp:
            "## {{TIME}}\n\n{{TEXT}}"
        case .plain:
            "{{TEXT}}"
        case .bullet:
            "- {{TEXT}}"
        }
    }
}

private let pluginModuleBundle: Bundle = {
#if SWIFT_PACKAGE
    Bundle.module
#else
    Bundle(for: ObsidianPlugin.self)
#endif
}()
