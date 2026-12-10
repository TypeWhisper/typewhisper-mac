import Foundation
import os
import SwiftUI
import TypeWhisperPluginSDK

// MARK: - Plugin Entry Point

@objc(ScriptPlugin)
final class ScriptPlugin: NSObject, PostProcessorPlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.script"
    static let pluginName = "Script Runner"

    let processorName = "Script Runner"
    let priority = 400

    private var host: HostServices?
    private var service: ScriptService?
    private var subscriptionId: UUID?

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        let service = ScriptService(dataDirectory: host.pluginDataDirectory, host: host)
        self.service = service
        subscriptionId = host.eventBus.subscribe { [weak service] event in
            if case .recorderTranscriptReady(let payload) = event {
                await service?.processRecorderTranscript(payload)
            }
        }
    }

    func deactivate() {
        if let subscriptionId { host?.eventBus.unsubscribe(id: subscriptionId) }
        subscriptionId = nil
        host = nil
        service = nil
    }

    var settingsView: AnyView? {
        guard let service else { return nil }
        return AnyView(ScriptSettingsView(service: service))
    }

    @MainActor
    func process(text: String, context: PostProcessingContext) async throws -> String {
        guard let service else { return text }
        let scripts = service.scripts.filter { $0.isEnabled }
        guard !scripts.isEmpty else { return text }

        var result = text
        for script in scripts {
            // Rule filter: empty = all, otherwise match by name
            if !script.profileFilter.isEmpty {
                guard let ruleName = context.ruleName,
                      script.profileFilter.contains(ruleName) else {
                    continue
                }
            }
            result = await service.executeScript(script, input: result, context: context)
        }
        return result
    }
}

// MARK: - Script Config Model

struct ScriptConfig: Codable, Identifiable {
    var id: UUID
    var name: String
    var command: String
    var isEnabled: Bool
    var profileFilter: [String]
    var includesRecordings: Bool

    init(name: String = "", command: String = "", isEnabled: Bool = true, profileFilter: [String] = [], includesRecordings: Bool = false) {
        self.id = UUID()
        self.name = name
        self.command = command
        self.isEnabled = isEnabled
        self.profileFilter = profileFilter
        self.includesRecordings = includesRecordings
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, command, isEnabled, profileFilter, includesRecordings
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        command = try values.decode(String.self, forKey: .command)
        isEnabled = try values.decode(Bool.self, forKey: .isEnabled)
        profileFilter = try values.decode([String].self, forKey: .profileFilter)
        includesRecordings = try values.decodeIfPresent(Bool.self, forKey: .includesRecordings) ?? false
    }
}

// MARK: - Execution Log

struct ExecutionLogEntry: Identifiable {
    let id = UUID()
    let timestamp = Date()
    let scriptName: String
    let success: Bool
    let durationMs: Int
    let errorMessage: String?
}

// MARK: - Script Service

final class ScriptService: ObservableObject, @unchecked Sendable {
    @Published var scripts: [ScriptConfig] = []
    @Published var executionLog: [ExecutionLogEntry] = []

    private let configURL: URL
    private let maxLogEntries = 20
    let host: HostServices

    init(dataDirectory: URL, host: HostServices) {
        self.host = host
        self.configURL = dataDirectory.appendingPathComponent("scripts.json")
        loadConfig()
    }

    // MARK: - Persistence

    private func loadConfig() {
        guard let data = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode([ScriptConfig].self, from: data) else { return }
        scripts = config
    }

    func saveConfig() {
        guard let data = try? JSONEncoder().encode(scripts) else { return }
        try? data.write(to: configURL, options: .atomic)
    }

    func addScript(_ script: ScriptConfig) {
        scripts.append(script)
        saveConfig()
    }

    func removeScript(id: UUID) {
        scripts.removeAll { $0.id == id }
        saveConfig()
    }

