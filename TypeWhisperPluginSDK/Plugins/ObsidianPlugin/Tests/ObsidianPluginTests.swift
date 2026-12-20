import Foundation
import TypeWhisperPluginSDK
import TypeWhisperPluginSDKTesting
import XCTest
@testable import ObsidianPlugin

final class ObsidianPluginTests: XCTestCase {
    private struct HistorySyncPayload: Encodable {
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

    private struct StoredNoteContext: Codable {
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
    }

    private struct StoredLiveSyncEntry: Codable {
        let path: String
        let context: StoredNoteContext
        let awaitingCompletion: Bool
    }

    private static let historySyncActionID = "com.typewhisper.history.transcription-updated"
    private static let workflowInstructionTitle = "Workflow Instruction"
    private static let workflowInstructionHelp = "Create a Custom Workflow, paste this into Instruction, and set Action Target to \"Save to Obsidian\"."
    private static let copyInstructionTitle = "Copy Instruction"

    func testManifestDeclaresVersionAndHostBoundary() throws {
        let manifest = try JSONDecoder().decode(
            PluginManifest.self,
            from: Data(contentsOf: Self.pluginRoot.appendingPathComponent("manifest.json"))
        )

        XCTAssertEqual(manifest.id, "com.typewhisper.obsidian")
        XCTAssertEqual(manifest.version, "1.6.0")
        // Reads RecorderTranscriptReadyPayload fields added in 1.8.1 (#1868); 1.9.0 leaves out the
        // speakers of an earlier transcription after a new one.
        XCTAssertEqual(manifest.minHostVersion, "1.9.0")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, "v1")
    }

    func testExecuteFailsForInvalidVaultPath() async throws {
        let invalidVaultURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("obsidian-invalid-\(UUID().uuidString)", isDirectory: false)
        try Data("not-a-directory".utf8).write(to: invalidVaultURL)
        defer { try? FileManager.default.removeItem(at: invalidVaultURL) }

        let host = try PluginTestHostServices(defaults: [
            "vaultPath": invalidVaultURL.path,
            "subfolder": "",
        ])
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        let result = try await plugin.execute(
            input: "Hello",
            context: ActionContext(appName: "Notes", originalText: "Hello")
        )

        XCTAssertFalse(result.success)
        XCTAssertFalse(result.message.isEmpty)
    }

    func testExecuteWritesNoteWithFrontmatter() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVault")
        defer { try? FileManager.default.removeItem(at: vaultURL) }

        let host = try PluginTestHostServices(defaults: [
            "vaultPath": vaultURL.path,
            "subfolder": "Captured",
            "frontmatterEnabled": true,
            "frontmatterTags": ["team: voice", "#capture"],
        ])
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        let result = try await plugin.execute(
            input: "Captured text",
            context: ActionContext(
                appName: "Research: Notes #1",
                bundleIdentifier: "com.apple.Notes",
                url: "https://example.com/search?q=voice#result",
                language: "en: US",
                originalText: "Captured text"
            )
        )

        XCTAssertTrue(result.success)

        let files = try FileManager.default.contentsOfDirectory(
            at: vaultURL.appendingPathComponent("Captured", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(files.count, 1)

        let content = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertTrue(content.contains("---"))
        XCTAssertTrue(content.contains("app: \"Research: Notes #1\""))
        XCTAssertTrue(content.contains("bundleId: \"com.apple.Notes\""))
        XCTAssertTrue(content.contains("url: \"https://example.com/search?q=voice#result\""))
        XCTAssertTrue(content.contains("language: \"en: US\""))
        XCTAssertTrue(content.contains("  - \"team: voice\""))
        XCTAssertTrue(content.contains("  - \"#capture\""))
        XCTAssertTrue(content.contains("Captured text"))
    }

    func testIndividualNoteTemplateResolvesAvailableMetadataAndSanitizesFilename() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultTemplate")
        defer { try? FileManager.default.removeItem(at: vaultURL) }

        let host = try PluginTestHostServices(defaults: [
            "vaultPath": vaultURL.path,
            "subfolder": "",
            "filenameTemplate": "[{{APP}}]: report?",
            "noteTemplate": "# {{app}}\n\n{{transcript}}\n\nOriginal: {{raw_transcript}}\nWords: {{words}}",
            "frontmatterEnabled": false,
        ])
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        let result = try await plugin.execute(
            input: "Clean final text",
            context: ActionContext(appName: "Notes", originalText: "Raw text")
        )

        XCTAssertTrue(result.success)
        let files = try FileManager.default.contentsOfDirectory(at: vaultURL, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.map(\.lastPathComponent), ["Notes report.md"])
        let content = try String(contentsOf: try XCTUnwrap(files.first), encoding: .utf8)
        XCTAssertEqual(content, "# Notes\n\nClean final text\n\nOriginal: Raw text\nWords: 3")
    }

