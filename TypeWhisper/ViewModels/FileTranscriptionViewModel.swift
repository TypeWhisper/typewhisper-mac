import Foundation
import Combine
import AppKit
import os
import UniformTypeIdentifiers
import TypeWhisperPluginSDK

private let fileTranscriptionLogger = Logger(subsystem: AppConstants.loggerSubsystem, category: "FileTranscription")

@MainActor
final class FileTranscriptionViewModel: ObservableObject {
    typealias AudioProgressHandler = @MainActor @Sendable (AudioFileLoadProgress) -> Bool
    typealias TranscriptionProgressHandler = @MainActor @Sendable (String) -> Bool
    typealias SourceProgressHandler = @MainActor @Sendable (PluginTranscriptionSourceProgress) -> Bool
    typealias CancellationChecker = @Sendable () -> Bool
    typealias AudioSamplesLoader = @MainActor (
        URL,
        @escaping AudioProgressHandler,
        @escaping CancellationChecker
    ) async throws -> [Float]
    typealias TranscriptionRunner = @MainActor (
        [Float],
        LanguageSelection,
        TranscriptionTask,
        String?,
        String?,
        @escaping TranscriptionProgressHandler,
        @escaping SourceProgressHandler,
        @escaping CancellationChecker
    ) async throws -> TranscriptionResult
    typealias EngineReadinessChecker = @MainActor (String?) -> Bool
    /// Asks where to save one transcript and saves it. Returns false when the
    /// file could not be written; choosing Cancel is not a failure.
    typealias TranscriptFileSaver = @MainActor (String, TranscriptExportFormat, String) -> Bool
    typealias TranscriptFolderPicker = @MainActor () -> URL?

    nonisolated(unsafe) static var _shared: FileTranscriptionViewModel?
    static var shared: FileTranscriptionViewModel {
        guard let instance = _shared else {
            fatalError("FileTranscriptionViewModel not initialized")
        }
        return instance
    }

    struct FileItem: Identifiable {
        let id = UUID()
        let url: URL
        let displayName: String?
        let importedMedia: PluginImportedMedia?
        let mediaImporter: (any MediaImportPlugin)?
        var state: FileItemState = .pending
        var result: TranscriptionResult?
        var errorMessage: String?
        var phaseDescription: String?
        var progressFraction: Double?
        var progressText: String?
        var sourceProgress: PluginTranscriptionSourceProgress?
        var startedAt: Date?
        var finishedAt: Date?
        /// The History record holding this file's speaker transcript.
        var historyRecordID: UUID?
        /// The file holds no speech, so no engine and no speaker detection got it.
        var hasNoSpeech = false
        /// Where the transcript was saved automatically after transcription.
        var autoSavedURL: URL?
        var autoSaveErrorMessage: String?

        init(
            url: URL,
            displayName: String? = nil,
            importedMedia: PluginImportedMedia? = nil,
            mediaImporter: (any MediaImportPlugin)? = nil
        ) {
            self.url = url
            self.displayName = displayName
            self.importedMedia = importedMedia
            self.mediaImporter = mediaImporter
        }

        var fileName: String { displayName ?? url.lastPathComponent }

        /// A finished file whose transcript has no text to copy or save.
        var hasEmptyTranscript: Bool {
            guard let result else { return false }
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    enum FileItemState: Equatable {
        case pending
        case loading
        case transcribing
        case done
        case error
        case cancelled
    }

    enum BatchState: Equatable {
        case idle
        case processing
        case done
        case cancelled
    }

    /// A transcribed file that could not be saved to History with speaker
    /// detection, for example after Premium expired during the transcription
    /// or without the speaker detection plugin.
    private struct SpeakerRecordNotSaved: LocalizedError {
        var errorDescription: String? { String(localized: "speakers.page.file.notSaved") }
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: false)

        func cancel() {
            lock.withLock { $0 = true }
        }

        var isCancelled: Bool {
            lock.withLock { $0 }
        }
    }

    @Published var files: [FileItem] = []
    @Published var showFilePickerFromMenu = false
    @Published var batchState: BatchState = .idle
    @Published var currentIndex: Int = 0
    @Published private var elapsedRefreshDate = Date()
    @Published var languageSelection: LanguageSelection = .auto {
        didSet {
            defaults.set(
                languageSelection.storedValue(nilBehavior: .auto),
                forKey: UserDefaultsKeys.fileTranscriptionLanguage
            )
        }
    }
    @Published var selectedTask: TranscriptionTask = .transcribe
    /// The language to translate into, for engines with a choice of target.
    @Published var translationTarget: String = "en" {
        didSet { defaults.set(translationTarget, forKey: UserDefaultsKeys.fileTranscriptionTranslationTarget) }
    }
    @Published private(set) var isHistoryRetranscribing = false
    @Published var autoSaveTranscripts = false {
        didSet { defaults.set(autoSaveTranscripts, forKey: UserDefaultsKeys.fileTranscriptionAutoSave) }
    }
    @Published var autoSaveFormat: TranscriptExportFormat = .markdown {
        didSet { defaults.set(autoSaveFormat.rawValue, forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFormat) }
    }
    /// The folder for automatic saves; nil saves next to the original file.
    @Published private(set) var autoSaveFolderPath: String?
    /// Names the files an export could not save, until the alert is dismissed.
    @Published var exportFailureMessage: String?
    @Published var selectedEngine: String? {
        didSet {
            defaults.set(selectedEngine, forKey: UserDefaultsKeys.fileTranscriptionEngine)
            guard isInitialized, oldValue != selectedEngine else { return }
            selectedModel = nil
        }
    }
    @Published var selectedModel: String? {
        didSet { defaults.set(selectedModel, forKey: UserDefaultsKeys.fileTranscriptionModel) }
    }
    /// Saves each transcribed file to History, or keeps it in memory while History is
    /// turned off, and detects its speakers (Premium). True for the instance behind the Speakers page.
    let detectsSpeakers: Bool
    var speakerRecordIntake: SpeakerRecordIntake?
    /// Stops detection for a record added by `speakerRecordIntake` and deletes
    /// it, for a file cancelled while its record was added.
    var speakerRecordRemoval: (@MainActor (UUID) -> Void)?
    /// Drops the record of a file that is taken off the list when it is not saved in
    /// History. Saved records stay.
    var unsavedSpeakerRecordRemoval: (@MainActor (UUID) -> Void)?