    func updateScript(_ script: ScriptConfig) {
        guard let index = scripts.firstIndex(where: { $0.id == script.id }) else { return }
        scripts[index] = script
        saveConfig()
    }

    func saveScript(_ script: ScriptConfig) {
        if let index = scripts.firstIndex(where: { $0.id == script.id }) {
            scripts[index] = script
        } else {
            scripts.append(script)
        }
        saveConfig()
    }

    func addExampleScript() {
        addScript(ScriptConfig(
            name: "UPPERCASE Example",
            command: "tr '[:lower:]' '[:upper:]'",
            isEnabled: true
        ))
    }

    // MARK: - Execution

    @MainActor
    func processRecorderTranscript(_ payload: RecorderTranscriptReadyPayload) async {
        let selectedScripts = scripts.filter { $0.isEnabled && $0.includesRecordings }
        for script in selectedScripts {
            // Each export receives the saved original. Its stdout must not rewrite the transcript.
            _ = await executeScript(script, input: payload.text, context: PostProcessingContext(), recorder: payload)
        }
    }

    func executeScript(
        _ script: ScriptConfig, input: String, context: PostProcessingContext,
        recorder: RecorderTranscriptReadyPayload? = nil
    ) async -> String {
        let start = Date()

        do {
            let output = try await runProcess(command: script.command, input: input, context: context, recorder: recorder)
            let durationMs = Int(Date().timeIntervalSince(start) * 1000)
            addLog(ExecutionLogEntry(scriptName: script.name, success: true, durationMs: durationMs, errorMessage: nil))
            return output
        } catch {
            let durationMs = Int(Date().timeIntervalSince(start) * 1000)
            addLog(ExecutionLogEntry(scriptName: script.name, success: false, durationMs: durationMs, errorMessage: error.localizedDescription))
            return input
        }
    }

