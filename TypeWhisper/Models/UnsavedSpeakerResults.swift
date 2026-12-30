import Foundation

/// One recording on the Speakers page: a file added there, a record, or both.
struct SpeakerRecordingItem: Identifiable {
    let id: UUID
    let file: FileTranscriptionViewModel.FileItem?
    let record: TranscriptionRecord?
}

/// The recordings on the Speakers page, split into the results that are gone when
/// TypeWhisper quits and those in History.
struct SpeakerRecordingList {
    private(set) var unsaved: [SpeakerRecordingItem] = []
    private(set) var saved: [SpeakerRecordingItem] = []

    /// Files come first, in queue order, then the other results, newest first. A file
    /// without a result yet is listed where its result will be, so its row stays in place.
    @MainActor
    init(
        files: [FileTranscriptionViewModel.FileItem],
        coordinator: SpeakerTranscriptCoordinator,
        savedRecords: [TranscriptionRecord],
        savesNewRecords: Bool
    ) {
        var claimed = Set<UUID>()
        for file in files {
            let record = file.historyRecordID.flatMap { coordinator.store(forRecordID: $0).record(withID: $0) }
            if let record { claimed.insert(record.id) }
            let item = SpeakerRecordingItem(id: file.id, file: file, record: record)
            if record.map({ coordinator.isUnsaved(recordID: $0.id) }) ?? !savesNewRecords {
                unsaved.append(item)
            } else {
                saved.append(item)
            }
        }
        func others(_ records: [TranscriptionRecord]) -> [SpeakerRecordingItem] {
            records
                .filter { !claimed.contains($0.id) }
                .map { SpeakerRecordingItem(id: $0.id, file: nil, record: $0) }
        }
        unsaved += others(coordinator.unsavedRecords)
        saved += others(savedRecords)
    }
}

/// Writes the unsaved results of the Speakers page into a folder, one file each.
@MainActor
enum UnsavedSpeakerResultsExporter {
    /// Writes each record and marks it as exported. A record whose speakers could not be
    /// detected is written as plain text, because the other formats need its speakers.
    /// Returns the titles of the results that could not be written.
    static func export(
        _ records: [TranscriptionRecord],
        format: SpeakerTranscriptExportFormat,
        to folder: URL,
        coordinator: SpeakerTranscriptCoordinator
    ) -> [String] {
        var failed: [String] = []
        for record in records {
            let title = title(of: record)
            let content: String
            let fileExtension: String
            if let transcript = record.speakerTranscript {
                content = SpeakerTranscriptExporter.content(
                    of: transcript,
                    names: record.speakerNames,
                    title: title,
                    format: format
                )
                fileExtension = format.fileExtension
            } else {
                content = record.finalText
                fileExtension = SpeakerTranscriptExportFormat.plainText.fileExtension
            }
            // Only a file's name has an extension; a recording may be called "Version 1.2".
            let name = record.source == .importedFile ? (title as NSString).deletingPathExtension : title
            let url = TranscriptExporter.writeNewFile(
                content,
                in: folder,
                baseName: CalendarMeetingRecordingFilename.sanitizedBaseName(name),
                fileExtension: fileExtension
            )
            if url == nil {
                failed.append(title)
            } else {
                coordinator.markExported(recordID: record.id)
            }
        }
        return failed
    }

    static func title(of record: TranscriptionRecord) -> String {
        record.appName ?? record.source.displayName
    }
}