    private let modelManager: ModelManagerService
    private let audioFileService: AudioFileService
    private let dictionaryService: DictionaryService
    private let defaults: UserDefaults
    private let audioSamplesLoader: AudioSamplesLoader
    private let transcriptionRunner: TranscriptionRunner
    private let engineReadinessChecker: EngineReadinessChecker?
    private let transcriptFileSaver: TranscriptFileSaver
    private let transcriptFolderPicker: TranscriptFolderPicker
    private let accessibilityAnnouncementService: AccessibilityAnnouncementService?
    private let fileJobAutomationPipeline: FileJobAutomationPipeline
    private let speechRegionDetector: any SpeechRegionDetecting
    private var cancellables = Set<AnyCancellable>()
    private var isInitialized = false
    private var activeBatchTask: Task<Void, Never>?
    private var activeCancellationFlag: CancellationFlag?
    private var elapsedTimerTask: Task<Void, Never>?

    static let allowedContentTypes: [UTType] = [
        .wav, .mp3, .mpeg4Audio, .aiff, .audio,
        .mpeg4Movie, .quickTimeMovie, .avi, .movie
    ]

    init(
        modelManager: ModelManagerService,
        audioFileService: AudioFileService,
        dictionaryService: DictionaryService,
        defaults: UserDefaults = .standard,
        detectsSpeakers: Bool = false,
        audioSamplesLoader: AudioSamplesLoader? = nil,
        transcriptionRunner: TranscriptionRunner? = nil,
        engineReadinessChecker: EngineReadinessChecker? = nil,
        transcriptFileSaver: TranscriptFileSaver? = nil,
        transcriptFolderPicker: TranscriptFolderPicker? = nil,
        accessibilityAnnouncementService: AccessibilityAnnouncementService? = nil,
        fileJobAutomationPipeline: FileJobAutomationPipeline? = nil,
        speechRegionDetector: any SpeechRegionDetecting = SoundAnalysisSpeechRegionDetector()
    ) {
        self.speechRegionDetector = speechRegionDetector
        self.accessibilityAnnouncementService = accessibilityAnnouncementService
        self.fileJobAutomationPipeline = fileJobAutomationPipeline ?? FileJobAutomationPipeline(
            automationsProvider: { PluginManager.shared?.fileJobAutomations ?? [] }
        )
        self.modelManager = modelManager
        self.audioFileService = audioFileService
        self.dictionaryService = dictionaryService
        self.defaults = defaults
        self.detectsSpeakers = detectsSpeakers
        self.audioSamplesLoader = audioSamplesLoader ?? { [audioFileService] url, onProgress, isCancelled in
            try await audioFileService.loadAudioSamples(from: url) { progress in
                guard !isCancelled() else { return false }
                return await onProgress(progress)
            }
        }
        self.transcriptionRunner = transcriptionRunner ?? { [modelManager] samples, languageSelection, task, engineOverrideId, cloudModelOverride, onProgress, onSourceProgress, isCancelled in
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: languageSelection,
                task: task,
                engineOverrideId: engineOverrideId,
                cloudModelOverride: cloudModelOverride,
                onProgress: { text in
                    guard !isCancelled() else { return false }
                    Task { @MainActor in
                        _ = onProgress(text)
                    }
                    return !isCancelled()
                },
                onSourceProgress: { progress in
                    guard !isCancelled() else { return false }
                    Task { @MainActor in
                        _ = onSourceProgress(progress)
                    }
                    return !isCancelled()
                }
            )
        }
        self.engineReadinessChecker = engineReadinessChecker
        self.transcriptFileSaver = transcriptFileSaver ?? { content, format, suggestedName in
            TranscriptExporter.saveToFile(content: content, format: format, suggestedName: suggestedName)
        }
        self.transcriptFolderPicker = transcriptFolderPicker ?? {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = String(localized: "Export Here")

            guard panel.runModal() == .OK else { return nil }
            return panel.url
        }
        self.languageSelection = LanguageSelection(
            storedValue: defaults.string(forKey: UserDefaultsKeys.fileTranscriptionLanguage),
            nilBehavior: .auto
        )
        self.selectedEngine = defaults.string(forKey: UserDefaultsKeys.fileTranscriptionEngine)
        self.selectedModel = defaults.string(forKey: UserDefaultsKeys.fileTranscriptionModel)
        self.translationTarget = defaults.string(forKey: UserDefaultsKeys.fileTranscriptionTranslationTarget) ?? "en"
        self.autoSaveTranscripts = defaults.bool(forKey: UserDefaultsKeys.fileTranscriptionAutoSave)
        self.autoSaveFormat = TranscriptExportFormat(
            rawValue: defaults.string(forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFormat) ?? ""
        ) ?? .markdown
        self.autoSaveFolderPath = detectsSpeakers ? nil : configuredAutoSaveFolderPath()
        self.isInitialized = true
        HistoryRetranscriptionActivity.recordIDPublisher
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] in self?.isHistoryRetranscribing = $0 }
            .store(in: &cancellables)
    }

    var canTranscribe: Bool {
        !files.isEmpty && selectedEngineIsReady && batchState != .processing && !isHistoryRetranscribing
    }

    var supportsTranslation: Bool {
        resolvedEngine?.supportsTranslation(forModel: modelManager.effectiveModelOverride(availableSelectedModel)) ?? false
    }

    var translationTargets: [String] {
        resolvedEngine?.translationTargetLanguages(forModel: modelManager.effectiveModelOverride(availableSelectedModel)) ?? []
    }

    var availableEngines: [TranscriptionEnginePlugin] {
        guard let pluginManager = PluginManager.shared else { return [] }
        return pluginManager.transcriptionEngines
    }

    /// The chosen engine while its plugin is loaded. A plugin that is gone for
    /// now, as during an update, keeps the choice saved; files use the default
    /// engine until it is back.
    var availableSelectedEngine: String? {
        guard let selectedEngine,
              PluginManager.shared?.transcriptionEngine(for: selectedEngine) != nil else { return nil }
        return selectedEngine
    }
    /// The model choice, unless it belongs to an engine that is gone for now.
    var availableSelectedModel: String? {
        isSelectedEngineMissing ? nil : selectedModel
    }
    private var isSelectedEngineMissing: Bool {
        selectedEngine != nil && availableSelectedEngine == nil
    }
    /// The engine picker's selection; it shows the default engine while the
    /// chosen one is gone.
    var engineChoice: String? {
        get { availableSelectedEngine }
        set { selectedEngine = newValue }
    }
    var modelChoice: String? {
        get { availableSelectedModel }
        set {
            // The picker shows the default engine in place of a missing one,
            // so a model chosen there is for the default engine.
            if isSelectedEngineMissing { selectedEngine = nil }
            selectedModel = newValue
        }
    }

    var resolvedEngine: TranscriptionEnginePlugin? {
        // An enforced pair replaces the chosen engine, as it does when the files are transcribed.
        guard let engineId = modelManager.effectiveEngineId(availableSelectedEngine) else { return nil }
        guard let pluginManager = PluginManager.shared else { return nil }
        return pluginManager.transcriptionEngine(for: engineId)
    }

    var selectedEngineSupportedLanguages: [String] {
        resolvedEngine?.supportedLanguages(forModel: availableSelectedModel).sorted() ?? []
    }

    var hasResults: Bool {
        files.contains { $0.state == .done }
    }

    var totalFiles: Int { files.count }

    var completedFiles: Int {
        files.filter { $0.state == .done }.count
    }

    var processedFiles: Int {
        files.filter { $0.state == .done || $0.state == .error || $0.state == .cancelled }.count
    }

    func observePluginManager() {
        guard let pluginManager = PluginManager.shared else { return }
        pluginManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.clearModelMissingFromReloadedEngine()
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        pluginManager.uninstalledTranscriptionEngines
            .sink { [weak self] providerIds in self?.forgetUninstalledEngines(providerIds) }
            .store(in: &cancellables)
    }

    /// An uninstalled engine's choice goes; one that is only gone for now stays.
    private func forgetUninstalledEngines(_ providerIds: Set<String>) {
        guard let selectedEngine, providerIds.contains(selectedEngine) else { return }
        self.selectedEngine = nil
        selectedModel = nil
    }

    func canUseForTranscription(_ engine: TranscriptionEnginePlugin) -> Bool {
        modelManager.canUseForTranscription(engine)
    }

    func canPrepareForTranscription(_ engine: TranscriptionEnginePlugin) -> Bool {
        modelManager.canPrepareForTranscription(engine)
    }

    func addFiles(_ urls: [URL]) {
        let existingURLs = Set(files.map { $0.url.standardizedFileURL })

        let newFiles = Self.supportedFileURLs(urls)
            .filter { !existingURLs.contains($0) }
            .map { FileItem(url: $0) }

        files.append(contentsOf: newFiles)
    }

    static func supportedFileURLs(_ urls: [URL]) -> [URL] {
        var seenURLs = Set<URL>()

        return urls.compactMap { url in
            guard url.isFileURL,
                  AudioFileService.supportedExtensions.contains(url.pathExtension.lowercased()) else {
                return nil
            }

            let standardizedURL = url.standardizedFileURL
            guard seenURLs.insert(standardizedURL).inserted else { return nil }
            return standardizedURL
        }
    }

    @discardableResult
    func enqueueImportedMedia(
        _ importedMedia: PluginImportedMedia,
        from importer: any MediaImportPlugin
    ) -> Bool {
        guard (try? Self.validateImportedMedia(importedMedia)) != nil,
              !files.contains(where: { $0.url == importedMedia.localFileURL }) else {
            return false
        }

        files.append(FileItem(
            url: importedMedia.localFileURL,
            displayName: importedMedia.displayName,
            importedMedia: importedMedia,
            mediaImporter: importer
        ))
        return true
    }

    func removeFile(_ item: FileItem) {
        let recordID = files.first { $0.id == item.id }?.historyRecordID
        files.removeAll { $0.id == item.id }
        if let recordID { unsavedSpeakerRecordRemoval?(recordID) }
        removeImportedMedia(for: item)
        if files.isEmpty {
            batchState = .idle
        }
    }

    func transcribeAll() {
        transcribe(retryingFailed: true)
    }

    /// Starts the files that wait, leaving failed and cancelled ones as they are.
    func transcribePending() {
        transcribe(retryingFailed: false)
    }

    private func transcribe(retryingFailed: Bool) {
        guard canTranscribe else { return }

        activeBatchTask?.cancel()
        activeCancellationFlag?.cancel()

        let cancellationFlag = CancellationFlag()
        activeCancellationFlag = cancellationFlag
        batchState = .processing
        currentIndex = 0
        startElapsedTimer()

        // Reset pending/error items
        for i in files.indices where retryingFailed {
            if files[i].state != .done {
                files[i].state = .pending
                files[i].result = nil
                files[i].errorMessage = nil
                files[i].phaseDescription = nil
                files[i].progressFraction = nil
                files[i].progressText = nil
                files[i].sourceProgress = nil
                files[i].startedAt = nil
                files[i].finishedAt = nil
            }
        }

        // Every file in the batch translates into the same language.
        let translationTarget = translationTarget
        activeBatchTask = Task { [weak self] in
            guard let self else { return }
            for i in files.indices {
                guard batchState == .processing, !cancellationFlag.isCancelled else { break }
                guard files[i].state == .pending else { continue }

                currentIndex = i
                await TranscriptionTranslationTarget.$requested.withValue(translationTarget) {
                    await transcribeFile(at: i, cancellationFlag: cancellationFlag)
                }
            }

            // After a reset, a newer batch may own the state; this task must not end it.
            guard activeCancellationFlag === cancellationFlag else { return }
            if cancellationFlag.isCancelled {
                batchState = .cancelled
                accessibilityAnnouncementService?.announce(String(localized: "Cancelled"))
            } else {
                batchState = .done
                announceBatchResult()
            }
            stopElapsedTimer()
            activeBatchTask = nil
            activeCancellationFlag = nil
        }
    }

    /// The results appear on the page; VoiceOver users hear when the batch is done.
    private func announceBatchResult() {
        let total = files.count
        let done = files.filter { $0.state == .done }.count
        let failed = files.filter { $0.state == .error }.count
        var message = localizedAppText(
            "Transcription complete: \(done) of \(total) files",
            de: "Transkription abgeschlossen: \(done) von \(total) Dateien",
            ja: "文字起こし完了: \(total)件中\(done)件のファイル",
            zh: "转录完成：\(total) 个文件中的 \(done) 个",
            es: "Transcripción completada: \(done) de \(total) archivos",
            ru: "Расшифровка завершена. Обработано файлов: \(done) из \(total)"
        )
        if failed > 0 {
            message += ", " + localizedAppText(
                "\(failed) failed",
                de: "\(failed) fehlgeschlagen",
                ja: "\(failed)件失敗",
                zh: "\(failed) 个失败",
                es: "\(failed) con errores",
                ru: "Ошибок: \(failed)"
            )
        }
        accessibilityAnnouncementService?.announce(message)
    }

    func cancelTranscription() {
        guard batchState == .processing else { return }
        activeCancellationFlag?.cancel()
        activeBatchTask?.cancel()
        if files.indices.contains(currentIndex),
           files[currentIndex].state == .loading || files[currentIndex].state == .transcribing {
            files[currentIndex].state = .cancelled
            files[currentIndex].phaseDescription = String(localized: "Cancelled")
            files[currentIndex].progressFraction = nil
            files[currentIndex].sourceProgress = nil
            files[currentIndex].finishedAt = Date()
        }
    }

    private func transcribeFile(at index: Int, cancellationFlag: CancellationFlag) async {
        guard files.indices.contains(index) else { return }

        files[index].state = .loading
        files[index].phaseDescription = String(localized: "Loading audio")
        files[index].progressFraction = nil
        files[index].progressText = nil
        files[index].sourceProgress = nil
        files[index].startedAt = Date()
        files[index].finishedAt = nil

        do {
            let samples = try await audioSamplesLoader(
                files[index].url,
                { [weak self] progress in
                    guard let self,
                          !cancellationFlag.isCancelled,
                          self.files.indices.contains(index),
                          self.files[index].state == .loading else {
                        return false
                    }
                    self.files[index].phaseDescription = Self.loadingPhaseDescription(for: progress)
                    self.files[index].progressFraction = progress.fraction
                    return true
                },
                { cancellationFlag.isCancelled }
            )

            try Task.checkCancellation()
            guard files.indices.contains(index) else { return }
            guard !cancellationFlag.isCancelled else {
                throw CancellationError()
            }

            files[index].state = .transcribing
            files[index].phaseDescription = String(localized: "Transcribing")
            files[index].progressFraction = nil
            files[index].sourceProgress = nil

            // The chosen engine can come back while this file runs on the default.
            let modelOverride = availableSelectedModel
            // File plugins learn the model that produced the transcript, even if the
            // default model changes or a plugin is turned on while the file runs.
            // Without a plugin manager (some tests) there are no plugins to tell.
            let modelAtStart: FileJobModel? = PluginManager.shared == nil ? nil : FileJobModel(
                engineId: modelManager.effectiveEngineId(availableSelectedEngine),
                modelId: modelManager.resolvedModelId(
                    engineOverrideId: availableSelectedEngine,
                    cloudModelOverride: modelOverride
                )
            )
            // The task picker hides Translate for a model that cannot translate; a choice
            // made for an earlier model must not make every file fail.
            let task: TranscriptionTask =
                resolvedEngine?.supportsTranslation(forModel: modelManager.effectiveModelOverride(modelOverride)) == false
                    ? .transcribe : selectedTask
            // The picker stays enabled while a file transcribes; the corrections use the
            // language this request was made with. A translation is in the language the
            // model translates into: the requested target when it offers it, else English.
            let requestedLanguage = languageSelection.requestedLanguage
            let translationLanguage = resolvedEngine?.translationTarget(
                for: TranscriptionTranslationTarget.requested,
                forModel: modelManager.effectiveModelOverride(modelOverride)
            ) ?? "en"
            // The pickers can change while speech is detected.
            let engineOverride = availableSelectedEngine
            let requestedSelection = languageSelection
            // The engine gets only the parts that hold speech; progress and result are on
            // the file's timeline again.
            let selection = try await speechRegionDetector.selectSpeech(in: samples, logger: fileTranscriptionLogger)
            let speechOnlyAudio = selection.speechOnlyAudio
            let result: TranscriptionResult
            var hasNoSpeech = false
            if case .noSpeech = selection {
                hasNoSpeech = true
                result = .withoutSpeech(
                    samples: samples,
                    engineUsed: modelManager.effectiveEngineId(engineOverride) ?? ""
                )
            } else {
                let engineResult = try await transcriptionRunner(
                    speechOnlyAudio?.samples ?? samples,
                    requestedSelection,
                    task,
                    engineOverride,
                    modelOverride,
                    { [weak self] text in
                        guard let self,
                              !cancellationFlag.isCancelled,
                              self.files.indices.contains(index),
                              self.files[index].state == .transcribing else {
                            return false
                        }
                        self.files[index].phaseDescription = String(localized: "Transcribing")
                        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if self.files[index].sourceProgress != nil {
                            self.files[index].progressText = Self.stableProgressPreviewText(
                                current: self.files[index].progressText,
                                candidate: trimmedText
                            )
                        } else {
                            self.files[index].progressText = trimmedText
                        }
                        return true
                    },
                    { [weak self] progress in
                        guard let self,
                              !cancellationFlag.isCancelled,
                              self.files.indices.contains(index),
                              self.files[index].state == .transcribing,
                              let normalized = Self.normalizedSourceProgress(
                                speechOnlyAudio?.restoringOriginalTimes(of: progress) ?? progress
                              ) else {
                            return false
                        }
                        self.files[index].phaseDescription = String(localized: "Transcribing")
                        self.files[index].sourceProgress = normalized
                        self.files[index].progressFraction = normalized.fractionCompleted
                        if let previewText = normalized.previewText?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !previewText.isEmpty {
                            self.files[index].progressText = Self.stableProgressPreviewText(
                                current: self.files[index].progressText,
                                candidate: previewText
                            )
                        }
                        return true
                    },
                    { cancellationFlag.isCancelled }
                )
                result = speechOnlyAudio?.restoringOriginalTimes(of: engineResult) ?? engineResult
            }

            guard files.indices.contains(index) else { return }
            guard !cancellationFlag.isCancelled else {
                throw CancellationError()
            }

            let correctionLanguage = task == .translate
                ? translationLanguage
                : result.detectedLanguage ?? requestedLanguage
            let corrected = result.applyingCorrections(using: dictionaryService, language: correctionLanguage)
            files[index].result = corrected
            files[index].hasNoSpeech = hasNoSpeech
            // A record without text would have its audio transcribed again for the timing
            // that speaker detection needs.
            if detectsSpeakers, !hasNoSpeech, let speakerRecordIntake {
                let itemID = files[index].id
                let recordID = await speakerRecordIntake(SpeakerRecordingInput(
                    result: corrected,
                    samples: samples,
                    title: files[index].fileName,
                    source: .importedFile,
                    modelUsed: modelOverride,
                    sourceURL: files[index].url
                ))
                guard files.indices.contains(index), files[index].id == itemID else { return }
                // A file cancelled while its record was added leaves no record behind.
                guard !cancellationFlag.isCancelled else {
                    if let recordID { speakerRecordRemoval?(recordID) }
                    throw CancellationError()
                }
                // Without a record the file failed, so it can be tried again.
                guard let recordID else { throw SpeakerRecordNotSaved() }
                files[index].historyRecordID = recordID
            }
            files[index].state = .done
            files[index].phaseDescription = String(localized: "Done")
            files[index].progressFraction = 1.0
            files[index].sourceProgress = nil
            files[index].finishedAt = Date()
            guard !detectsSpeakers else { return }
            let itemID = files[index].id
            // Plugins see and return content in this format, even if the picker changes meanwhile.
            let format = autoSaveFormat
            let automatedContent = await runFileJobAutomations(
                at: index,
                format: format,
                modelAtStart: modelAtStart,
                modelOverride: modelOverride
            )
            // The list can change while automations run.
            guard let doneIndex = files.firstIndex(where: { $0.id == itemID }) else { return }
            autoSaveTranscriptIfEnabled(at: doneIndex, format: format, content: automatedContent)
        } catch is CancellationError {
            guard files.indices.contains(index) else { return }
            files[index].state = .cancelled
            files[index].phaseDescription = String(localized: "Cancelled")
            files[index].progressFraction = nil
            files[index].sourceProgress = nil
            files[index].finishedAt = Date()
        } catch {
            guard files.indices.contains(index) else { return }
            files[index].state = .error
            files[index].errorMessage = error.localizedDescription
            files[index].phaseDescription = String(localized: "Error")
            files[index].progressFraction = nil
            files[index].sourceProgress = nil
            files[index].finishedAt = Date()
            accessibilityAnnouncementService?.announceError(
                "\(files[index].fileName): \(error.localizedDescription)"
            )
        }
    }

    func exportTranscript(for item: FileItem, format: TranscriptExportFormat) {
        guard let content = exportContent(for: item, format: format) else { return }

        let name = item.url.deletingPathExtension().lastPathComponent
        if !transcriptFileSaver(content, format, name) {
            reportExportFailure(fileNames: [item.fileName])
        }
    }

    func exportAllTranscripts(format: TranscriptExportFormat) {
        let exports: [(item: FileItem, content: String)] = files.compactMap { item in
            guard item.state == .done,
                  let content = exportContent(for: item, format: format) else {
                return nil
            }
            return (item, content)
        }
        guard !exports.isEmpty else { return }

        // For single file, use save panel directly
        if exports.count == 1, let export = exports.first {
            let name = export.item.url.deletingPathExtension().lastPathComponent
            if !transcriptFileSaver(export.content, format, name) {
                reportExportFailure(fileNames: [export.item.fileName])
            }
            return
        }

        // For multiple files, choose a folder
        guard let folder = transcriptFolderPicker() else { return }

        // Files with the same name, from different folders or already in the
        // chosen one, get numbered names instead of replacing each other.
        var failedFileNames: [String] = []
        for export in exports {
            let url = TranscriptExporter.writeNewFile(
                export.content,
                in: folder,
                baseName: export.item.url.deletingPathExtension().lastPathComponent,
                fileExtension: format.fileExtension
            )
            if url == nil { failedFileNames.append(export.item.fileName) }
        }
        if !failedFileNames.isEmpty {
            reportExportFailure(fileNames: failedFileNames)
        }
    }

    private func reportExportFailure(fileNames: [String]) {
        let names = fileNames.joined(separator: "\n")
        exportFailureMessage = String(localized: "These transcripts weren't saved:\n\(names)")
    }

    // MARK: - Auto-save

    func chooseAutoSaveFolder() {
        guard let url = transcriptFolderPicker() else { return }
        setAutoSaveFolder(url)
    }

    func setAutoSaveFolder(_ url: URL) {
        let bookmark: Data
        do {
            bookmark = try url.bookmarkData(options: .withSecurityScope)
        } catch {
            fileTranscriptionLogger.error(
                "Failed to remember the auto-save folder: \(error.localizedDescription, privacy: .public)"
            )
            return
        }
        defaults.set(bookmark, forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFolderBookmark)
        autoSaveFolderPath = url.path
    }

    func clearAutoSaveFolder() {
        defaults.removeObject(forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFolderBookmark)
        autoSaveFolderPath = nil
    }

    func revealAutoSavedTranscript(for item: FileItem) {
        guard let url = item.autoSavedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// The sandboxed App Store edition may only write into a folder the user chose.
    static var canAutoSaveNextToOriginal: Bool {
        #if APPSTORE
        false
        #else
        true
        #endif
    }

    /// The chosen folder's path, also when the folder can no longer be found.
    private func configuredAutoSaveFolderPath() -> String? {
        if let folder = resolvedAutoSaveFolder() { return folder.path }
        guard let bookmark = defaults.data(forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFolderBookmark) else {
            return nil
        }
        return URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path
    }

    private func resolvedAutoSaveFolder() -> URL? {
        guard let bookmark = defaults.data(forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFolderBookmark) else {
            return nil
        }
        var isStale = false
        // A disconnected disk or server counts as missing; it is neither mounted
        // nor asked for credentials, also not during app launch.
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return nil }
        if isStale {
            let isAccessing = url.startAccessingSecurityScopedResource()
            defer { if isAccessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let refreshed = try url.bookmarkData(options: .withSecurityScope)
                defaults.set(refreshed, forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFolderBookmark)
            } catch {
                fileTranscriptionLogger.error(
                    "Failed to refresh the auto-save folder bookmark: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        return url
    }

    /// Saves a finished file's transcript to the chosen folder, or next to the
    /// original file. Media imported by a plugin lives in a temporary folder, so
    /// it is saved only to a chosen folder, as is everything in the App Store
    /// edition. A chosen folder that can no longer be found is reported, not
    /// replaced by the original file's folder. An empty transcript is not saved.
    private func autoSaveTranscriptIfEnabled(
        at index: Int,
        format requestedFormat: TranscriptExportFormat? = nil,
        content automatedContent: String? = nil
    ) {
        // The Speakers page shares these settings but shows neither result.
        guard autoSaveTranscripts, !detectsSpeakers, files.indices.contains(index) else { return }
        let item = files[index]
        let format = requestedFormat ?? autoSaveFormat
        guard let content = automatedContent ?? exportContent(for: item, format: format) else { return }

        let hasChosenFolder = defaults.data(forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFolderBookmark) != nil
        let customFolder = hasChosenFolder ? resolvedAutoSaveFolder() : nil
        let folder: URL
        if let customFolder {
            folder = customFolder
        } else if !hasChosenFolder, item.importedMedia == nil, Self.canAutoSaveNextToOriginal {
            folder = item.url.deletingLastPathComponent()
        } else {
            reportAutoSaveFailure(at: index)
            return
        }

        let isAccessing = customFolder?.startAccessingSecurityScopedResource() ?? false
        defer { if isAccessing { customFolder?.stopAccessingSecurityScopedResource() } }

        if let url = TranscriptExporter.writeNewFile(
            content,
            in: folder,
            baseName: item.url.deletingPathExtension().lastPathComponent,
            fileExtension: format.fileExtension
        ) {
            files[index].autoSavedURL = url
            files[index].autoSaveErrorMessage = nil
        } else {
            reportAutoSaveFailure(at: index)
        }
    }

    /// Hands a finished transcript to file job plugins, as the Watch Folder does, and
    /// returns the content they leave for the automatic save. Without plugins, or for
    /// an empty transcript, the content stays unchanged.
    private func runFileJobAutomations(
        at index: Int,
        format: TranscriptExportFormat,
        modelAtStart: FileJobModel?,
        modelOverride: String?
    ) async -> String? {
        guard !fileJobAutomationPipeline.hasNoAutomations else { return nil }
        let item = files[index]
        guard let result = item.result, !item.hasEmptyTranscript,
              let content = exportContent(for: item, format: format) else { return nil }

        let engineId = result.engineUsed
        let context = FileJobContext(
            jobKind: .fileTranscription,
            sourceFilePath: item.importedMedia == nil ? item.url.path : nil,
            sourceFileName: item.fileName,
            outputFormat: format.fileExtension,
            engineId: engineId,
            engineName: PluginManager.shared?.transcriptionEngine(for: engineId)?.providerDisplayName ?? engineId,
            // A fallback engine did not use the model chosen at the start.
            modelId: modelAtStart?.engineId == engineId
                ? modelAtStart?.modelId
                : modelManager.resolvedModelId(engineOverrideId: engineId, cloudModelOverride: modelOverride),
            transcriptText: result.text,
            detectedLanguage: result.detectedLanguage,
            segments: result.segments.map {
                FileJobTranscriptSegment(
                    text: $0.text,
                    start: $0.start,
                    end: $0.end,
                    speakerLabel: $0.speakerLabel,
                    speakerConfidence: $0.speakerConfidence
                )
            }
        )
        let automationResult = await fileJobAutomationPipeline.process(
            artifact: FileJobArtifact(fileExtension: format.fileExtension, content: content),
            context: context
        )
        return automationResult.artifact.content
    }

    /// The engine and model a file starts with.
    struct FileJobModel {
        let engineId: String?
        let modelId: String?
    }

    private func reportAutoSaveFailure(at index: Int) {
        let message = String(localized: "fileTranscription.autoSave.failed")
        files[index].autoSaveErrorMessage = message
        accessibilityAnnouncementService?.announceError("\(files[index].fileName): \(message)")
    }

    private func exportContent(for item: FileItem, format: TranscriptExportFormat) -> String? {
        guard let result = item.result else { return nil }

        let engineName = PluginManager.shared?.transcriptionEngine(for: result.engineUsed)?.providerDisplayName
            ?? result.engineUsed
        return TranscriptExporter.exportContent(
            for: result,
            format: format,
            fileName: item.fileName,
            engineName: engineName,
            date: item.finishedAt ?? Date(),
            audioPath: item.importedMedia == nil ? item.url.path : nil
        )
    }

    func copyAllText() {
        let allText = files
            .compactMap { $0.result?.text }
            .joined(separator: "\n\n")

        guard !allText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(allText, forType: .string)
    }

    func copyText(for item: FileItem) {
        guard let text = item.result?.text, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func reset() {
        cancelTranscription()
        let importedItems = files.filter { $0.importedMedia != nil }
        let recordIDs = files.compactMap(\.historyRecordID)
        files = []
        for recordID in recordIDs { unsavedSpeakerRecordRemoval?(recordID) }
        for item in importedItems {
            removeImportedMedia(for: item)
        }
        batchState = .idle
        currentIndex = 0
        activeBatchTask = nil
        activeCancellationFlag = nil
        stopElapsedTimer()
    }

    func elapsedTime(for item: FileItem) -> TimeInterval? {
        guard let startedAt = item.startedAt else { return nil }
        let end = item.finishedAt ?? elapsedRefreshDate
        return end.timeIntervalSince(startedAt)
    }

    /// An update can drop the chosen model; it then no longer applies.
    private func clearModelMissingFromReloadedEngine() {
        guard let selectedModel, let engineId = availableSelectedEngine,
              let engine = PluginManager.shared?.transcriptionEngine(for: engineId) else { return }
        let modelIds = Set((engine.modelCatalog + engine.transcriptionModels).map(\.id))
        // An engine that lists no models yet says nothing about this one.
        if !modelIds.isEmpty, !modelIds.contains(selectedModel) {
            self.selectedModel = nil
        }
    }

    private var selectedEngineIsReady: Bool {
        if let engineReadinessChecker {
            return engineReadinessChecker(availableSelectedEngine)
        }

        guard let engine = resolvedEngine else { return false }
        return modelManager.canPrepareForTranscription(engine)
    }

    private func removeImportedMedia(for item: FileItem) {
        guard let importedMedia = item.importedMedia,
              let mediaImporter = item.mediaImporter else { return }
        Task {
            await mediaImporter.removeImportedMedia(importedMedia)
        }
    }

    private static func validateImportedMedia(_ media: PluginImportedMedia) throws {
        var isDirectory: ObjCBool = false
        guard media.localFileURL.isFileURL,
              FileManager.default.fileExists(
                atPath: media.localFileURL.path,
                isDirectory: &isDirectory
              ),
              !isDirectory.boolValue,
              AudioFileService.supportedExtensions.contains(
                media.localFileURL.pathExtension.lowercased()
              ) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
    }


    private static func loadingPhaseDescription(for progress: AudioFileLoadProgress) -> String {
        guard let fraction = progress.fraction else {
            return String(localized: "Loading audio")
        }
        let percent = Int((fraction * 100).rounded())
        return String(localized: "Loading audio \(percent)%")
    }

    private static func normalizedSourceProgress(
        _ progress: PluginTranscriptionSourceProgress
    ) -> PluginTranscriptionSourceProgress? {
        guard progress.processedDuration.isFinite,
              progress.totalDuration.isFinite,
              progress.totalDuration > 0 else {
            return nil
        }

        let processedDuration = min(max(progress.processedDuration, 0), progress.totalDuration)
        return PluginTranscriptionSourceProgress(
            processedDuration: processedDuration,
            totalDuration: progress.totalDuration,
            previewText: progress.previewText
        )
    }

    static func stableProgressPreviewText(current: String?, candidate: String) -> String {
        let candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return current ?? "" }
        guard let current = current?.trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty else {
            return candidate
        }

        guard candidate != current else { return current }

        if candidate.hasPrefix(current) || candidate.count >= current.count + 24 {
            return candidate
        }

        if current.hasPrefix(candidate) || current.localizedCaseInsensitiveContains(candidate) {
            return current
        }

        let sharedPrefix = candidate.commonPrefix(
            with: current,
            options: [.caseInsensitive, .diacriticInsensitive]
        ).count
        if sharedPrefix >= min(24, min(candidate.count, current.count)) {
            return candidate.count >= current.count ? candidate : current
        }

        return current
    }

    private func startElapsedTimer() {
        elapsedTimerTask?.cancel()
        elapsedTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    self?.elapsedRefreshDate = Date()
                }
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
        elapsedRefreshDate = Date()
    }
}

private extension TranscriptionResult {
    /// Writes dictated dictionary addresses and applies the corrections, in the order the
    /// dictation pipeline uses. `language` is the transcript's language code, if known.
    @MainActor
    func applyingCorrections(using dictionaryService: DictionaryService, language: String?) -> TranscriptionResult {
        let correctedTexts = dictionaryService.applyCorrections(
            to: [dictionaryService.rewriteSpokenEmailAddresses(in: text)]
                + dictionaryService.rewriteSpokenEmailAddresses(inSegments: segments.map(\.text)),
            language: language
        )
        let correctedSegments = zip(segments, correctedTexts.dropFirst()).map { segment, correctedText in
            TranscriptionSegment(
                text: correctedText,
                start: segment.start,
                end: segment.end,
                speakerLabel: segment.speakerLabel,
                speakerConfidence: segment.speakerConfidence
            )
        }

        return TranscriptionResult(
            text: correctedTexts.first ?? text,
            detectedLanguage: detectedLanguage,
            duration: duration,
            processingTime: processingTime,
            engineUsed: engineUsed,
            segments: correctedSegments,
            words: words
        )
    }
}