    private func runProcess(
        command: String, input: String, context: PostProcessingContext,
        recorder: RecorderTranscriptReadyPayload?
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", command]

                // Environment: inherit system + add TypeWhisper context + ensure UTF-8
                var env = ProcessInfo.processInfo.environment
                // Ensure UTF-8 locale for correct multi-byte character handling (e.g. tr with umlauts)
                if env["LANG"] == nil && env["LC_ALL"] == nil {
                    env["LANG"] = "en_US.UTF-8"
                }
                if let appName = context.appName { env["TYPEWHISPER_APP_NAME"] = appName }
                if let bundleId = context.bundleIdentifier { env["TYPEWHISPER_BUNDLE_ID"] = bundleId }
                if let url = context.url { env["TYPEWHISPER_URL"] = url }
                if let language = context.language { env["TYPEWHISPER_LANGUAGE"] = language }
                if let ruleName = context.ruleName {
                    env["TYPEWHISPER_RULE"] = ruleName
                    env["TYPEWHISPER_PROFILE"] = ruleName
                }
                if let selectedText = context.selectedText { env["TYPEWHISPER_SELECTED_TEXT"] = selectedText }
                for key in ["TYPEWHISPER_SOURCE", "TYPEWHISPER_RECORDING_ID", "TYPEWHISPER_COMPLETION_ID",
                            "TYPEWHISPER_COMPLETED_AT", "TYPEWHISPER_AUDIO_FILE", "TYPEWHISPER_TRANSCRIPT_FILE",
                            "TYPEWHISPER_MARKDOWN_FILE", "TYPEWHISPER_MEETING_TITLE", "TYPEWHISPER_MEETING_START",
                            "TYPEWHISPER_MEETING_END", "TYPEWHISPER_MEETING_ATTENDEES"] {
                    env.removeValue(forKey: key)
                }
                if let recorder {
                    env["TYPEWHISPER_SOURCE"] = "recorder"
                    env["TYPEWHISPER_RECORDING_ID"] = recorder.recordingID.uuidString
                    env["TYPEWHISPER_COMPLETION_ID"] = recorder.completionID.uuidString
                    env["TYPEWHISPER_COMPLETED_AT"] = String(recorder.completedAt.timeIntervalSince1970)
                    env["TYPEWHISPER_AUDIO_FILE"] = recorder.audioFilePath
                    env["TYPEWHISPER_TRANSCRIPT_FILE"] = recorder.transcriptFilePath
                    env["TYPEWHISPER_MARKDOWN_FILE"] = recorder.markdownFilePath
                    // Unset for recordings not started from the calendar, so scripts can tell them apart.
                    if let meeting = recorder.calendarEvent {
                        env["TYPEWHISPER_MEETING_TITLE"] = meeting.title
                        env["TYPEWHISPER_MEETING_START"] = Self.wholeUnixSeconds(meeting.start)
                        env["TYPEWHISPER_MEETING_END"] = Self.wholeUnixSeconds(meeting.end)
                        // One attendee per line: the name, or the email address when the calendar has no name.
                        env["TYPEWHISPER_MEETING_ATTENDEES"] = meeting.attendees
                            .compactMap { attendee in
                                [attendee.name, attendee.email]
                                    .compactMap {
                                        $0?.components(separatedBy: .newlines).joined(separator: " ")
                                            .trimmingCharacters(in: .whitespaces)
                                    }
                                    .first { !$0.isEmpty }
                            }
                            .joined(separator: "\n")
                    }
                }
                process.environment = env

                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardInput = stdinPipe
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                var recorderInputURL: URL?
                var recorderInputFile: FileHandle?
                defer {
                    try? recorderInputFile?.close()
                    if let recorderInputURL { try? FileManager.default.removeItem(at: recorderInputURL) }
                }

                // Read stdout/stderr incrementally to prevent pipe deadlocks
                let stdoutData = OSAllocatedUnfairLock(initialState: Data())
                let stderrData = OSAllocatedUnfairLock(initialState: Data())

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    stdoutData.withLock { $0.append(data) }
                }
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    stderrData.withLock { $0.append(data) }
                }

                // Timeout after 5 seconds
                let didTimeout = OSAllocatedUnfairLock(initialState: false)
                let timeoutWork = DispatchWorkItem { [weak process] in
                    didTimeout.withLock { $0 = true }
                    process?.terminate()
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeoutWork)

                do {
                    if recorder != nil {
                        // Exports may use only file paths and never read stdin. A private temporary
                        // file avoids filling a pipe or raising a broken-pipe exception for long meetings.
                        let url = FileManager.default.temporaryDirectory
                            .appendingPathComponent("typewhisper-recorder-script-\(UUID().uuidString).txt")
                        guard FileManager.default.createFile(
                            atPath: url.path, contents: Data(input.utf8), attributes: [.posixPermissions: 0o600]
                        ) else { throw CocoaError(.fileWriteUnknown) }
                        recorderInputURL = url
                        recorderInputFile = try FileHandle(forReadingFrom: url)
                        process.standardInput = recorderInputFile
                    }
                    try process.run()

                    // Write input to stdin
                    if recorder == nil {
                        let inputData = input.data(using: .utf8) ?? Data()
                        stdinPipe.fileHandleForWriting.write(inputData)
                        stdinPipe.fileHandleForWriting.closeFile()
                    }

                    process.waitUntilExit()
                    timeoutWork.cancel()

                    // Stop readability handlers
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil

                    // Read any remaining data
                    let remainingStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    stdoutData.withLock { $0.append(remainingStdout) }

                    if didTimeout.withLock({ $0 }) {
                        continuation.resume(throwing: ScriptError.timeout)
                        return
                    }

                    if process.terminationStatus != 0 {
                        let remainingStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        stderrData.withLock { $0.append(remainingStderr) }
                        let stderrStr = stderrData.withLock {
                            String(data: $0, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        }
                        continuation.resume(throwing: ScriptError.nonZeroExit(
                            code: process.terminationStatus,
                            stderr: stderrStr
                        ))
                        return
                    }

                    if recorder != nil {
                        // Export commands commonly produce no stdout; exit status is their result.
                        continuation.resume(returning: input)
                        return
                    }

                    let finalOutput = stdoutData.withLock { $0 }

                    guard var output = String(data: finalOutput, encoding: .utf8), !output.isEmpty else {
                        continuation.resume(throwing: ScriptError.emptyOutput)
                        return
                    }

                    // Trim only trailing newline (scripts often append one)
                    if output.hasSuffix("\n") {
                        output = String(output.dropLast())
                    }

                    // Remove null bytes that can crash CoreData/SwiftData during save
                    output = output.replacingOccurrences(of: "\0", with: "")

                    guard !output.isEmpty else {
                        continuation.resume(throwing: ScriptError.emptyOutput)
                        return
                    }

                    continuation.resume(returning: output)
                } catch {
                    timeoutWork.cancel()
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Whole Unix seconds, which `date -r` requires; `String(Double)` would write `1791098100.0`.
    private static func wholeUnixSeconds(_ date: Date) -> String {
        String(Int64(date.timeIntervalSince1970.rounded(.down)))
    }

    private func addLog(_ entry: ExecutionLogEntry) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.executionLog.insert(entry, at: 0)
            if self.executionLog.count > self.maxLogEntries {
                self.executionLog = Array(self.executionLog.prefix(self.maxLogEntries))
            }
        }
    }
}