    func testAutoExportLiveSyncUpdatesSameFileAfterPluginReactivation() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultLiveSync")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let id = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let timestamp = Date()
        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: [
                "vaultPath": vaultURL.path,
                "subfolder": "Captured",
                "filenameTemplate": "{{DATE}} {{TIME}}",
                "noteTemplate": "## Transcript\n\n{{TRANSCRIPT}}",
                "frontmatterEnabled": true,
                "autoExportEnabled": true,
                "liveSyncEnabled": true,
            ],
            eventBus: eventBus
        )
        var plugin: ObsidianPlugin? = ObsidianPlugin()
        plugin?.activate(host: host)

        await eventBus.emit(.transcriptionCompleted(TranscriptionCompletedPayload(
            timestamp: timestamp,
            rawText: "Initial raw text",
            finalText: "Initial final text",
            language: "en",
            engineUsed: "parakeet",
            modelUsed: "TDT",
            durationSeconds: 4,
            appName: "Notes",
            bundleIdentifier: "com.apple.Notes",
            ruleName: nil
        )))

        let folderURL = vaultURL.appendingPathComponent("Captured", isDirectory: true)
        let initialFiles = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
        let noteURL = try XCTUnwrap(initialFiles.first)
        XCTAssertEqual(initialFiles.count, 1)
        XCTAssertTrue(try String(contentsOf: noteURL, encoding: .utf8).contains("Initial final text"))

        plugin?.deactivate()
        plugin = ObsidianPlugin()
        plugin?.activate(host: host)

        await eventBus.emit(try Self.historyUpdateEvent(
            id: id,
            timestamp: timestamp,
            rawText: "Initial raw text",
            finalText: "Corrected final text",
            language: "en",
            engineUsed: "parakeet",
            modelUsed: "TDT",
            durationSeconds: 4,
            appName: "Notes",
            bundleIdentifier: "com.apple.Notes",
            pipelineSteps: []
        ))

        let updatedFiles = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
        XCTAssertEqual(updatedFiles, initialFiles)
        let updatedContent = try String(contentsOf: noteURL, encoding: .utf8)
        XCTAssertTrue(updatedContent.contains("Corrected final text"))
        XCTAssertFalse(updatedContent.contains("Initial final text"))
        plugin?.deactivate()
    }

    /// Recordings can be exported without dictations (#1083). A calendar recording keeps
    /// the Recorder's Markdown, gains the recording, its word timestamps and the
    /// configured tags, and a retranscription updates it.
    func testAutoExportSavesRecorderTranscriptsWithoutDictations() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultRecorder")
        let recordingsURL = try Self.makeTemporaryDirectory(prefix: "ObsidianRecordings")
        defer {
            try? FileManager.default.removeItem(at: vaultURL)
            try? FileManager.default.removeItem(at: recordingsURL)
        }
        let audioURL = recordingsURL.appendingPathComponent("2026-10-22 11-44 Weekly sync.m4a")
        let markdownURL = recordingsURL.appendingPathComponent("2026-10-22 11-44 Weekly sync.transcript.md")
        try "---\ntitle: \"Weekly sync\"\nattendees:\n  - \"Wijtze\"\n---\n\n# Weekly sync\n\nFirst take\n"
            .write(to: markdownURL, atomically: true, encoding: .utf8)
        let timestampsURL = recordingsURL.appendingPathComponent("2026-10-22 11-44 Weekly sync.timestamps.json")
        try Data("{}".utf8).write(to: timestampsURL)
        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: [
                "vaultPath": vaultURL.path,
                "subfolder": "Meetings",
                "frontmatterEnabled": true,
                "frontmatterTags": ["meeting"],
                "autoExportEnabled": true,
                "exportDictations": false,
                "exportRecordings": true,
                "liveSyncEnabled": true,
            ],
            eventBus: eventBus
        )
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        await eventBus.emit(.transcriptionCompleted(TranscriptionCompletedPayload(
            timestamp: Date(),
            rawText: "A dictation",
            finalText: "A dictation",
            language: "en",
            engineUsed: "parakeet",
            modelUsed: nil,
            durationSeconds: 2,
            appName: "Notes",
            bundleIdentifier: "com.apple.Notes",
            ruleName: nil
        )))
        let recordingID = UUID()
        func ready(_ text: String, at completedAt: Date = Date()) -> TypeWhisperEvent {
            .recorderTranscriptReady(RecorderTranscriptReadyPayload(
                recordingID: recordingID,
                completedAt: completedAt,
                text: text,
                audioFilePath: audioURL.path,
                transcriptFilePath: recordingsURL.appendingPathComponent("2026-10-22 11-44 Weekly sync.txt").path,
                markdownFilePath: markdownURL.path
            ))
        }
        await eventBus.emit(ready("First take"))

        let folderURL = vaultURL.appendingPathComponent("Meetings", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.map(\.lastPathComponent), ["2026-10-22 11-44 Weekly sync.md"], "Dictations stay out")
        let note = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertTrue(note.hasPrefix(
            "---\ntitle: \"Weekly sync\"\nattendees:\n  - \"Wijtze\"\n"
                + "audio: \"\(audioURL.path)\"\ntimestamps: \"\(timestampsURL.path)\"\n"
                + "tags:\n  - \"meeting\"\n---\n"
        ), note)
        XCTAssertTrue(note.contains("First take"))

        try "---\ntitle: \"Weekly sync\"\n---\n\n# Weekly sync\n\nSecond take\n"
            .write(to: markdownURL, atomically: true, encoding: .utf8)
        await eventBus.emit(ready("Second take"))

        let updated = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
        XCTAssertEqual(updated.map(\.lastPathComponent), ["2026-10-22 11-44 Weekly sync.md"])
        let updatedNote = try String(contentsOf: updated[0], encoding: .utf8)
        XCTAssertTrue(updatedNote.contains("Second take"))
        XCTAssertFalse(updatedNote.contains("First take"))

        // A completion that arrives late but is older leaves the newer note alone.
        try "---\ntitle: \"Weekly sync\"\n---\n\nStale take\n".write(to: markdownURL, atomically: true, encoding: .utf8)
        await eventBus.emit(ready("Stale take", at: Date(timeIntervalSinceNow: -3600)))
        XCTAssertTrue(try String(contentsOf: updated[0], encoding: .utf8).contains("Second take"))
    }

    /// A calendar recording with speaker detection keeps the Recorder's frontmatter and
    /// title; who said what replaces the plain text below them.
    func testCalendarRecordingNoteShowsSpeakersBelowTheTitle() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultSpeakers")
        let recordingsURL = try Self.makeTemporaryDirectory(prefix: "ObsidianRecordingsSpeakers")
        defer {
            try? FileManager.default.removeItem(at: vaultURL)
            try? FileManager.default.removeItem(at: recordingsURL)
        }
        let audioURL = recordingsURL.appendingPathComponent("Weekly sync.m4a")
        let markdownURL = recordingsURL.appendingPathComponent("Weekly sync.transcript.md")
        try "---\ntitle: \"Weekly sync\"\nattendees:\n  - \"Wijtze\"\n---\n\n# Weekly sync\n\nHello everyone. Let's start. Thanks. Sure. Bye.\n"
            .write(to: markdownURL, atomically: true, encoding: .utf8)
        let (plugin, eventBus) = try Self.activateRecorderExport(vaultURL: vaultURL, defaults: ["frontmatterTags": ["meeting"]])
        defer { plugin.deactivate() }

        await eventBus.emit(.recorderTranscriptReady(RecorderTranscriptReadyPayload(
            recordingID: UUID(),
            text: "Hello everyone. Let's start. Thanks. Sure. Bye.",
            audioFilePath: audioURL.path,
            transcriptFilePath: recordingsURL.appendingPathComponent("Weekly sync.txt").path,
            markdownFilePath: markdownURL.path,
            speakerState: "ready",
            speakers: [
                RecorderSpeaker(id: "S1", name: "Marco", isMe: true),
                RecorderSpeaker(id: "S2", name: "Speaker 2", suggestedName: "Anna"),
            ],
            speakerSegments: [
                RecorderSpeakerSegment(start: 0, end: 2, speaker: "S1", text: "Hello everyone."),
                RecorderSpeakerSegment(start: 2.5, end: 4, speaker: "S1", text: "Let's start."),
                RecorderSpeakerSegment(start: 12.4, end: 14, speaker: "S2", text: "Thanks."),
                RecorderSpeakerSegment(start: 14, end: 15, speaker: nil, text: "Sure."),
                RecorderSpeakerSegment(start: 16, end: 17, speaker: "S2", text: " "),
                RecorderSpeakerSegment(start: 3725.9, end: 3727, speaker: "S1", text: "Bye."),
            ]
        )))

        let note = try String(contentsOf: vaultURL.appendingPathComponent("Weekly sync.md"), encoding: .utf8)
        let speaker2 = RecordingSpeakers.name(of: "S2", in: [])
        XCTAssertEqual(note, """
        ---
        title: "Weekly sync"
        attendees:
          - "Wijtze"
        audio: "\(audioURL.path)"
        speakers:
          - "Marco"
          - "\(speaker2)"
        tags:
          - "meeting"
        ---

        # Weekly sync

        **Marco** (0:00)

        Hello everyone. Let's start.

        **\(speaker2)** (0:12)

        Thanks. Sure.

        **Marco** (1:02:05)

        Bye.

        """)
        XCTAssertFalse(note.contains("Anna"), "A name a voice profile only suggested is a guess, never the speaker's name")
    }

    /// Other recordings show the speakers through the note template: `{{TRANSCRIPT}}`
    /// with speakers, `{{RAW_TRANSCRIPT}}` without, `{{SPEAKERS}}` as a list. The note is
    /// dated when the recording started.
    func testRecordingNoteTemplateShowsSpeakersWithoutSuggestedNames() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultTemplateSpeakers")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(vaultURL: vaultURL, defaults: [
            "frontmatterTags": [String](),
            "noteTemplate": "Speakers: {{SPEAKERS}}\n\n{{TRANSCRIPT}}\n\n## Plain\n\n{{RAW_TRANSCRIPT}}",
        ])
        defer { plugin.deactivate() }
        let audioPath = vaultURL.appendingPathComponent("Recordings/Call.m4a").path
        let recordedAt = Date(timeIntervalSince1970: 1_790_000_000)

        await eventBus.emit(.recorderTranscriptReady(RecorderTranscriptReadyPayload(
            recordingID: UUID(),
            completedAt: recordedAt.addingTimeInterval(7200),
            text: "Can you hear me? Yes, loud and clear. Let's go.",
            audioFilePath: audioPath,
            transcriptFilePath: vaultURL.appendingPathComponent("Recordings/Call.txt").path,
            recordedAt: recordedAt,
            durationSeconds: 75,
            speakerState: "ready",
            speakers: [
                RecorderSpeaker(id: "S1", name: "Speaker 1", suggestedName: "Anna"),
                RecorderSpeaker(id: "S2", name: "Marco", isMe: true),
            ],
            speakerSegments: [
                RecorderSpeakerSegment(start: 0, end: 3, speaker: "S1", text: "Can you hear me?"),
                RecorderSpeakerSegment(start: 4, end: 6, speaker: "S2", text: "Yes, loud and clear."),
                RecorderSpeakerSegment(start: 7, end: 8, speaker: "S2", text: "Let's go."),
            ]
        )))

        let note = try String(contentsOf: vaultURL.appendingPathComponent("Call.md"), encoding: .utf8)
        let speaker1 = RecordingSpeakers.name(of: "S1", in: [])
        XCTAssertEqual(note, """
        ---
        date: \(ISO8601DateFormatter().string(from: recordedAt))
        audio: "\(audioPath)"
        app: "Recorder"
        duration: 75.0
        words: 10
        speakers:
          - "\(speaker1)"
          - "Marco"
        ---

        Speakers: \(speaker1), Marco

        **\(speaker1)** (0:00)

        Can you hear me?

        **Marco** (0:04)

        Yes, loud and clear. Let's go.

        ## Plain

        Can you hear me? Yes, loud and clear. Let's go.
        """)
        XCTAssertFalse(note.contains("Anna"), "A name a voice profile only suggested is a guess, never the speaker's name")
    }

    /// Without speakers, from a recording without speaker detection or one where it
    /// failed, the note keeps the plain transcript.
    func testRecordingNoteWithoutSpeakerDetectionStaysPlain() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultNoSpeakers")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(vaultURL: vaultURL)
        defer { plugin.deactivate() }
        let completedAt = Date(timeIntervalSince1970: 1_790_000_000)

        for (name, speakerState) in [("Memo", nil), ("Failed", "failed")] as [(String, String?)] {
            await eventBus.emit(.recorderTranscriptReady(RecorderTranscriptReadyPayload(
                recordingID: UUID(),
                completedAt: completedAt,
                text: "Just plain text",
                audioFilePath: "/Recordings/\(name).m4a",
                transcriptFilePath: "/Recordings/\(name).txt",
                speakerState: speakerState
            )))
            let note = try String(contentsOf: vaultURL.appendingPathComponent("\(name).md"), encoding: .utf8)
            XCTAssertEqual(note, """
            ---
            date: \(ISO8601DateFormatter().string(from: completedAt))
            audio: "/Recordings/\(name).m4a"
            app: "Recorder"
            words: 3
            tags:
              - "typewhisper"
            ---

            Just plain text
            """, name)
        }
    }

    /// Renaming a speaker in TypeWhisper replaces the note exported for the recording;
    /// a recording without such a note gets none.
    func testSpeakerChangeUpdatesTheExportedNoteOnly() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultSpeakerUpdate")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(
            vaultURL: vaultURL,
            defaults: ["frontmatterEnabled": false, "noteTemplate": "{{TRANSCRIPT}}", "liveSyncEnabled": true]
        )
        defer { plugin.deactivate() }
        let recordingID = UUID()
        func payload(_ name: String, at completedAt: Date, recordingID: UUID = recordingID) -> RecorderTranscriptReadyPayload {
            RecorderTranscriptReadyPayload(
                recordingID: recordingID,
                completedAt: completedAt,
                text: "Hello. Hi.",
                audioFilePath: "/Recordings/Call.m4a",
                transcriptFilePath: "/Recordings/Call.txt",
                speakerState: "ready",
                speakers: [RecorderSpeaker(id: "S1", name: "Anna"), RecorderSpeaker(id: "S2", name: name)],
                speakerSegments: [
                    RecorderSpeakerSegment(start: 0, end: 1, speaker: "S1", text: "Hello."),
                    RecorderSpeakerSegment(start: 1, end: 2, speaker: "S2", text: "Hi."),
                ]
            )
        }
        let start = Date(timeIntervalSince1970: 1_790_000_000)

        await eventBus.emit(.recorderTranscriptUpdated(payload("Ben", at: start, recordingID: UUID())))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), [])

        await eventBus.emit(.recorderTranscriptReady(payload("Speaker 2", at: start)))
        await eventBus.emit(.recorderTranscriptUpdated(payload("Ben", at: start.addingTimeInterval(60))))
        // A change that arrives late but is older leaves the newer note alone.
        await eventBus.emit(.recorderTranscriptUpdated(payload("Bent", at: start.addingTimeInterval(30))))

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), ["Call.md"])
        XCTAssertEqual(
            try String(contentsOf: vaultURL.appendingPathComponent("Call.md"), encoding: .utf8),
            "**Anna** (0:00)\n\nHello.\n\n**Ben** (0:01)\n\nHi."
        )
    }

    /// When the Recorder's Markdown of a calendar recording cannot be read, the note
    /// gets the same layout from the event's calendar data.
    func testCalendarRecordingNoteWithoutRecorderMarkdownKeepsTheMeeting() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultCalendarFallback")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(vaultURL: vaultURL, defaults: ["frontmatterTags": ["meeting"]])
        defer { plugin.deactivate() }
        let start = Date(timeIntervalSince1970: 1_790_000_000)

        await eventBus.emit(.recorderTranscriptReady(RecorderTranscriptReadyPayload(
            recordingID: UUID(),
            text: "Plain text",
            audioFilePath: "/Recordings/Design review.m4a",
            transcriptFilePath: "/Recordings/Design review.txt",
            markdownFilePath: "/Recordings/Missing.transcript.md",
            calendarEvent: RecorderCalendarEvent(
                title: "Design  review",
                start: start,
                end: start.addingTimeInterval(1800),
                location: "Room 4",
                organizer: RecorderCalendarParticipant(name: "Wijtze", email: "w@example.com", status: "accepted"),
                attendees: [
                    RecorderCalendarParticipant(name: "Marco", status: "accepted", isCurrentUser: true),
                    RecorderCalendarParticipant(email: "anna@example.com", status: "tentative"),
                ]
            )
        )))

        let note = try String(contentsOf: vaultURL.appendingPathComponent("Design review.md"), encoding: .utf8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let startDate = formatter.string(from: start)
        XCTAssertEqual(note, """
        ---
        type: "meeting-transcript"
        title: "Design  review"
        date: \(startDate.prefix(10))
        startDate: \(startDate)
        endDate: \(formatter.string(from: start.addingTimeInterval(1800)))
        timeZone: "\(TimeZone.current.identifier)"
        location: "Room 4"
        organizer: "Wijtze <w@example.com> (accepted)"
        attendees:
          - "Marco (accepted, current-user)"
          - "anna@example.com (tentative)"
        audio: "/Recordings/Design review.m4a"
        tags:
          - "meeting"
        ---

        # Design review

        Plain text

        """)
    }

    /// Without a template of its own, a recording's note is named like its audio file.
    func testRecordingNoteNameDefaultsToTheAudioFileName() async throws {
        for template in [nil, "", "  "] as [String?] {
            let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultRecordingName")
            defer { try? FileManager.default.removeItem(at: vaultURL) }
            let (plugin, eventBus) = try Self.activateRecorderExport(
                vaultURL: vaultURL,
                defaults: template.map { ["recordingFilenameTemplate": $0] } ?? [:]
            )
            defer { plugin.deactivate() }

            await eventBus.emit(.recorderTranscriptReady(Self.recordingPayload(
                audioName: "20261216 - Weekly sync",
                recordedAt: Self.localDate(hour: 11, minute: 0),
                meetingTitle: "Weekly sync"
            )))

            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: vaultURL.path),
                ["20261216 - Weekly sync.md"],
                "Template \(String(describing: template))"
            )
        }
    }

    /// With date, time and title in the template, two meetings of the same title on one
    /// day get notes that tell them apart.
    func testRecordingNoteTemplateNamesNotesByStartTimeAndTitle() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultRecordingTemplate")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(
            vaultURL: vaultURL,
            defaults: ["recordingFilenameTemplate": "{{DATE}} {{TIME}} - {{TITLE}}"]
        )
        defer { plugin.deactivate() }

        await eventBus.emit(.recorderTranscriptReady(Self.recordingPayload(
            audioName: "20261216 - Weekly sync",
            recordedAt: Self.localDate(hour: 11, minute: 0),
            meetingTitle: "Weekly  sync"
        )))
        await eventBus.emit(.recorderTranscriptReady(Self.recordingPayload(
            audioName: "20261216 - Weekly sync 2",
            recordedAt: Self.localDate(hour: 14, minute: 30),
            meetingTitle: "Weekly sync"
        )))
        // Without a meeting, the title is the audio file's name without its date.
        await eventBus.emit(.recorderTranscriptReady(Self.recordingPayload(
            audioName: "20261216 - Recording",
            recordedAt: Self.localDate(hour: 16, minute: 5)
        )))

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: vaultURL.path).sorted(),
            [
                "2026-12-16 11-00-00 - Weekly sync.md",
                "2026-12-16 14-30-00 - Weekly sync.md",
                "2026-12-16 16-05-00 - Recording.md",
            ]
        )
    }

    /// The name is chosen when the note is created: with Live Sync, a new transcription
    /// or a speaker change after the template changed keeps updating the same note.
    func testLiveSyncKeepsTheRecordingNotePathAfterTheTemplateChanges() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultRecordingRename")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: [
                "vaultPath": vaultURL.path,
                "subfolder": "",
                "frontmatterEnabled": false,
                "autoExportEnabled": true,
                "exportDictations": false,
                "exportRecordings": true,
                "liveSyncEnabled": true,
                "recordingFilenameTemplate": "{{DATE}} {{TIME}} - {{TITLE}}",
            ],
            eventBus: eventBus
        )
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let recordingID = UUID()
        let start = Self.localDate(hour: 11, minute: 0)
        func payload(_ text: String, completedAfter seconds: TimeInterval) -> RecorderTranscriptReadyPayload {
            Self.recordingPayload(
                recordingID: recordingID,
                completedAt: start.addingTimeInterval(3600 + seconds),
                text: text,
                audioName: "20261216 - Weekly sync",
                recordedAt: start,
                meetingTitle: "Weekly sync"
            )
        }

        await eventBus.emit(.recorderTranscriptReady(payload("First take", completedAfter: 0)))
        plugin.deactivate()
        host.setUserDefault("{{TITLE}} {{TIME}}", forKey: "recordingFilenameTemplate")
        plugin.activate(host: host)
        await eventBus.emit(.recorderTranscriptReady(payload("Second take", completedAfter: 60)))
        await eventBus.emit(.recorderTranscriptUpdated(payload("Third take", completedAfter: 120)))

        let noteName = "2026-12-16 11-00-00 - Weekly sync.md"
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), [noteName])
        XCTAssertTrue(
            try String(contentsOf: vaultURL.appendingPathComponent(noteName), encoding: .utf8).contains("Third take")
        )
    }

    func testRecorderDatePrefixIsRemovedOnlyInFrontOfAName() {
        XCTAssertEqual(ObsidianPlugin.removingRecorderDatePrefix(from: "20261216 - Weekly sync"), "Weekly sync")
        XCTAssertEqual(ObsidianPlugin.removingRecorderDatePrefix(from: "20261216 - "), "20261216 - ")
        XCTAssertEqual(ObsidianPlugin.removingRecorderDatePrefix(from: "Call 20261216 - x"), "Call 20261216 - x")
    }

    /// A meeting set after the recording renames its note: to the template's name, or
    /// without one to `yyyyMMdd - <meeting>`, as the Recorder names a meeting's audio file.
    /// Removing the meeting again gives the note the audio file's name back.
    func testMeetingSetLaterRenamesTheRecordingNote() async throws {
        let cases: [(template: String?, beforeName: String, afterName: String)] = [
            ("{{DATE}} {{TIME}} - {{TITLE}}", "2026-12-16 11-00-00 - Recording.md", "2026-12-16 11-00-00 - Weekly sync.md"),
            (nil, "20261216 - Recording.md", "20261216 - Weekly sync.md"),
        ]
        for testCase in cases {
            let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultMeetingRename")
            defer { try? FileManager.default.removeItem(at: vaultURL) }
            let (plugin, eventBus) = try Self.activateRecorderExport(
                vaultURL: vaultURL,
                defaults: ["frontmatterEnabled": false, "noteTemplate": "{{TRANSCRIPT}}"]
                    .merging(testCase.template.map { ["recordingFilenameTemplate": $0] } ?? [:]) { $1 }
            )
            defer { plugin.deactivate() }
            let recordingID = UUID()
            let start = Self.localDate(hour: 11, minute: 0)
            func payload(_ text: String, after seconds: TimeInterval, meeting: String?) -> RecorderTranscriptReadyPayload {
                Self.recordingPayload(
                    recordingID: recordingID,
                    completedAt: start.addingTimeInterval(3600 + seconds),
                    text: text,
                    audioName: "20261216 - Recording",
                    recordedAt: start,
                    meetingTitle: meeting
                )
            }
            let message = "Template \(String(describing: testCase.template))"

            await eventBus.emit(.recorderTranscriptReady(payload("First", after: 0, meeting: nil)))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), [testCase.beforeName], message)

            await eventBus.emit(.recorderTranscriptUpdated(payload("Second", after: 60, meeting: "Weekly  sync")))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), [testCase.afterName], message)
            XCTAssertTrue(
                try String(contentsOf: vaultURL.appendingPathComponent(testCase.afterName), encoding: .utf8).contains("Second"),
                message
            )

            // A new transcription of the same meeting keeps the name.
            await eventBus.emit(.recorderTranscriptReady(payload("Third", after: 120, meeting: "Weekly sync")))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), [testCase.afterName], message)
            XCTAssertTrue(
                try String(contentsOf: vaultURL.appendingPathComponent(testCase.afterName), encoding: .utf8).contains("Third"),
                message
            )

            await eventBus.emit(.recorderTranscriptUpdated(payload("Fourth", after: 180, meeting: nil)))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), [testCase.beforeName], message)
        }
    }

    /// A note the user renamed in Obsidian keeps its name and, as before, gets no update;
    /// a new transcription saves a new note, named like the audio file.
    func testMeetingChangeLeavesANoteRenamedInObsidianAlone() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultMeetingRenamedByUser")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(
            vaultURL: vaultURL,
            defaults: ["frontmatterEnabled": false, "noteTemplate": "{{TRANSCRIPT}}"]
        )
        defer { plugin.deactivate() }
        let recordingID = UUID()
        let start = Self.localDate(hour: 11, minute: 0)
        func payload(_ text: String, after seconds: TimeInterval, meeting: String?) -> RecorderTranscriptReadyPayload {
            Self.recordingPayload(
                recordingID: recordingID,
                completedAt: start.addingTimeInterval(3600 + seconds),
                text: text,
                audioName: "20261216 - Recording",
                recordedAt: start,
                meetingTitle: meeting
            )
        }

        await eventBus.emit(.recorderTranscriptReady(payload("First", after: 0, meeting: nil)))
        try FileManager.default.moveItem(
            at: vaultURL.appendingPathComponent("20261216 - Recording.md"),
            to: vaultURL.appendingPathComponent("My call.md")
        )
        await eventBus.emit(.recorderTranscriptUpdated(payload("Second", after: 60, meeting: "Weekly sync")))

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), ["My call.md"])
        XCTAssertEqual(try String(contentsOf: vaultURL.appendingPathComponent("My call.md"), encoding: .utf8), "First")

        await eventBus.emit(.recorderTranscriptReady(payload("Third", after: 120, meeting: "Weekly sync")))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: vaultURL.path).sorted(),
            ["20261216 - Recording.md", "My call.md"]
        )
        XCTAssertEqual(try String(contentsOf: vaultURL.appendingPathComponent("My call.md"), encoding: .utf8), "First")
    }

    /// A renamed note takes a number when another note already has its new name.
    func testMeetingRenameKeepsAnotherNoteOfTheSameName() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultMeetingRenameCollision")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(
            vaultURL: vaultURL,
            defaults: ["frontmatterEnabled": false, "noteTemplate": "{{TRANSCRIPT}}"]
        )
        defer { plugin.deactivate() }
        try "Earlier meeting".write(
            to: vaultURL.appendingPathComponent("20261216 - Weekly sync.md"),
            atomically: true,
            encoding: .utf8
        )
        let recordingID = UUID()
        let start = Self.localDate(hour: 11, minute: 0)

        await eventBus.emit(.recorderTranscriptReady(Self.recordingPayload(
            recordingID: recordingID, completedAt: start, text: "First",
            audioName: "20261216 - Recording", recordedAt: start
        )))
        await eventBus.emit(.recorderTranscriptUpdated(Self.recordingPayload(
            recordingID: recordingID, completedAt: start.addingTimeInterval(60), text: "Second",
            audioName: "20261216 - Recording", recordedAt: start, meetingTitle: "Weekly sync"
        )))

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: vaultURL.path).sorted(),
            ["20261216 - Weekly sync 1.md", "20261216 - Weekly sync.md"]
        )
        XCTAssertEqual(
            try String(contentsOf: vaultURL.appendingPathComponent("20261216 - Weekly sync.md"), encoding: .utf8),
            "Earlier meeting"
        )
        XCTAssertTrue(
            try String(contentsOf: vaultURL.appendingPathComponent("20261216 - Weekly sync 1.md"), encoding: .utf8)
                .contains("Second")
        )
    }

    /// A note saved before the plugin kept its meeting is still updated; it is renamed
    /// from the next meeting change on.
    func testRecorderNotesSavedBeforeMeetingsWereKeptStillDecode() async throws {
        struct OldRecorderNoteEntry: Encodable {
            let path: String
            let completedAt: Date
        }
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultOldRecorderNotes")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let recordingID = UUID()
        let start = Self.localDate(hour: 11, minute: 0)
        let notePath = vaultURL.appendingPathComponent("20261216 - Recording.md").path
        try "Old".write(toFile: notePath, atomically: true, encoding: .utf8)
        let stored = try JSONEncoder().encode([
            recordingID.uuidString: OldRecorderNoteEntry(path: notePath, completedAt: start),
        ])
        let (plugin, eventBus) = try Self.activateRecorderExport(
            vaultURL: vaultURL,
            defaults: ["frontmatterEnabled": false, "noteTemplate": "{{TRANSCRIPT}}", "recorderNotes": stored]
        )
        defer { plugin.deactivate() }
        func payload(_ text: String, after seconds: TimeInterval, meeting: String) -> RecorderTranscriptReadyPayload {
            Self.recordingPayload(
                recordingID: recordingID,
                completedAt: start.addingTimeInterval(seconds),
                text: text,
                audioName: "20261216 - Recording",
                recordedAt: start,
                meetingTitle: meeting
            )
        }

        await eventBus.emit(.recorderTranscriptUpdated(payload("Updated", after: 60, meeting: "Weekly sync")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), ["20261216 - Recording.md"])
        XCTAssertTrue(try String(contentsOfFile: notePath, encoding: .utf8).contains("Updated"))

        await eventBus.emit(.recorderTranscriptUpdated(payload("Renamed", after: 120, meeting: "Design review")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), ["20261216 - Design review.md"])
    }

    /// A meeting title is used as it is, also when it looks like a placeholder, and a long
    /// one is shortened to a name the file system accepts.
    func testRecordingNoteNameKeepsPlaceholdersInTitlesAndFitsLongTitles() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultRecordingTitles")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(
            vaultURL: vaultURL,
            defaults: ["recordingFilenameTemplate": "{{TITLE}}"]
        )
        defer { plugin.deactivate() }
        let start = Self.localDate(hour: 11, minute: 0)

        await eventBus.emit(.recorderTranscriptReady(Self.recordingPayload(
            audioName: "20261216 - Review", recordedAt: start, meetingTitle: "Review {{title}} {{DATE}}"
        )))
        await eventBus.emit(.recorderTranscriptReady(Self.recordingPayload(
            audioName: "20261216 - Long", recordedAt: start, meetingTitle: String(repeating: "Überlänge ", count: 40)
        )))

        let names = try FileManager.default.contentsOfDirectory(atPath: vaultURL.path)
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names.contains("Review {{title}} {{DATE}}.md"), "\(names)")
        let longName = try XCTUnwrap(names.first { $0.hasPrefix("Überlänge") })
        XCTAssertLessThanOrEqual(longName.decomposedStringWithCanonicalMapping.utf8.count, 255)
    }

    /// Obsidian hides a file whose name starts with a dot and does not open it as a note.
    func testRecordingNoteNameDropsLeadingDots() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultRecordingDots")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let (plugin, eventBus) = try Self.activateRecorderExport(
            vaultURL: vaultURL,
            defaults: ["recordingFilenameTemplate": "{{TITLE}}"]
        )
        defer { plugin.deactivate() }

        await eventBus.emit(.recorderTranscriptReady(Self.recordingPayload(
            audioName: "20261216 - NET planning",
            recordedAt: Self.localDate(hour: 11, minute: 0),
            meetingTitle: "..NET planning"
        )))

        let names = try FileManager.default.contentsOfDirectory(atPath: vaultURL.path)
        XCTAssertEqual(names, ["NET planning.md"])
        XCTAssertEqual(ObsidianPlugin.cappedNoteName(". .hidden"), "hidden")
    }

    func testWorkflowActionLiveSyncPersistsMappingWithoutDuplicateAutoExport() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultWorkflowLiveSync")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let id = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!
        let timestamp = Date()
        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: [
                "vaultPath": vaultURL.path,
                "subfolder": "Captured",
                "filenameTemplate": "{{DATE}} {{TIME}}",
                "noteTemplate": "{{TRANSCRIPT}}\n\nEngine: {{ENGINE}}\nProcessing: {{PROCESSING}}",
                "frontmatterEnabled": true,
                "autoExportEnabled": true,
                "liveSyncEnabled": true,
            ],
            eventBus: eventBus
        )
        var plugin: ObsidianPlugin? = ObsidianPlugin()
        plugin?.activate(host: host)

        let result = try await plugin?.execute(
            input: "Workflow result",
            context: ActionContext(
                appName: "Notes",
                language: "en",
                originalText: "Raw workflow text"
            )
        )
        XCTAssertEqual(result?.success, true)

        await eventBus.emit(.transcriptionCompleted(TranscriptionCompletedPayload(
            timestamp: timestamp,
            rawText: "Raw workflow text",
            finalText: "Workflow result",
            language: "en",
            engineUsed: "parakeet",
            modelUsed: "TDT",
            durationSeconds: 4,
            appName: "Notes",
            ruleName: nil
        )))

        let folderURL = vaultURL.appendingPathComponent("Captured", isDirectory: true)
        let initialFiles = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
        let noteURL = try XCTUnwrap(initialFiles.first)
        XCTAssertEqual(initialFiles.count, 1)
        let initialContent = try String(contentsOf: noteURL, encoding: .utf8)
        XCTAssertTrue(initialContent.contains("Engine: parakeet"))

        plugin?.deactivate()
        plugin = ObsidianPlugin()
        plugin?.activate(host: host)
        await eventBus.emit(try Self.historyUpdateEvent(
            id: id,
            timestamp: timestamp,
            rawText: "Raw workflow text",
            finalText: "Corrected workflow result",
            language: "en",
            engineUsed: "parakeet",
            modelUsed: "TDT",
            durationSeconds: 4,
            appName: "Notes",
            bundleIdentifier: nil,
            pipelineSteps: ["Cleanup"]
        ))

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil),
            initialFiles
        )
        let updatedContent = try String(contentsOf: noteURL, encoding: .utf8)
        XCTAssertTrue(updatedContent.contains("Corrected workflow result"))
        XCTAssertTrue(updatedContent.contains("Processing: Cleanup"))
        plugin?.deactivate()
    }

    func testAutoExportDailyNoteAppendsTranscriptions() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultDaily")
        defer { try? FileManager.default.removeItem(at: vaultURL) }

        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: [
                "vaultPath": vaultURL.path,
                "dailyNoteEnabled": true,
                "autoExportEnabled": true,
            ],
            eventBus: eventBus
        )
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        await eventBus.emit(
            .transcriptionCompleted(
                TranscriptionCompletedPayload(
                    rawText: "First",
                    finalText: "First entry",
                    engineUsed: "test",
                    durationSeconds: 1,
                    appName: "Notes",
                    ruleName: nil
                )
            )
        )
        await eventBus.emit(
            .transcriptionCompleted(
                TranscriptionCompletedPayload(
                    rawText: "Second",
                    finalText: "Second entry",
                    engineUsed: "test",
                    durationSeconds: 1,
                    appName: "Notes",
                    ruleName: nil
                )
            )
        )

        let files = try FileManager.default.contentsOfDirectory(
            at: vaultURL.appendingPathComponent("TypeWhisper", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(files.count, 1)

        let content = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertTrue(content.contains("First entry"))
        XCTAssertTrue(content.contains("Second entry"))
        XCTAssertTrue(content.contains("---\n\n## "), "The default timestamp-section format should remain unchanged.")
        XCTAssertNotNil(
            content.range(of: #"## \d{2}:\d{2}"#, options: .regularExpression),
            "The default timestamp should retain the legacy HH:mm format."
        )
    }

    func testDailyNoteUsesCustomAppendTemplate() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultCustomAppend")
        defer { try? FileManager.default.removeItem(at: vaultURL) }

        let host = try PluginTestHostServices(defaults: [
            "vaultPath": vaultURL.path,
            "dailyNoteEnabled": true,
            "dailyNoteAppendTemplate": "- {{TEXT}} ({{APP}} / {{LANGUAGE}} / {{URL}})",
            "frontmatterEnabled": false,
        ])
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        for text in ["First note", "Second note"] {
            let result = try await plugin.execute(
                input: text,
                context: ActionContext(
                    appName: "Notes",
                    url: "https://example.com",
                    language: "en",
                    originalText: text
                )
            )
            XCTAssertTrue(result.success)
        }

        let files = try FileManager.default.contentsOfDirectory(
            at: vaultURL.appendingPathComponent("TypeWhisper", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(files.count, 1)

        let content = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertEqual(content, "- First note (Notes / en / https://example.com)\n\n- Second note (Notes / en / https://example.com)")
    }

    func testAutoExportDailyNoteOmitsAppMetadataWhenFormatDoesNotContainApp() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultDailyNoApp")
        defer { try? FileManager.default.removeItem(at: vaultURL) }

        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: [
                "vaultPath": vaultURL.path,
                "dailyNoteEnabled": true,
                "dailyNoteFormat": "{{DATE}}", // No {{APP}}
                "frontmatterEnabled": true,
                "autoExportEnabled": true,
            ],
            eventBus: eventBus
        )
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        await eventBus.emit(
            .transcriptionCompleted(
                TranscriptionCompletedPayload(
                    rawText: "First",
                    finalText: "First entry",
                    language: "it",
                    engineUsed: "test",
                    durationSeconds: 1,
                    appName: "Brave Browser",
                    bundleIdentifier: "com.brave.Browser",
                    url: "https://example.com",
                    ruleName: nil
                )
            )
        )

        let files = try FileManager.default.contentsOfDirectory(
            at: vaultURL.appendingPathComponent("TypeWhisper", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(files.count, 1)

        let content = try String(contentsOf: files[0], encoding: .utf8)
        XCTAssertTrue(content.contains("---"))
        XCTAssertFalse(content.contains("app: \"Brave Browser\""))
        XCTAssertFalse(content.contains("bundleId: \"com.brave.Browser\""))
        XCTAssertFalse(content.contains("url: \"https://example.com\""))
        XCTAssertTrue(content.contains("language: \"it\""))
        XCTAssertTrue(content.contains("First entry"))
    }

    func testActivationPrunesExpiredEntriesAndCapsPersistentLiveSyncStore() throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultPruning")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let now = Date()
        let context: (Date) -> StoredNoteContext = { timestamp in
            StoredNoteContext(
                timestamp: timestamp,
                rawText: "Raw text",
                finalText: "Final text",
                appName: "Notes",
                bundleIdentifier: "com.apple.Notes",
                url: nil,
                language: "en",
                engineUsed: "test",
                modelUsed: nil,
                durationSeconds: 1,
                pipelineSteps: []
            )
        }
        var storedEntries: [String: StoredLiveSyncEntry] = [
            "expired": StoredLiveSyncEntry(
                path: vaultURL.appendingPathComponent("expired.md").path,
                context: context(now.addingTimeInterval(-31 * 24 * 60 * 60)),
                awaitingCompletion: false
            ),
        ]
        for index in 0...500 {
            let key = String(format: "recent-%03d", index)
            storedEntries[key] = StoredLiveSyncEntry(
                path: vaultURL.appendingPathComponent("\(key).md").path,
                context: context(now.addingTimeInterval(-TimeInterval(index))),
                awaitingCompletion: false
            )
        }

        let host = try PluginTestHostServices(defaults: [
            "vaultPath": vaultURL.path,
            "liveSyncEntries": try JSONEncoder().encode(storedEntries),
        ])
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        let persistedData = try XCTUnwrap(host.userDefault(forKey: "liveSyncEntries") as? Data)
        let persistedEntries = try JSONDecoder().decode([String: StoredLiveSyncEntry].self, from: persistedData)
        XCTAssertEqual(persistedEntries.count, 500)
        XCTAssertNil(persistedEntries["expired"])
        XCTAssertNotNil(persistedEntries["recent-000"])
        XCTAssertNil(persistedEntries["recent-500"])
        plugin.deactivate()
    }

    func testLiveSyncRejectsPersistedEntryThroughSymlinkOutsideConfiguredVault() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultContainment")
        let outsideURL = try Self.makeTemporaryDirectory(prefix: "ObsidianOutsideVault")
        defer {
            try? FileManager.default.removeItem(at: vaultURL)
            try? FileManager.default.removeItem(at: outsideURL)
        }
        let outsideNoteURL = outsideURL.appendingPathComponent("outside.md")
        try "Original outside content".write(to: outsideNoteURL, atomically: true, encoding: .utf8)
        let symlinkURL = vaultURL.appendingPathComponent("linked-outside", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideURL)
        let persistedNoteURL = symlinkURL.appendingPathComponent("outside.md")
        let timestamp = Date()
        let storedEntry = StoredLiveSyncEntry(
            path: persistedNoteURL.path,
            context: Self.storedNoteContext(timestamp: timestamp),
            awaitingCompletion: false
        )
        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: [
                "vaultPath": vaultURL.path,
                "liveSyncEnabled": true,
                "liveSyncEntries": try JSONEncoder().encode([
                    Self.liveSyncKey(for: timestamp): storedEntry,
                ]),
            ],
            eventBus: eventBus
        )
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        await eventBus.emit(try Self.historyUpdateEvent(
            id: UUID(),
            timestamp: timestamp,
            rawText: "Raw text",
            finalText: "Changed content",
            language: "en",
            engineUsed: "test",
            modelUsed: nil,
            durationSeconds: 1,
            appName: "Notes",
            bundleIdentifier: "com.apple.Notes",
            pipelineSteps: []
        ))

        XCTAssertEqual(try String(contentsOf: outsideNoteURL, encoding: .utf8), "Original outside content")
        let persistedData = try XCTUnwrap(host.userDefault(forKey: "liveSyncEntries") as? Data)
        XCTAssertTrue(try JSONDecoder().decode([String: StoredLiveSyncEntry].self, from: persistedData).isEmpty)
        plugin.deactivate()
    }

    func testDailyNoteModeIgnoresHistoryLiveSyncEvents() async throws {
        let vaultURL = try Self.makeTemporaryDirectory(prefix: "ObsidianVaultDailyGuard")
        defer { try? FileManager.default.removeItem(at: vaultURL) }
        let noteURL = vaultURL.appendingPathComponent("tracked.md")
        try "Original daily content".write(to: noteURL, atomically: true, encoding: .utf8)
        let timestamp = Date()
        let storedEntry = StoredLiveSyncEntry(
            path: noteURL.path,
            context: Self.storedNoteContext(timestamp: timestamp),
            awaitingCompletion: false
        )
        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: [
                "vaultPath": vaultURL.path,
                "dailyNoteEnabled": true,
                "liveSyncEnabled": true,
                "liveSyncEntries": try JSONEncoder().encode([
                    Self.liveSyncKey(for: timestamp): storedEntry,
                ]),
            ],
            eventBus: eventBus
        )
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)

        await eventBus.emit(try Self.historyUpdateEvent(
            id: UUID(),
            timestamp: timestamp,
            rawText: "Raw text",
            finalText: "Changed content",
            language: "en",
            engineUsed: "test",
            modelUsed: nil,
            durationSeconds: 1,
            appName: "Notes",
            bundleIdentifier: "com.apple.Notes",
            pipelineSteps: []
        ))

        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), "Original daily content")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: vaultURL.path), ["tracked.md"])
        plugin.deactivate()
    }

    func testActionNameMatchesWorkflowInstructionTarget() {
        let plugin = ObsidianPlugin()

        XCTAssertEqual(plugin.actionId, "obsidian-save-note")
        XCTAssertEqual(plugin.actionName, String(localized: "Save to Obsidian", bundle: .module))
        let instruction = Bundle.module.localizedString(forKey: Self.workflowInstructionHelp, value: nil, table: nil)
        XCTAssertTrue(instruction.contains(plugin.actionName))
    }

    func testSettingsCopyDescribesWorkflowActionTarget() throws {
        let source = try String(contentsOf: Self.pluginRoot.appendingPathComponent("ObsidianPlugin.swift"), encoding: .utf8)
        let catalog = try Self.loadStringCatalog()

        XCTAssertTrue(source.contains(Self.workflowInstructionTitle))
        XCTAssertTrue(source.contains("Create a Custom Workflow"))
        XCTAssertTrue(source.contains("Action Target"))
        XCTAssertTrue(source.contains("Save to Obsidian"))
        XCTAssertTrue(source.contains(Self.copyInstructionTitle))
        XCTAssertEqual(catalog.localizedValue(for: Self.workflowInstructionTitle), "Workflow-Anweisung")
        XCTAssertEqual(
            catalog.localizedValue(for: Self.workflowInstructionHelp),
            "Erstelle einen eigenen Workflow, füge dies in Anweisung ein und setze das Action-Ziel auf \"Save to Obsidian\"."
        )
        XCTAssertEqual(catalog.localizedValue(for: Self.copyInstructionTitle), "Anweisung kopieren")
    }

    func testSettingsCopyDoesNotReferenceLegacyPromptActionFlow() throws {
        let source = try String(contentsOf: Self.pluginRoot.appendingPathComponent("ObsidianPlugin.swift"), encoding: .utf8)
        let catalog = try String(contentsOf: Self.pluginRoot.appendingPathComponent("Localizable.xcstrings"), encoding: .utf8)
        let combinedCopy = source + "\n" + catalog

        for staleTerm in ["PromptAction", "Recommended Prompt", "Copy Prompt", "Create a new PromptAction"] {
            XCTAssertFalse(combinedCopy.contains(staleTerm), "\(staleTerm) should not appear in Obsidian settings copy")
        }
    }

    private static func historyUpdateEvent(
        id: UUID,
        timestamp: Date,
        rawText: String,
        finalText: String,
        language: String?,
        engineUsed: String,
        modelUsed: String?,
        durationSeconds: Double,
        appName: String?,
        bundleIdentifier: String?,
        url: String? = nil,
        pipelineSteps: [String]
    ) throws -> TypeWhisperEvent {
        let payload = HistorySyncPayload(
            id: id,
            rawText: rawText,
            finalText: finalText,
            language: language,
            engineUsed: engineUsed,
            modelUsed: modelUsed,
            durationSeconds: durationSeconds,
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            url: url,
            pipelineSteps: pipelineSteps
        )
        let message = try XCTUnwrap(String(data: JSONEncoder().encode(payload), encoding: .utf8))
        return .actionCompleted(ActionCompletedPayload(
            timestamp: timestamp,
            actionId: historySyncActionID,
            success: true,
            message: message,
            url: url,
            appName: appName,
            bundleIdentifier: bundleIdentifier
        ))
    }

    private static func storedNoteContext(timestamp: Date) -> StoredNoteContext {
        StoredNoteContext(
            timestamp: timestamp,
            rawText: "Raw text",
            finalText: "Final text",
            appName: "Notes",
            bundleIdentifier: "com.apple.Notes",
            url: nil,
            language: "en",
            engineUsed: "test",
            modelUsed: nil,
            durationSeconds: 1,
            pipelineSteps: []
        )
    }

    private static func liveSyncKey(for timestamp: Date) -> String {
        String(timestamp.timeIntervalSinceReferenceDate.bitPattern, radix: 16)
    }

    /// A plugin that saves Recorder transcripts to the root of the vault.
    private static func activateRecorderExport(
        vaultURL: URL,
        defaults: [String: Any] = [:]
    ) throws -> (ObsidianPlugin, PluginTestEventBus) {
        let eventBus = PluginTestEventBus()
        let host = try PluginTestHostServices(
            defaults: ([
                "vaultPath": vaultURL.path,
                "subfolder": "",
                "autoExportEnabled": true,
                "exportDictations": false,
                "exportRecordings": true,
            ] as [String: Any]).merging(defaults) { $1 },
            eventBus: eventBus
        )
        let plugin = ObsidianPlugin()
        plugin.activate(host: host)
        return (plugin, eventBus)
    }

    /// A recording of `/Recordings/<audioName>.m4a`, from the calendar when it has a meeting title.
    private static func recordingPayload(
        recordingID: UUID = UUID(),
        completedAt: Date = Date(),
        text: String = "Hello",
        audioName: String,
        recordedAt: Date,
        meetingTitle: String? = nil
    ) -> RecorderTranscriptReadyPayload {
        RecorderTranscriptReadyPayload(
            recordingID: recordingID,
            completedAt: completedAt,
            text: text,
            audioFilePath: "/Recordings/\(audioName).m4a",
            transcriptFilePath: "/Recordings/\(audioName).txt",
            recordedAt: recordedAt,
            calendarEvent: meetingTitle.map {
                RecorderCalendarEvent(title: $0, start: recordedAt, end: recordedAt.addingTimeInterval(1800))
            }
        )
    }

    /// 16 December 2026 at the given time in the Mac's time zone, which the note names use.
    private static func localDate(hour: Int, minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: hour, minute: minute))!
    }

    private static func makeTemporaryDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static var pluginRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func loadStringCatalog() throws -> StringCatalog {
        try JSONDecoder().decode(
            StringCatalog.self,
            from: Data(contentsOf: pluginRoot.appendingPathComponent("Localizable.xcstrings"))
        )
    }
}

private struct StringCatalog: Decodable {
    struct Entry: Decodable {
        let localizations: [String: Localization]?
    }

    struct Localization: Decodable {
        let stringUnit: StringUnit?
    }

    struct StringUnit: Decodable {
        let value: String
    }

    let strings: [String: Entry]

    func localizedValue(for key: String, language: String = "de") -> String? {
        strings[key]?.localizations?[language]?.stringUnit?.value
    }
}