// MARK: - Errors

enum ScriptError: LocalizedError {
    case timeout
    case nonZeroExit(code: Int32, stderr: String)
    case emptyOutput

    var errorDescription: String? {
        switch self {
        case .timeout:
            return "Script timed out after 5 seconds"
        case .nonZeroExit(let code, let stderr):
            return "Exit code \(code)\(stderr.isEmpty ? "" : ": \(stderr)")"
        case .emptyOutput:
            return "Script produced no output"
        }
    }
}

// MARK: - Settings View

struct ScriptSettingsView: View {
    @ObservedObject var service: ScriptService
    @Environment(\.pluginSettingsClose) private var closeSettings
    @State private var editingScript: ScriptConfig?

    private let bundle = Bundle(for: ScriptService.self)

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            HStack {
                Text("Script Runner", bundle: bundle)
                    .font(.headline)
                Spacer()
                Button {
                    service.addExampleScript()
                } label: {
                    Label(String(localized: "Add Example", bundle: bundle), systemImage: "text.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button {
                    editingScript = ScriptConfig()
                } label: {
                    Label(String(localized: "Add Script", bundle: bundle), systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(12)
            .background(.bar)

            Divider()

            if service.scripts.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "No Scripts", bundle: bundle), systemImage: "terminal")
                } description: {
                    Text("Add a script to process transcribed text via shell commands.", bundle: bundle)
                }
                .frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(service.scripts) { script in
                        ScriptRow(script: script, service: service, onEdit: {
                            editingScript = script
                        })
                    }

                    if !service.executionLog.isEmpty {
                        Section(String(localized: "Execution Log", bundle: bundle)) {
                            ForEach(service.executionLog) { entry in
                                ExecutionLogRow(entry: entry)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }

            // Embedded in the host's settings page there is nothing to close.
            if let closeSettings {
                Divider()

                HStack {
                    Spacer()
                    Button(String(localized: "Done", bundle: bundle)) {
                        closeSettings()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                .padding()
            }
        }
        .sheet(item: $editingScript) { script in
            ScriptEditView(
                script: script,
                availableProfiles: service.host.availableRuleNames,
                onSave: { updated in
                    service.saveScript(updated)
                    editingScript = nil
                },
                onCancel: { editingScript = nil }
            )
        }
        .frame(minHeight: 400)
    }
}

// MARK: - Script Row

private struct ScriptRow: View {
    let script: ScriptConfig
    let service: ScriptService
    let onEdit: () -> Void

    private let bundle = Bundle(for: ScriptService.self)

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.body.weight(.medium))

                if !script.command.isEmpty {
                    Text(script.command)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !script.profileFilter.isEmpty {
                    Text("Rules: \(script.profileFilter.joined(separator: ", "))", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { script.isEnabled },
                set: { enabled in
                    var updated = script
                    updated.isEnabled = enabled
                    service.updateScript(updated)
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .accessibilityLabel(Text("Enable \(displayName)", bundle: bundle))

            Button(action: onEdit) {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Edit \(displayName)", bundle: bundle))

            Button(role: .destructive) {
                service.removeScript(id: script.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Delete \(displayName)", bundle: bundle))
        }
        .padding(.vertical, 4)
    }

    private var displayName: String {
        script.name.isEmpty ? script.command : script.name
    }
}

// MARK: - Execution Log Row

private struct ExecutionLogRow: View {
    let entry: ExecutionLogEntry

    private let bundle = Bundle(for: ScriptService.self)

    var body: some View {
        HStack {
            Image(systemName: entry.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(entry.success ? .green : .red)
                .accessibilityLabel(entry.success ? Text("Succeeded", bundle: bundle) : Text("Failed", bundle: bundle))
            VStack(alignment: .leading) {
                Text(entry.scriptName)
                    .font(.caption)
                Text(entry.timestamp, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(entry.durationMs)ms", bundle: bundle)
                .font(.caption)
                .monospacedDigit()
            if let error = entry.errorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Edit View

private struct ScriptEditView: View {
    @State var script: ScriptConfig
    let availableProfiles: [String]
    let onSave: (ScriptConfig) -> Void
    let onCancel: () -> Void

    private let bundle = Bundle(for: ScriptService.self)

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(script.name.isEmpty && script.command.isEmpty
                     ? String(localized: "Add Script", bundle: bundle)
                     : String(localized: "Edit Script", bundle: bundle))
                    .font(.headline)
                Spacer()
            }
            .padding()

            Divider()

            Form {
                Section(String(localized: "General", bundle: bundle)) {
                    TextField(String(localized: "Name", bundle: bundle), text: $script.name)
                    VStack(alignment: .leading) {
                        Text("Command", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $script.command)
                            .font(.body.monospaced())
                            .frame(minHeight: 60)
                            .scrollContentBackground(.hidden)
                            .padding(4)
                            .background(.quaternary.opacity(0.5))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    Text("Text is passed via stdin. Return result via stdout.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section(String(localized: "Recordings", bundle: bundle)) {
                    Toggle(isOn: $script.includesRecordings) {
                        Text("Also run for completed Recorder transcripts", bundle: bundle)
                    }
                    Text("Runs after saving, including retranscriptions. Receives the transcript via stdin and file paths via environment variables. Output does not change the saved transcript. Independent of rule filters.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section(String(localized: "Rules", bundle: bundle)) {
                    if availableProfiles.isEmpty {
                        Text("No rules configured.", bundle: bundle)
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    } else {
                        ForEach(availableProfiles, id: \.self) { name in
                            Toggle(name, isOn: Binding(
                                get: { script.profileFilter.contains(name) },
                                set: { selected in
                                    if selected {
                                        script.profileFilter.append(name)
                                    } else {
                                        script.profileFilter.removeAll { $0 == name }
                                    }
                                }
                            ))
                        }
                    }

                    Text(script.profileFilter.isEmpty
                         ? String(localized: "Active for all transcriptions.", bundle: bundle)
                         : String(localized: "Only active for selected rules.", bundle: bundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Divider()

            // Footer
            HStack {
                Button(String(localized: "Cancel", bundle: bundle), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(String(localized: "Save", bundle: bundle)) {
                    onSave(script)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(script.command.isEmpty)
            }
            .padding()
        }
        .frame(width: 480, height: 580)
    }
}
