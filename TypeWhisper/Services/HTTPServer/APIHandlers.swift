import Foundation
import TypeWhisperPluginSDK
import os
import TypeWhisperPluginSDK

private let apiLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "typewhisper-mac", category: "APIHandlers")

final class APIHandlers: @unchecked Sendable {
    private let modelManager: ModelManagerService
    private let audioFileService: AudioFileService
    private let translationService: AnyObject? // TranslationService (macOS 15+)
    private let historyService: HistoryService
    private let workflowService: WorkflowService
    private let dictionaryService: DictionaryService
    private let dictationViewModel: DictationViewModel
    private let audioRecorderViewModel: AudioRecorderViewModel
    private let audioDeviceService: AudioDeviceService
    private let settingsBackupService: SettingsBackupAutomationService
    private let speakerVoices: SpeakerVoiceProfileService?
    private let speakerCoordinator: SpeakerTranscriptCoordinator?
    private let browserExtensionContext: BrowserExtensionContextStore
    private let transcriptionLimiter: TextProcessingLimiter
    private let maxAudioDuration: TimeInterval

    /// Longest audio the transcription routes decode. The samples are held
    /// in memory, and a small compressed file can contain many hours.
    static let maxAudioDuration: TimeInterval = 4 * 60 * 60
    /// Transcriptions one client may run at a time: a paired device, or all
    /// local tools together.
    static let maxTranscriptionsPerClient = 4
    static let maxTranscriptions = 8

    init(
        modelManager: ModelManagerService,
        audioFileService: AudioFileService,
        translationService: AnyObject?,
        historyService: HistoryService,
        workflowService: WorkflowService,
        dictionaryService: DictionaryService,
        dictationViewModel: DictationViewModel,
        audioRecorderViewModel: AudioRecorderViewModel,
        audioDeviceService: AudioDeviceService,
        settingsBackupService: SettingsBackupAutomationService,
        speakerCoordinator: SpeakerTranscriptCoordinator? = nil,
        speakerVoices: SpeakerVoiceProfileService? = nil,
        browserExtensionContext: BrowserExtensionContextStore = .shared,
        maxAudioDuration: TimeInterval = APIHandlers.maxAudioDuration,
        transcriptionLimiter: TextProcessingLimiter = TextProcessingLimiter(
            perClient: APIHandlers.maxTranscriptionsPerClient,
            overall: APIHandlers.maxTranscriptions,
            perMinute: .max
        )
    ) {
        self.modelManager = modelManager
        self.audioFileService = audioFileService
        self.translationService = translationService
        self.historyService = historyService
        self.workflowService = workflowService
        self.dictionaryService = dictionaryService
        self.dictationViewModel = dictationViewModel
        self.audioRecorderViewModel = audioRecorderViewModel
        self.audioDeviceService = audioDeviceService
        self.settingsBackupService = settingsBackupService
        self.speakerVoices = speakerVoices
        self.speakerCoordinator = speakerCoordinator
        self.browserExtensionContext = browserExtensionContext
        self.maxAudioDuration = maxAudioDuration
        self.transcriptionLimiter = transcriptionLimiter
    }

    func register(on router: APIRouter) {
        if let speakerVoices { APISpeakerProfiles.register(on: router, service: speakerVoices) }
        router.register("POST", "/v1/transcribe", handler: handleTranscribe)
        router.register("POST", "/v1/transcribe/local-file", handler: handleTranscribeLocalFile)
        router.register("GET", "/v1/status", handler: handleStatus)
        router.register("GET", "/v1/models", handler: handleModels)
        router.register("POST", "/v1/models/load", handler: handleLoadModel)
        router.register("POST", "/v1/models/unload", handler: handleUnloadModel)
        router.register("DELETE", "/v1/models", handler: handleDeleteModel)
        router.register("GET", "/v1/history", handler: handleGetHistory)
        router.register("DELETE", "/v1/history", handler: handleDeleteHistory)
        router.register("GET", "/v1/rules", handler: handleGetRules)
        router.register("PUT", "/v1/rules/toggle", handler: handleToggleRule)
        router.register("GET", "/v1/profiles", handler: handleGetRules)
        router.register("PUT", "/v1/profiles/toggle", handler: handleToggleRule)
        router.register("DELETE", "/v1/workflows/{id}", handler: handleDeleteWorkflow)
        router.register("POST", "/v1/dictation/start", handler: handleStartDictation)
        router.register("POST", "/v1/dictation/stop", handler: handleStopDictation)
        router.register("GET", "/v1/dictation/status", handler: handleDictationStatus)
        router.register("GET", "/v1/dictation/transcription", handler: handleDictationTranscription)
        router.register("PUT", "/v1/browser/context", handler: handlePutBrowserContext)
        router.register("POST", "/v1/recorder/start", handler: handleStartRecorder)
        router.register("POST", "/v1/recorder/stop", handler: handleStopRecorder)
        router.register("GET", "/v1/recorder/status", handler: handleRecorderStatus)
        router.register("GET", "/v1/recorder/session", handler: handleRecorderSession)
        router.register("GET", "/v1/recorder/recordings") { [audioRecorderViewModel] request in
            await Self.recorderRecordingsResponse(for: request, recorder: audioRecorderViewModel)
        }
        router.register("GET", "/v1/dictionary/terms", handler: handleGetDictionaryTerms)
        router.register("PUT", "/v1/dictionary/terms", handler: handlePutDictionaryTerms)
        router.register("DELETE", "/v1/dictionary/terms", handler: handleDeleteDictionaryTerms)
        router.register("GET", "/v1/dictionary/corrections", handler: handleGetDictionaryCorrections)
        router.register("PUT", "/v1/dictionary/corrections", handler: handlePutDictionaryCorrections)
        router.register("DELETE", "/v1/dictionary/corrections", handler: handleDeleteDictionaryCorrections)
        router.register("GET", "/v1/settings/export", handler: handleExportSettings)
        router.register("POST", "/v1/settings/import", handler: handleImportSettings)
        router.register("GET", "/v1/settings/audio", handler: handleGetAudioSettings)
        router.register("PATCH", "/v1/settings/audio", handler: handlePatchAudioSettings)
    }

    // MARK: - /v1/settings

    private func handleExportSettings(_ request: HTTPRequest) async -> HTTPResponse {
        do {
            let data = try await settingsBackupService.exportData()
            return HTTPResponse(status: 200, contentType: "application/json", body: data)
        } catch {
            apiLogger.error("Settings export failed: \(error.localizedDescription, privacy: .public)")
            return .error(status: 500, message: "Could not export TypeWhisper settings")
        }
    }

    private func handleImportSettings(_ request: HTTPRequest) async -> HTTPResponse {
        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Request body must contain a TypeWhisper settings backup")
        }
        guard let mode = SettingsBackupExporter.ImportMode(rawValue: request.queryParams["mode"] ?? "merge") else {
            return .error(status: 400, message: "mode must be merge or replace")
        }

        do {
            let result = try await settingsBackupService.importData(request.body, mode: mode)
            return .json(result)
        } catch SettingsBackupExporter.ImportError.invalidFile {
            return .error(status: 400, message: "Request body is not a valid TypeWhisper settings backup")
        } catch {
            apiLogger.error("Settings import failed: \(error.localizedDescription, privacy: .public)")
            return .error(status: 500, message: "Could not import TypeWhisper settings")
        }
    }

    // MARK: - /v1/settings/audio

    private func handleGetAudioSettings(_ request: HTTPRequest) async -> HTTPResponse {
        let audioDeviceService = self.audioDeviceService
        let dictationViewModel = self.dictationViewModel
        let state = await MainActor.run {
            APIAudioSettings.state(audioDeviceService: audioDeviceService, dictationViewModel: dictationViewModel)
        }
        return .json(state)
    }

    private func handlePatchAudioSettings(_ request: HTTPRequest) async -> HTTPResponse {
        let patch: APIAudioSettings.Patch
        do {
            patch = try APIAudioSettings.parsePatch(request.body)
        } catch {
            return .error(status: 400, message: error.message)
        }

        let audioDeviceService = self.audioDeviceService
        let dictationViewModel = self.dictationViewModel
        let audioRecorderViewModel = self.audioRecorderViewModel
        return await MainActor.run {
            guard !APIAudioSettings.isAudioInUse(
                dictationState: dictationViewModel.state,
                recorderState: audioRecorderViewModel.state
            ) else {
                return .error(status: 409, message: "Audio settings cannot change while TypeWhisper is recording or processing")
            }

            // Same setters the settings window uses, so the change persists and applies to the next recording.
            if let inputPriority = patch.inputPriority {
                audioDeviceService.replaceInputDevicePriorityList(inputPriority)
            }
            if let audioDuckingEnabled = patch.audioDuckingEnabled {
                dictationViewModel.audioDuckingEnabled = audioDuckingEnabled
            }
            if let audioDuckingLevel = patch.audioDuckingLevel {
                dictationViewModel.audioDuckingLevel = audioDuckingLevel
            }
            if let pauseMediaDuringRecording = patch.pauseMediaDuringRecording {
                dictationViewModel.mediaPauseEnabled = pauseMediaDuringRecording
            }
            if let soundFeedbackEnabled = patch.soundFeedbackEnabled {
                dictationViewModel.soundFeedbackEnabled = soundFeedbackEnabled
            }

            return .json(APIAudioSettings.state(audioDeviceService: audioDeviceService, dictationViewModel: dictationViewModel))
        }
    }

    // MARK: - POST /v1/transcribe

    private struct TranscribeOptions {
        var language: String? = nil
        var languageHints: [String] = []
        var task: TranscriptionTask = .transcribe
        var targetLanguage: String? = nil
        var responseFormat = "json"
        var requestPrompt: String? = nil
        var engineOverride: String? = nil
        var modelOverride: String? = nil
        var awaitDownload = false
        var normalizeNumbers: Bool? = nil
        var applyCorrections = true
        var detectSpeakers = false
        var speakerCount: Int? = nil
        /// `verbose_json` adds `words` when this contains `word`.
        var timestampGranularities: Set<TimestampGranularity> = []
    }

    /// OpenAI's `timestamp_granularities[]`: `segment` is always returned,
    /// `word` adds per-word timestamps.
    enum TimestampGranularity: String {
        case word
        case segment

        static func parse(_ values: [String]) -> Set<TimestampGranularity>? {
            var granularities: Set<TimestampGranularity> = []
            for value in values.flatMap({ $0.split(separator: ",") }) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !trimmed.isEmpty else { continue }
                guard let granularity = TimestampGranularity(rawValue: trimmed) else { return nil }
                granularities.insert(granularity)
            }
            return granularities
        }
    }

    private struct LocalFileTranscribeRequest: Decodable {
        let path: String
        let language: String?
        let languageHints: [String]?
        let task: String?
        let targetLanguage: String?
        let responseFormat: String?
        let prompt: String?
        let engine: String?
        let model: String?
        let normalizeNumbers: Bool?
        let applyCorrections: Bool?
        let detectSpeakers: Bool?
        let speakerCount: Int?
        let timestampGranularities: [String]?

        enum CodingKeys: String, CodingKey {
            case path
            case language
            case languageHints = "language_hints"
            case task
            case targetLanguage = "target_language"
            case responseFormat = "response_format"
            case prompt
            case engine
            case model
            case normalizeNumbers = "normalize_numbers"
            case applyCorrections = "apply_corrections"
            case detectSpeakers = "detect_speakers"
            case speakerCount = "speaker_count"
            case timestampGranularities = "timestamp_granularities"
        }
    }

    private func handleTranscribe(_ request: HTTPRequest) async -> HTTPResponse {
        await limitingTranscriptions(for: request) { await self.transcribeUpload(request) }
    }

    private func handleTranscribeLocalFile(_ request: HTTPRequest) async -> HTTPResponse {
        await limitingTranscriptions(for: request) { await self.transcribeLocalFile(request) }
    }

    /// Each transcription holds its decoded audio in memory, so a client
    /// gets only a few at a time.
    private func limitingTranscriptions(
        for request: HTTPRequest,
        _ transcribe: () async -> HTTPResponse
    ) async -> HTTPResponse {
        let client = TextProcessingAPI.remoteDeviceID(of: request) ?? "local"
        guard await transcriptionLimiter.acquire(client: client) == nil else {
            return .error(
                status: 429,
                message: "Too many transcriptions are running. Try again when one has finished.",
                code: "busy"
            )
        }
        let response = await transcribe()
        await transcriptionLimiter.release(client: client)
        return response
    }

    private func audioTooLongResponse() -> HTTPResponse {
        let limit = Duration.seconds(maxAudioDuration).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        return .error(
            status: 413,
            message: "Audio is longer than \(limit). Split it, or transcribe it in the app.",
            code: "audio_too_long"
        )
    }

    private func transcribeUpload(_ request: HTTPRequest) async -> HTTPResponse {
        let audioData: Data
        var fileExtension = "wav"
        var options = TranscribeOptions(awaitDownload: request.queryParams["await_download"] == "1")

        let contentType = request.headers["content-type"] ?? ""

        if contentType.contains("multipart/form-data"),
           let boundary = extractBoundary(from: contentType) {
            let parts = HTTPRequestParser.parseMultipart(body: request.body, boundary: boundary)

            guard let filePart = parts.first(where: { $0.name == "file" }) else {
                return .error(status: 400, message: "Missing 'file' part in multipart form data")
            }

            audioData = filePart.data

            if let fn = filePart.filename, let ext = fn.split(separator: ".").last {
                fileExtension = String(ext).lowercased()
            } else if let ct = filePart.contentType {
                fileExtension = extensionFromMIME(ct)
            }

            if let langPart = parts.first(where: { $0.name == "language" }),
               let val = String(data: langPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.language = val
            }

            options.languageHints = parts
                .filter { $0.name == "language_hint" }
                .compactMap { String(data: $0.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            if let taskPart = parts.first(where: { $0.name == "task" }),
               let val = String(data: taskPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = TranscriptionTask(rawValue: val) {
                options.task = parsed
            }

            if let targetPart = parts.first(where: { $0.name == "target_language" }),
               let val = String(data: targetPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.targetLanguage = val
            }

            if let formatPart = parts.first(where: { $0.name == "response_format" }),
               let val = String(data: formatPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.responseFormat = val
            }

            if let promptPart = parts.first(where: { $0.name == "prompt" }),
               let val = String(data: promptPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.requestPrompt = val
            }

            if let enginePart = parts.first(where: { $0.name == "engine" }),
               let val = String(data: enginePart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.engineOverride = val
            }

            if let modelPart = parts.first(where: { $0.name == "model" }),
               let val = String(data: modelPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                options.modelOverride = val
            }

            if let normalizePart = parts.first(where: { $0.name == "normalize_numbers" }),
               let val = String(data: normalizePart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                guard let parsed = Self.parseBoolean(val) else {
                    return .error(status: 400, message: "Invalid 'normalize_numbers' value")
                }
                options.normalizeNumbers = parsed
            }

            if let correctionsPart = parts.first(where: { $0.name == "apply_corrections" }),
               let val = String(data: correctionsPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                guard let parsed = Self.parseBoolean(val) else {
                    return .error(status: 400, message: "Invalid 'apply_corrections' value")
                }
                options.applyCorrections = parsed
            }

            if let speakersPart = parts.first(where: { $0.name == "detect_speakers" }),
               let val = String(data: speakersPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                guard let parsed = Self.parseBoolean(val) else {
                    return .error(status: 400, message: "Invalid 'detect_speakers' value")
                }
                options.detectSpeakers = parsed
            }

            if let countPart = parts.first(where: { $0.name == "speaker_count" }),
               let val = String(data: countPart.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                guard let parsed = Int(val), parsed > 0 else {
                    return .error(status: 400, message: "Invalid 'speaker_count' value")
                }
                options.speakerCount = parsed
            }

            let granularityValues = parts
                .filter { $0.name == "timestamp_granularities[]" || $0.name == "timestamp_granularities" }
                .compactMap { String(data: $0.data, encoding: .utf8) }
            guard let granularities = TimestampGranularity.parse(granularityValues) else {
                return .error(status: 400, message: "Invalid 'timestamp_granularities' value")
            }
            options.timestampGranularities = granularities
        } else if !request.body.isEmpty {
            audioData = request.body
            fileExtension = extensionFromMIME(contentType)
            options.language = request.headers["x-language"]
            options.languageHints = request.headers["x-language-hints"]?
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty } ?? []
            if let taskStr = request.headers["x-task"], let parsed = TranscriptionTask(rawValue: taskStr) {
                options.task = parsed
            }
            options.targetLanguage = request.headers["x-target-language"]
            if let format = request.headers["x-response-format"], !format.isEmpty {
                options.responseFormat = format
            }
            if let prompt = request.headers["x-prompt"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !prompt.isEmpty {
                options.requestPrompt = prompt
            }
            if let engine = request.headers["x-engine"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !engine.isEmpty {
                options.engineOverride = engine
            }
            if let model = request.headers["x-model"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !model.isEmpty {
                options.modelOverride = model
            }
            if let normalizeNumbers = request.headers["x-normalize-numbers"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !normalizeNumbers.isEmpty {
                guard let parsed = Self.parseBoolean(normalizeNumbers) else {
                    return .error(status: 400, message: "Invalid 'x-normalize-numbers' value")
                }
                options.normalizeNumbers = parsed
            }
            if let applyCorrections = request.headers["x-apply-corrections"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !applyCorrections.isEmpty {
                guard let parsed = Self.parseBoolean(applyCorrections) else {
                    return .error(status: 400, message: "Invalid 'x-apply-corrections' value")
                }
                options.applyCorrections = parsed
            }
            if let detectSpeakers = request.headers["x-detect-speakers"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !detectSpeakers.isEmpty {
                guard let parsed = Self.parseBoolean(detectSpeakers) else {
                    return .error(status: 400, message: "Invalid 'x-detect-speakers' value")
                }
                options.detectSpeakers = parsed
            }
            if let speakerCount = request.headers["x-speaker-count"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !speakerCount.isEmpty {
                guard let parsed = Int(speakerCount), parsed > 0 else {
                    return .error(status: 400, message: "Invalid 'x-speaker-count' value")
                }
                options.speakerCount = parsed
            }
            if let value = request.headers["x-timestamp-granularities"] {
                guard let granularities = TimestampGranularity.parse([value]) else {
                    return .error(status: 400, message: "Invalid 'x-timestamp-granularities' value")
                }
                options.timestampGranularities = granularities
            }
        } else {
            return .error(status: 400, message: "No audio data provided")
        }

        guard !audioData.isEmpty else {
            return .error(status: 400, message: "Empty audio data")
        }

        let tempURL = UserDataLocations.temporaryItemURL("API-Upload-\(UUID().uuidString).\(fileExtension)")

        do {
            try audioData.write(to: tempURL)
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let samples = try await audioFileService.loadAudioSamples(from: tempURL, maxDuration: maxAudioDuration)
            return await transcribeLoadedSamples(samples, options: options)
        } catch AudioFileService.AudioFileError.tooLong {
            return audioTooLongResponse()
        } catch {
            return .error(status: 500, message: "Transcription failed: \(error.localizedDescription)")
        }
    }

    static let localFileUnavailableMessage = "File not found or not a supported audio format"

    private func transcribeLocalFile(_ request: HTTPRequest) async -> HTTPResponse {
        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: LocalFileTranscribeRequest
        do {
            payload = try JSONDecoder().decode(LocalFileTranscribeRequest.self, from: request.body)
        } catch {
            if Self.hasInvalidJSONBooleanField("apply_corrections", in: request.body) {
                return .error(status: 400, message: "Invalid 'apply_corrections' value")
            }
            return .error(status: 400, message: "Invalid JSON body")
        }

        // The extension is checked first and both cases answer alike, so the
        // endpoint does not tell whether a path that is not audio exists.
        let fileURL = URL(fileURLWithPath: payload.path)
        guard AudioFileService.supportedExtensions.contains(fileURL.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            return .error(status: 400, message: Self.localFileUnavailableMessage)
        }

        var options = TranscribeOptions(awaitDownload: request.queryParams["await_download"] == "1")
        options.language = payload.language?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.languageHints = payload.languageHints?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } ?? []
        if let task = payload.task.flatMap(TranscriptionTask.init(rawValue:)) {
            options.task = task
        }
        options.targetLanguage = payload.targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let responseFormat = payload.responseFormat?.trimmingCharacters(in: .whitespacesAndNewlines), !responseFormat.isEmpty {
            options.responseFormat = responseFormat
        }
        options.requestPrompt = payload.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.engineOverride = payload.engine?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.modelOverride = payload.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        options.normalizeNumbers = payload.normalizeNumbers
        options.applyCorrections = payload.applyCorrections ?? true
        options.detectSpeakers = payload.detectSpeakers ?? false
        options.speakerCount = payload.speakerCount
        guard let granularities = TimestampGranularity.parse(payload.timestampGranularities ?? []) else {
            return .error(status: 400, message: "Invalid 'timestamp_granularities' value")
        }
        options.timestampGranularities = granularities

        do {
            let samples = try await audioFileService.loadAudioSamples(from: fileURL, maxDuration: maxAudioDuration)
            return await transcribeLoadedSamples(samples, options: options)
        } catch AudioFileService.AudioFileError.tooLong {
            return audioTooLongResponse()
        } catch {
            return .error(status: 500, message: "Transcription failed: \(error.localizedDescription)")
        }
    }

    private func transcribeLoadedSamples(_ samples: [Float], options: TranscribeOptions) async -> HTTPResponse {
        if options.language != nil, !options.languageHints.isEmpty {
            return .error(status: 400, message: "Use either 'language' or 'language_hint', not both")
        }

        let resolvedOverride: ResolvedOverride
        switch await resolveEngineModelOverride(
            engine: options.engineOverride,
            model: options.modelOverride,
            awaitDownload: options.awaitDownload
        ) {
        case .use(let value):
            resolvedOverride = value
        case .reject(let response):
            return response
        }

        if resolvedOverride.engineId == nil {
            let hasEngine = await modelManager.selectedProviderId != nil
            guard hasEngine else {
                return .error(status: 503, message: "No engine selected. Select an engine in TypeWhisper first.")
            }
        }

        do {
            let effectiveProviderId: String?
            if let engineId = resolvedOverride.engineId {
                effectiveProviderId = engineId
            } else {
                effectiveProviderId = await modelManager.selectedProviderId
            }
            let dictionaryPrompt = await MainActor.run {
                dictionaryService.getTermsForPrompt(providerId: effectiveProviderId, modelId: resolvedOverride.modelId)
            }
            let dictionaryTermHints = await MainActor.run {
                dictionaryService.getTermHints(providerId: effectiveProviderId)
            }
            let prompt = mergedPrompt(requestPrompt: options.requestPrompt, dictionaryPrompt: dictionaryPrompt)
            let languageSelection: LanguageSelection
            if !options.languageHints.isEmpty {
                languageSelection = LanguageSelection.auto.withSelectedCodes(options.languageHints, nilBehavior: .auto)
            } else if let language = options.language {
                languageSelection = .exact(language)
            } else {
                languageSelection = .auto
            }
            // An engine that translates into the requested language does so itself;
            // otherwise it translates to English and Apple Translate takes over below.
            let engineTranslationTarget: String? = await MainActor.run {
                guard options.task == .translate,
                      let target = PunctuationLanguageNormalizer.normalize(options.targetLanguage),
                      let effectiveProviderId,
                      let plugin = PluginManager.shared?.transcriptionEngine(for: effectiveProviderId),
                      plugin.translationTargetLanguages(forModel: resolvedOverride.modelId).contains(target) else {
                    return nil
                }
                return target
            }
            let result = try await TranscriptionTranslationTarget.$requested.withValue(engineTranslationTarget) {
                try await modelManager.transcribe(
                    audioSamples: samples,
                    languageSelection: languageSelection,
                    task: options.task,
                    engineOverrideId: resolvedOverride.engineId,
                    cloudModelOverride: resolvedOverride.modelId,
                    prompt: prompt,
                    dictionaryTermHints: dictionaryTermHints,
                    normalizeNumbers: options.normalizeNumbers
                )
            }

            var sourceSegments = result.segments
            if options.detectSpeakers {
                guard let speakerCoordinator else {
                    return .error(status: 503, message: "Speaker detection is not available")
                }
                do {
                    sourceSegments = try await speakerCoordinator.labelingSpeakers(
                        in: result,
                        samples: samples,
                        speakerCount: options.speakerCount
                    )
                } catch SpeakerTranscriptCoordinator.StartError.premiumRequired {
                    return .error(status: 403, message: "Speaker detection requires TypeWhisper Premium")
                } catch SpeakerTranscriptCoordinator.StartError.providerUnavailable {
                    return .error(status: 503, message: "Speaker detection is not available")
                } catch SpeakerTranscriptCoordinator.StartError.timingMissing {
                    return .error(status: 422, message: "The transcription engine returned no timestamps for speaker detection")
                } catch PluginDiarizationError.unsupportedSpeakerCount {
                    return .error(status: 400, message: "Invalid 'speaker_count' value")
                }
            }

            var finalText = result.text
            var responseLanguage = result.detectedLanguage
            var responseSegments = sourceSegments
            // The language of `finalText`, for the corrections. An engine translates into the
            // requested target or into English.
            var textLanguage = options.task == .translate
                ? engineTranslationTarget ?? "en"
                : result.detectedLanguage ?? options.language
            if let targetCode = options.targetLanguage, engineTranslationTarget == nil {
                #if canImport(Translation)
                if #available(macOS 15, *), let ts = translationService as? TranslationService {
                    if let translation = APITranslation.resolve(
                        targetCode: targetCode,
                        detectedLanguage: result.detectedLanguage
                    ) {
                        finalText = try await ts.translate(
                            text: finalText,
                            to: translation.target,
                            source: translation.source,
                            strict: true
                        )
                        if options.responseFormat == "verbose_json" {
                            responseSegments = try await APITranslation.translateSegments(
                                sourceSegments,
                                translation: translation,
                                translateBatch: { texts, target, source in
                                    try await ts.translateBatch(
                                        texts: texts,
                                        to: target,
                                        source: source,
                                        strict: true
                                    )
                                }
                            )
                        }
                        responseLanguage = translation.targetIdentifier
                        textLanguage = translation.targetIdentifier
                    } else {
                        apiLogger.error("API translation target language invalid: \(targetCode, privacy: .public)")
                    }
                } else {
                    return .error(status: 501, message: "Translation requires macOS 15 or later")
                }
                #else
                return .error(status: 501, message: "Translation requires macOS 15 or later")
                #endif
            }

            if options.applyCorrections {
                // Correct the text and the returned segments in one pass so each
                // correction is counted once per request. Dictated dictionary addresses
                // are written first, as in the dictation pipeline.
                let correctsSegments = options.responseFormat == "verbose_json"
                let segmentTexts = correctsSegments ? responseSegments.map(\.text) : []
                let correctedTexts = await MainActor.run {
                    dictionaryService.applyCorrections(
                        to: [dictionaryService.rewriteSpokenEmailAddresses(in: finalText)]
                            + dictionaryService.rewriteSpokenEmailAddresses(inSegments: segmentTexts),
                        language: textLanguage
                    )
                }
                finalText = correctedTexts.first ?? finalText
                if correctsSegments {
                    responseSegments = zip(responseSegments, correctedTexts.dropFirst()).map { segment, correctedText in
                        TranscriptionSegment(
                            text: correctedText,
                            start: segment.start,
                            end: segment.end,
                            speakerLabel: segment.speakerLabel,
                            speakerConfidence: segment.speakerConfidence
                        )
                    }
                }
            }

            let modelId = await resolveResponseModelId(
                override: resolvedOverride,
                engineUsed: result.engineUsed
            )

            if options.responseFormat == "verbose_json" {
                // The engine's own words: dictionary corrections, number formatting and
                // translation change only `text` and `segments`.
                return .json(VerboseTranscript(
                    text: finalText,
                    language: responseLanguage,
                    result: result,
                    model: modelId,
                    segments: responseSegments,
                    includesWords: options.timestampGranularities.contains(.word)
                ))
            } else {
                struct TranscribeResponse: Encodable {
                    let text: String
                    let language: String?
                    let duration: Double
                    let processing_time: Double
                    let engine: String
                    let model: String?
                }

                return .json(TranscribeResponse(
                    text: finalText,
                    language: responseLanguage,
                    duration: result.duration,
                    processing_time: result.processingTime,
                    engine: result.engineUsed,
                    model: modelId
                ))
            }
        } catch {
            if let refusal = Self.managedPolicyRefusal(in: error) {
                return .error(status: 403, message: refusal, code: "forbidden")
            }
            // A strict translation preempted by a newer request is transient:
            // report it as retryable instead of a generic server error.
            #if canImport(Translation)
            if case TranslationError.cancelled = error {
                return .error(status: 503, message: "Translation superseded by a newer request; retry the request")
            }
            #endif
            return .error(status: 500, message: "Transcription failed: \(error.localizedDescription)")
        }
    }

    /// The reason the managed settings refused a request, if they did.
    static func managedPolicyRefusal(in error: Error) -> String? {
        if let refusal = error as? ManagedPolicyRefusal {
            return refusal.reason
        }
        if let refusal = error as? PluginModelDownloadRefusedError {
            return refusal.reason
        }
        if case TranscriptionEngineError.managedPolicyRefused(_, let reason)? = error as? TranscriptionEngineError {
            return reason
        }
        return nil
    }

    // MARK: - Engine/Model Override Resolution

    private struct ResolvedOverride {
        let engineId: String?
        let modelId: String?
    }

    private enum OverrideResolution {
        case use(ResolvedOverride)
        case reject(HTTPResponse)
    }

    /// Resolve per-request `engine` / `model` overrides against the full set of loaded
    /// transcription plugins. Implements the matrix from issue #317:
    ///
    /// - both nil -> use GUI selection
    /// - engine only -> use that engine's default model
    /// - model only -> infer engine by scanning the model catalog across all engines
    /// - both set   -> use as-is
    ///
    /// Also enforces configuration: an unconfigured engine returns 409 by default (to
    /// distinguish "typo" from "needs setup") unless the caller passed `?await_download=1`,
    /// in which case the usual `triggerRestoreModel` retry path is allowed to run.
    @MainActor
    private func resolveEngineModelOverride(
        engine: String?,
        model: String?,
        awaitDownload: Bool
    ) -> OverrideResolution {
        // An enforced pair decides the engine and model; a request for anything else is refused,
        // and so is every request while the pair cannot be used.
        if let enforced = PluginManager.shared.enforcedTranscriptionResolution {
            if let reason = enforced.unavailableReason {
                return .reject(.error(status: 403, message: reason, code: "forbidden"))
            }
            let matchesEngine = engine.map { $0.caseInsensitiveCompare(enforced.resolvedProviderId ?? "") == .orderedSame } ?? true
            let matchesModel = model.map { $0.caseInsensitiveCompare(enforced.resolvedModelId ?? "") == .orderedSame } ?? true
            guard matchesEngine, matchesModel, enforced.resolvedProviderId != nil else {
                return .reject(.error(
                    status: 403,
                    message: "Your organization requires a specific transcription engine and model",
                    code: "forbidden"
                ))
            }
            return .use(ResolvedOverride(engineId: nil, modelId: nil))
        }

        if engine == nil, model == nil {
            return .use(ResolvedOverride(engineId: nil, modelId: nil))
        }

        let engines = PluginManager.shared.transcriptionEngines

        let resolvedEngineId: String?
        if let engine {
            guard let match = engines.first(where: { $0.providerId == engine }) else {
                // Refused engines leave the list, so name the policy instead of an unknown engine.
                if let refusal = PluginManager.shared.transcriptionPolicyRefusal(forProviderId: engine) {
                    return .reject(.error(status: 403, message: refusal, code: "forbidden"))
                }
                return .reject(.error(status: 400, message: "Unknown engine '\(engine)'"))
            }
            resolvedEngineId = match.providerId
        } else if let model {
            let matches = engines.filter { engine in
                engine.modelCatalog.contains(where: { $0.id == model })
            }
            if matches.isEmpty {
                if let refusal = PluginManager.shared.transcriptionPolicyRefusal(forModelId: model) {
                    return .reject(.error(status: 403, message: refusal, code: "forbidden"))
                }
                return .reject(.error(status: 400, message: "Unknown model '\(model)'"))
            }
            if matches.count > 1 {
                let engineIds = matches.map { $0.providerId }.joined(separator: ", ")
                return .reject(.error(
                    status: 400,
                    message: "Ambiguous model id '\(model)' -- matches engines: \(engineIds). Specify 'engine' too."
                ))
            }
            resolvedEngineId = matches[0].providerId
        } else {
            resolvedEngineId = nil
        }

        if let engineId = resolvedEngineId,
           let model,
           let plugin = engines.first(where: { $0.providerId == engineId }) {
            let ids = Set(plugin.modelCatalog.map { $0.id })
            if !ids.isEmpty, !ids.contains(model) {
                return .reject(.error(
                    status: 400,
                    message: "Model '\(model)' is not offered by engine '\(engineId)'"
                ))
            }
        }

        if let engineId = resolvedEngineId,
           let plugin = engines.first(where: { $0.providerId == engineId }),
           !plugin.isConfigured,
           !awaitDownload {
            return .reject(.error(
                status: 409,
                message: "Engine '\(engineId)' is not configured (missing API key or downloaded weights). Pass ?await_download=1 to wait for restore."
            ))
        }

        return .use(ResolvedOverride(engineId: resolvedEngineId, modelId: model))
    }

    @MainActor
    private func resolveResponseModelId(override: ResolvedOverride, engineUsed: String) -> String? {
        if let modelId = override.modelId { return modelId }
        if let engineId = override.engineId,
           let plugin = PluginManager.shared.transcriptionEngine(for: engineId) {
            return plugin.selectedModelId
        }
        if let plugin = PluginManager.shared.transcriptionEngine(for: engineUsed) {
            return plugin.selectedModelId
        }
        return nil
    }

    private func mergedPrompt(requestPrompt: String?, dictionaryPrompt: String?) -> String? {
        let components = [requestPrompt, dictionaryPrompt]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "\n")
    }

    private static func parseBoolean(_ value: String) -> Bool? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            true
        case "0", "false", "no", "off":
            false
        default:
            nil
        }
    }

    private static func hasInvalidJSONBooleanField(_ field: String, in body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let value = object[field] else {
            return false
        }

        return !(value is Bool) && !(value is NSNull)
    }

    // MARK: - GET /v1/status

    private func handleStatus(_ request: HTTPRequest) async -> HTTPResponse {
        let providerId = await modelManager.selectedProviderId
        let modelId = await modelManager.selectedModelId
        let isReady = await modelManager.isModelReady
        let supportsStreaming = await modelManager.supportsStreaming
        let supportsTranslation = await modelManager.supportsTranslation

        struct StatusResponse: Encodable {
            let status: String
            let engine: String?
            let model: String?
            let api_version: String
            let supports_workflow_dictation: Bool
            let supports_streaming: Bool
            let supports_translation: Bool
            let supports_browser_context: Bool
            let capabilities: [String]
            let remote_writing_allowed: Bool
        }

        let response = StatusResponse(
            status: isReady ? "ready" : "no_model",
            engine: providerId,
            model: modelId,
            api_version: "1.2",
            supports_workflow_dictation: true,
            supports_streaming: supportsStreaming,
            supports_translation: supportsTranslation,
            supports_browser_context: true,
            capabilities: ["transcribe", "llm", "workflows"],
            remote_writing_allowed: UserDefaults.standard.bool(forKey: UserDefaultsKeys.remoteLinkWritingAllowed)
        )
        return .json(response)
    }

    // MARK: - GET /v1/models

    private struct ModelActionRequest: Decodable {
        let engine: String
        let model: String?
    }

    private struct ModelActionResponse: Encodable {
        let engine: String
        let model: String?
        let status: String
    }

    @MainActor
    private func handleModels(_ request: HTTPRequest) async -> HTTPResponse {
        struct ModelEntry: Encodable {
            let id: String
            let engine: String
            let engine_name: String
            let name: String
            let size_description: String
            let language_count: Int
            let status: String
            let selected: Bool
            let downloaded: Bool?
            let loaded: Bool?
        }

        let selectedProviderId = modelManager.selectedProviderId
        var models: [ModelEntry] = []

        for engine in PluginManager.shared.transcriptionEngines {
            let isSelected = engine.providerId == selectedProviderId
            for model in engine.modelCatalog {
                models.append(ModelEntry(
                    id: model.id,
                    engine: engine.providerId,
                    engine_name: engine.providerDisplayName,
                    name: model.displayName,
                    size_description: model.sizeDescription,
                    language_count: model.languageCount,
                    status: engine.isConfigured ? "ready" : "not_configured",
                    selected: isSelected && engine.selectedModelId == model.id,
                    downloaded: model.downloaded,
                    loaded: model.loaded
                ))
            }
        }

        struct ModelsResponse: Encodable { let models: [ModelEntry] }
        return .json(ModelsResponse(models: models))
    }

    // MARK: - POST /v1/models/load

    @MainActor
    private func handleLoadModel(_ request: HTTPRequest) async -> HTTPResponse {
        let payload: ModelActionRequest
        do {
            payload = try JSONDecoder().decode(ModelActionRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Expected JSON with 'engine' and 'model'")
        }

        let engineId = payload.engine.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelId = payload.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !engineId.isEmpty, !modelId.isEmpty else {
            return .error(status: 400, message: "Both 'engine' and 'model' are required")
        }
        // An enforced pair decides the model in use, so another model would never be used.
        if let enforced = PluginManager.shared.enforcedTranscriptionResolution {
            if let reason = enforced.unavailableReason {
                return .error(status: 403, message: reason, code: "forbidden")
            }
            guard engineId.caseInsensitiveCompare(enforced.resolvedProviderId ?? "") == .orderedSame,
                  modelId.caseInsensitiveCompare(enforced.resolvedModelId ?? "") == .orderedSame else {
                return .error(
                    status: 403,
                    message: "Your organization requires a specific transcription engine and model",
                    code: "forbidden"
                )
            }
        }

        do {
            try await modelManager.loadModel(engineId, modelId: modelId)
            return .json(ModelActionResponse(engine: engineId, model: modelId, status: "ready"))
        } catch ModelLifecycleError.engineNotFound {
            return .error(status: 404, message: "Engine '\(engineId)' was not found")
        } catch ModelLifecycleError.modelNotFound {
            return .error(status: 404, message: "Model '\(modelId)' was not found for engine '\(engineId)'")
        } catch ModelLifecycleError.loadUnsupported {
            return .error(status: 409, message: "Engine '\(engineId)' does not support explicit model loading")
        } catch {
            return .error(status: 409, message: error.localizedDescription)
        }
    }

    // MARK: - POST /v1/models/unload

    @MainActor
    private func handleUnloadModel(_ request: HTTPRequest) async -> HTTPResponse {
        let payload: ModelActionRequest
        do {
            payload = try JSONDecoder().decode(ModelActionRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Expected JSON with 'engine'")
        }

        let engineId = payload.engine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !engineId.isEmpty else {
            return .error(status: 400, message: "'engine' is required")
        }

        do {
            let modelId = try modelManager.unloadModel(engineId)
            return .json(ModelActionResponse(engine: engineId, model: modelId, status: "unloaded"))
        } catch ModelLifecycleError.engineNotFound {
            return .error(status: 404, message: "Engine '\(engineId)' was not found")
        } catch ModelLifecycleError.unloadUnsupported {
            return .error(status: 409, message: "Engine '\(engineId)' does not support unloading")
        } catch {
            return .error(status: 409, message: error.localizedDescription)
        }
    }

    // MARK: - DELETE /v1/models

    @MainActor
    private func handleDeleteModel(_ request: HTTPRequest) async -> HTTPResponse {
        let engineId = request.queryParams["engine"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let modelId = request.queryParams["model"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !engineId.isEmpty, !modelId.isEmpty else {
            return .error(status: 400, message: "Both 'engine' and 'model' query parameters are required")
        }

        guard let loadedPlugin = PluginManager.shared.loadedPlugins.first(where: {
            PluginManager.shared.transcriptionProviderIds(exposedBy: $0.instance).contains(engineId)
        }) else {
            return .error(status: 404, message: "Engine '\(engineId)' was not found")
        }

        do {
            try await PluginManager.shared.deleteDownloadedModel(
                pluginId: loadedPlugin.manifest.id,
                modelId: modelId
            )
            return .json(ModelActionResponse(engine: engineId, model: modelId, status: "deleted"))
        } catch PluginModelManagementError.modelNotFound {
            return .error(status: 404, message: "Downloaded model '\(modelId)' was not found")
        } catch PluginModelManagementError.unsupported {
            return .error(status: 409, message: "Engine '\(engineId)' does not support deleting downloaded models")
        } catch {
            return .error(status: 409, message: error.localizedDescription)
        }
    }

    // MARK: - GET /v1/history

    private func handleGetHistory(_ request: HTTPRequest) async -> HTTPResponse {
        await Self.historyResponse(request, historyService: historyService, speakerVoices: speakerVoices)
    }

    @MainActor
    static func historyResponse(
        _ request: HTTPRequest, historyService: HistoryService, speakerVoices: SpeakerVoiceProfileService?
    ) -> HTTPResponse {
        let searchText = request.queryParams["q"] ?? ""
        let limit = max(min(Int(request.queryParams["limit"] ?? "") ?? 50, 200), 0)
        let offset = max(Int(request.queryParams["offset"] ?? "") ?? 0, 0)

        let includesSpeakerSegments = request.queryParams["include"]?
            .split(separator: ",")
            .contains("speaker_segments") == true

        let page = historyService.fetchPage(
            query: HistoryQuery(searchText: searchText),
            offset: offset,
            limit: limit
        )

        struct SpeakerEntry: Encodable {
            let id: String
            let name: String
            /// A name a voice profile suggested and nobody confirmed yet.
            let suggested_name: String?
            let profile_id: UUID?
            let voice_state: String?
        }

        struct SpeakerSegmentEntry: Encodable {
            let start: Double
            let end: Double
            let speaker: String?
            let text: String
        }

        struct LLMUsageProviderEntry: Encodable {
            let provider: String
            let provider_name: String?
            let model: String?
            let requests: Int
            /// Absent when no request to this provider and model reported it.
            let input_tokens: Int?
            let output_tokens: Int?
        }

        struct LLMUsageEntry: Encodable {
            /// Sums over `providers`; absent when no request reported them.
            let input_tokens: Int?
            let output_tokens: Int?
            let requests: Int
            let providers: [LLMUsageProviderEntry]
        }

        struct HistoryEntry: Encodable {
            let id: String
            let text: String
            let raw_text: String
            let timestamp: Date
            let app_name: String?
            let app_bundle_id: String?
            let app_url: String?
            let duration: Double
            let language: String?
            let engine: String
            let model: String?
            let words_count: Int
            /// The Recorder's `recording_id`, for records the Recorder made.
            let recording_id: String?
            /// `pending`, `ready`, or `failed`; absent without speaker detection.
            let speaker_state: String?
            let transcript_revision: UUID?
            let transcript_version: String?
            let speakers: [SpeakerEntry]?
            /// Only with `include=speaker_segments`.
            let speaker_segments: [SpeakerSegmentEntry]?
            /// The LLM requests behind the text; absent when none were recorded.
            let llm_usage: LLMUsageEntry?
        }


        struct HistoryResponse: Encodable {
            let entries: [HistoryEntry]
            let total: Int
            let limit: Int
            let offset: Int
        }

        let entries = page.records.map { record in
            let transcript = record.speakerTranscriptState == nil ? nil : record.speakerTranscript
            let names = record.speakerNames
            let states = transcript.flatMap { speakerVoices?.automationStates(record: record, transcript: $0) } ?? [:]
            return HistoryEntry(
                id: record.id.uuidString,
                text: record.finalText,
                raw_text: record.rawText,
                timestamp: record.timestamp,
                app_name: record.appName,
                app_bundle_id: record.appBundleIdentifier,
                app_url: record.appURL,
                duration: record.durationSeconds,
                language: record.language,
                engine: record.engineUsed,
                model: record.modelUsed,
                words_count: record.wordsCount,
                recording_id: record.recorderRecordingID?.uuidString,
                speaker_state: record.speakerTranscriptState?.rawValue,
                transcript_revision: transcript?.revision,
                transcript_version: states.values.first?.transcript_version ?? transcript?.automationVersion,
                speakers: transcript?.speakerIDs.map { speakerID in
                    // Unnamed speakers get the fixed `Speaker N`, not the localized default name.
                    // A name only suggested by a voice profile is a guess: it is returned
                    // separately and never as the speaker's name.
                    let entry = names?.entries.first { $0.speakerID == speakerID }
                    let isSuggestion = entry?.isSuggestion == true
                    return SpeakerEntry(
                        id: speakerID,
                        name: (isSuggestion ? nil : entry?.displayName)
                            ?? SpeakerTranscriptBuilder.outputLabel(for: speakerID),
                        suggested_name: isSuggestion ? entry?.displayName : nil,
                        profile_id: states[speakerID]?.profile_id,
                        voice_state: states[speakerID]?.voice_state
                    )
                },
                speaker_segments: includesSpeakerSegments
                    ? transcript?.segments.map {
                        SpeakerSegmentEntry(start: $0.start, end: $0.end, speaker: $0.speakerID, text: $0.text)
                    }
                    : nil,
                llm_usage: record.llmUsage.map { usage in
                    LLMUsageEntry(
                        input_tokens: usage.inputTokens,
                        output_tokens: usage.outputTokens,
                        requests: usage.requestCount,
                        providers: usage.entries.map {
                            LLMUsageProviderEntry(
                                provider: $0.providerId,
                                provider_name: $0.providerName,
                                model: $0.model,
                                requests: $0.requestCount,
                                input_tokens: $0.inputTokens,
                                output_tokens: $0.outputTokens
                            )
                        }
                    )
                }
            )
        }

        return .json(HistoryResponse(
            entries: entries,
            total: page.totalCount,
            limit: limit,
            offset: page.offset
        ))
    }

    // MARK: - DELETE /v1/history

    private func handleDeleteHistory(_ request: HTTPRequest) async -> HTTPResponse {
        guard let idString = request.queryParams["id"],
              let uuid = UUID(uuidString: idString) else {
            return .error(status: 400, message: "Missing or invalid 'id' query parameter")
        }

        let historyService = self.historyService
        return await MainActor.run {
            guard historyService.deleteRecord(withID: uuid) else {
                return .error(status: 404, message: "History entry not found")
            }
            return .json(["deleted": true])
        }
    }

    // MARK: - /v1/dictionary/terms

    private func handleGetDictionaryTerms(_ request: HTTPRequest) async -> HTTPResponse {
        struct DictionaryTermEntryResponse: Encodable {
            let term: String
            let ctc_min_similarity: Float?
        }

        struct DictionaryTermsResponse: Encodable {
            let terms: [String]
            let term_entries: [DictionaryTermEntryResponse]
            let count: Int
        }

        return await MainActor.run {
            let termHints = dictionaryService.enabledTermHints()
            let terms = termHints.map(\.text)
            let entries = termHints.map {
                DictionaryTermEntryResponse(term: $0.text, ctc_min_similarity: $0.ctcMinSimilarity)
            }
            return .json(DictionaryTermsResponse(terms: terms, term_entries: entries, count: terms.count))
        }
    }

    private func handlePutDictionaryTerms(_ request: HTTPRequest) async -> HTTPResponse {
        struct DictionaryTermEntryRequest: Decodable {
            let term: String
            let ctcMinSimilarity: Float?

            enum CodingKeys: String, CodingKey {
                case term
                case ctcMinSimilarity
                case ctc_min_similarity
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                term = try container.decode(String.self, forKey: .term)
                ctcMinSimilarity = try container.decodeIfPresent(Float.self, forKey: .ctc_min_similarity)
                    ?? container.decodeIfPresent(Float.self, forKey: .ctcMinSimilarity)
            }
        }

        struct DictionaryTermsRequest: Decodable {
            let terms: [String]?
            let termEntries: [DictionaryTermEntryRequest]?
            let replace: Bool?

            enum CodingKeys: String, CodingKey {
                case terms
                case termEntries = "term_entries"
                case replace
            }
        }

        struct DictionaryTermEntryResponse: Encodable {
            let term: String
            let ctc_min_similarity: Float?
        }

        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: DictionaryTermsRequest
        do {
            payload = try JSONDecoder().decode(DictionaryTermsRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Invalid JSON body")
        }

        struct DictionaryTermsResponse: Encodable {
            let terms: [String]
            let term_entries: [DictionaryTermEntryResponse]
            let count: Int
        }

        guard payload.terms != nil || payload.termEntries != nil else {
            return .error(status: 400, message: "Missing 'terms' or 'term_entries'")
        }
        guard payload.terms == nil || payload.termEntries == nil else {
            return .error(status: 400, message: "Use either 'terms' or 'term_entries', not both")
        }

        do {
            return try await MainActor.run {
                if let termEntries = payload.termEntries {
                    try dictionaryService.setAPITermEntries(
                        termEntries.map { (term: $0.term, ctcMinSimilarity: $0.ctcMinSimilarity) },
                        replaceExisting: payload.replace ?? false
                    )
                } else if let terms = payload.terms {
                    try dictionaryService.setAPITerms(terms, replaceExisting: payload.replace ?? false)
                }

                let termHints = dictionaryService.enabledTermHints()
                let terms = termHints.map(\.text)
                let entries = termHints.map {
                    DictionaryTermEntryResponse(term: $0.text, ctc_min_similarity: $0.ctcMinSimilarity)
                }
                return .json(DictionaryTermsResponse(terms: terms, term_entries: entries, count: terms.count))
            }
        } catch {
            return .error(status: 500, message: "Failed to save dictionary: \(error.localizedDescription)")
        }
    }

    private func handleDeleteDictionaryTerms(_ request: HTTPRequest) async -> HTTPResponse {
        struct DeleteDictionaryTermRequest: Decodable {
            let term: String
        }

        struct DeleteResponse: Encodable {
            let deleted: Bool
            let count: Int
        }

        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: DeleteDictionaryTermRequest
        do {
            payload = try JSONDecoder().decode(DeleteDictionaryTermRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Invalid JSON body")
        }

        let term = payload.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else {
            return .error(status: 400, message: "Missing or empty 'term'")
        }

        do {
            return try await MainActor.run {
                let deleted = try dictionaryService.deleteAPITerm(term)
                let terms = dictionaryService.enabledTerms()
                return .json(DeleteResponse(deleted: deleted, count: terms.count))
            }
        } catch {
            return .error(status: 500, message: "Failed to save dictionary: \(error.localizedDescription)")
        }
    }

    // MARK: - /v1/dictionary/corrections

    private struct DictionaryCorrectionEntry: Encodable {
        let original: String
        let replacement: String
        let caseSensitive: Bool
        let isRegex: Bool
    }

    private struct DictionaryCorrectionsResponse: Encodable {
        let corrections: [DictionaryCorrectionEntry]
        let count: Int
    }

    private func handleGetDictionaryCorrections(_ request: HTTPRequest) async -> HTTPResponse {
        await MainActor.run {
            dictionaryCorrectionsResponse()
        }
    }

    private func handlePutDictionaryCorrections(_ request: HTTPRequest) async -> HTTPResponse {
        struct DictionaryCorrectionRequest: Decodable {
            let original: String
            let replacement: String
            let caseSensitive: Bool?
            let isRegex: Bool?
        }

        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: DictionaryCorrectionRequest
        do {
            payload = try JSONDecoder().decode(DictionaryCorrectionRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Invalid JSON body")
        }

        let isRegex = payload.isRegex ?? false
        let original = isRegex ? payload.original : payload.original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else {
            return .error(status: 400, message: "Missing or empty 'original'")
        }
        if isRegex, (try? NSRegularExpression(pattern: original)) == nil {
            return .error(status: 400, message: "Invalid regular expression")
        }

        do {
            return try await MainActor.run {
                try dictionaryService.upsertAPICorrection(
                    original: original,
                    replacement: payload.replacement,
                    caseSensitive: payload.caseSensitive ?? false,
                    isRegex: isRegex
                )
                return dictionaryCorrectionsResponse()
            }
        } catch {
            return .error(status: 500, message: "Failed to save dictionary: \(error.localizedDescription)")
        }
    }

    private func handleDeleteDictionaryCorrections(_ request: HTTPRequest) async -> HTTPResponse {
        struct DeleteDictionaryCorrectionRequest: Decodable {
            let original: String
            let isRegex: Bool?
        }

        struct DeleteResponse: Encodable {
            let deleted: Bool
            let count: Int
        }

        guard !request.body.isEmpty else {
            return .error(status: 400, message: "Missing JSON body")
        }

        let payload: DeleteDictionaryCorrectionRequest
        do {
            payload = try JSONDecoder().decode(DeleteDictionaryCorrectionRequest.self, from: request.body)
        } catch {
            return .error(status: 400, message: "Invalid JSON body")
        }

        let isRegex = payload.isRegex ?? false
        let original = isRegex ? payload.original : payload.original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else {
            return .error(status: 400, message: "Missing or empty 'original'")
        }

        do {
            return try await MainActor.run {
                let deleted = try dictionaryService.deleteAPICorrection(original: original, isRegex: isRegex)
                let count = dictionaryService.corrections.count
                return .json(DeleteResponse(deleted: deleted, count: count))
            }
        } catch {
            return .error(status: 500, message: "Failed to save dictionary: \(error.localizedDescription)")
        }
    }

    @MainActor
    private func dictionaryCorrectionsResponse() -> HTTPResponse {
        let corrections = dictionaryService.corrections.map {
            DictionaryCorrectionEntry(
                original: $0.original,
                replacement: $0.replacement ?? "",
                caseSensitive: $0.caseSensitive,
                isRegex: $0.isRegex
            )
        }
        return .json(DictionaryCorrectionsResponse(corrections: corrections, count: corrections.count))
    }

    // MARK: - GET /v1/rules

    private func handleGetRules(_ request: HTTPRequest) async -> HTTPResponse {
        let workflowService = self.workflowService
        return await MainActor.run {
            struct RuleEntry: Encodable {
                let id: String
                let name: String
                let is_enabled: Bool
                let priority: Int
                let bundle_identifiers: [String]
                let url_patterns: [String]
                let input_language: String?
                let language_mode: String
                let language_hints: [String]
                let translation_target_language: String?
            }

            struct RulesResponse: Encodable {
                let rules: [RuleEntry]
                let profiles: [RuleEntry]
            }

            let entries = workflowService.workflows.map { workflow in
                let selection = workflow.inputLanguageSelection
                let legacyInputLanguage: String?
                switch selection {
                case .auto:
                    legacyInputLanguage = "auto"
                case .exact(let code):
                    legacyInputLanguage = code
                case .inheritGlobal, .hints:
                    legacyInputLanguage = nil
                }

                return RuleEntry(
                    id: workflow.id.uuidString,
                    name: workflow.name,
                    is_enabled: workflow.isEnabled,
                    priority: workflow.sortOrder,
                    bundle_identifiers: workflow.trigger?.appBundleIdentifiers ?? [],
                    url_patterns: workflow.trigger?.websitePatterns ?? [],
                    input_language: legacyInputLanguage,
                    language_mode: selection.mode.rawValue,
                    language_hints: selection.selectedCodes,
                    translation_target_language: workflow.translationTargetLanguage
                )
            }

            return .json(RulesResponse(rules: entries, profiles: entries))
        }
    }

    // MARK: - PUT /v1/rules/toggle

    private func handleToggleRule(_ request: HTTPRequest) async -> HTTPResponse {
        guard let idString = request.queryParams["id"],
              let uuid = UUID(uuidString: idString) else {
            return .error(status: 400, message: "Missing or invalid 'id' query parameter")
        }

        let workflowService = self.workflowService
        return await MainActor.run {
            guard let workflow = workflowService.workflows.first(where: { $0.id == uuid }) else {
                return .error(status: 404, message: "Rule not found")
            }

            workflowService.toggleWorkflow(workflow)

            struct ToggleResponse: Encodable {
                let id: String
                let name: String
                let rule_name: String
                let profile_name: String
                let is_enabled: Bool
            }

            return .json(ToggleResponse(
                id: workflow.id.uuidString,
                name: workflow.name,
                rule_name: workflow.name,
                profile_name: workflow.name,
                is_enabled: workflow.isEnabled
            ))
        }
    }

    // MARK: - DELETE /v1/workflows/{id}

    /// Deletes any workflow, also a disabled one, the way Settings > Workflows does.
    private func handleDeleteWorkflow(_ request: HTTPRequest) async -> HTTPResponse {
        guard let id = UUID(uuidString: request.lastPathSegment) else {
            return .error(status: 400, message: "Invalid workflow ID")
        }

        let workflowService = self.workflowService
        return await MainActor.run {
            guard let workflow = workflowService.workflow(id: id) else {
                return .error(status: 404, message: "Workflow not found", code: "workflow_not_found")
            }

            workflowService.deleteWorkflow(workflow)

            struct DeleteResponse: Encodable {
                let id: String
            }

            return .json(DeleteResponse(id: id.uuidString))
        }
    }

    // MARK: - POST /v1/dictation/start

    private struct DictationStartRequest: Decodable {
        let workflowId: String?

        enum CodingKeys: String, CodingKey {
            case workflowId = "workflow_id"
        }
    }

    private struct DictationStartPreparation: Sendable {
        let id: UUID?
        let workflowID: UUID?
        let workflowName: String?
        let errorStatus: Int?
        let errorMessage: String?

        static func start(id: UUID, workflowID: UUID?, workflowName: String?) -> Self {
            Self(
                id: id,
                workflowID: workflowID,
                workflowName: workflowName,
                errorStatus: nil,
                errorMessage: nil
            )
        }

        static func failure(status: Int, message: String) -> Self {
            Self(
                id: nil,
                workflowID: nil,
                workflowName: nil,
                errorStatus: status,
                errorMessage: message
            )
        }
    }

    private func handleStartDictation(_ request: HTTPRequest) async -> HTTPResponse {
        let payload: DictationStartRequest?
        if request.body.isEmpty {
            payload = nil
        } else {
            guard let decoded = try? JSONDecoder().decode(DictationStartRequest.self, from: request.body) else {
                return .error(status: 400, message: "Invalid JSON body")
            }
            payload = decoded
        }

        let dictationViewModel = self.dictationViewModel
        let workflowService = self.workflowService
        let preparation = await MainActor.run {
            guard dictationViewModel.canStartAPIRecording else {
                return DictationStartPreparation.failure(
                    status: 409,
                    message: "Dictation is not idle"
                )
            }

            let workflowID: UUID?
            let workflowName: String?
            if let workflowId = payload?.workflowId {
                guard !workflowId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let uuid = UUID(uuidString: workflowId) else {
                    return DictationStartPreparation.failure(
                        status: 400,
                        message: "Missing or invalid 'workflow_id'"
                    )
                }
                guard let requestedWorkflow = workflowService.workflow(id: uuid) else {
                    return DictationStartPreparation.failure(
                        status: 404,
                        message: "Workflow not found"
                    )
                }
                guard requestedWorkflow.isEnabled else {
                    return DictationStartPreparation.failure(
                        status: 409,
                        message: "Workflow is disabled"
                    )
                }
                workflowID = requestedWorkflow.id
                workflowName = requestedWorkflow.name
            } else {
                workflowID = nil
                workflowName = nil
            }

            let id = dictationViewModel.apiStartRecording(forcedWorkflowId: workflowID)
            if let session = dictationViewModel.apiDictationSession(id: id), session.status == .failed {
                return DictationStartPreparation.failure(
                    status: 409,
                    message: session.error ?? "Failed to start dictation"
                )
            }
            return DictationStartPreparation.start(
                id: id,
                workflowID: workflowID,
                workflowName: workflowName
            )
        }
        if let errorStatus = preparation.errorStatus,
           let errorMessage = preparation.errorMessage {
            return .error(status: errorStatus, message: errorMessage)
        }

        guard let id = preparation.id else {
            return .error(status: 500, message: "Failed to reserve dictation session")
        }
        await dictationViewModel.apiWaitForRecordingReadiness()
        let failedMessage: String? = await MainActor.run {
            if let session = dictationViewModel.apiDictationSession(id: id), session.status == .failed {
                return session.error ?? "Failed to start dictation"
            }
            return nil
        }
        if let failedMessage {
            return .error(status: 409, message: failedMessage)
        }

        struct StartResponse: Encodable {
            let id: String
            let status: String
            let workflow_id: String?
            let workflow_name: String?
        }
        return .json(StartResponse(
            id: id.uuidString,
            status: "recording",
            workflow_id: preparation.workflowID?.uuidString,
            workflow_name: preparation.workflowName
        ))
    }

    // MARK: - POST /v1/dictation/stop

    private func handleStopDictation(_ request: HTTPRequest) async -> HTTPResponse {
        let dictationViewModel = self.dictationViewModel
        return await MainActor.run {
            guard dictationViewModel.isRecording else {
                return .error(status: 409, message: "Not recording")
            }
            guard let id = dictationViewModel.apiStopRecording() else {
                return .error(status: 500, message: "Missing active dictation session")
            }

            struct StopResponse: Encodable {
                let id: String
                let status: String
            }
            return .json(StopResponse(id: id.uuidString, status: "stopped"))
        }
    }

    // MARK: - GET /v1/dictation/status

    private func handleDictationStatus(_ request: HTTPRequest) async -> HTTPResponse {
        let dictationViewModel = self.dictationViewModel
        return await MainActor.run {
            struct DictationStatusResponse: Encodable {
                let state: String
                let is_recording: Bool
                let active_model: String?
                let active_workflow: String?
                let active_workflow_id: String?
            }
            return .json(DictationStatusResponse(
                state: dictationViewModel.apiStateName,
                is_recording: dictationViewModel.isRecording,
                active_model: dictationViewModel.apiActiveModelId,
                active_workflow: dictationViewModel.activeRuleName,
                active_workflow_id: dictationViewModel.activeWorkflowId?.uuidString
            ))
        }
    }

    // MARK: - PUT /v1/browser/context

    private struct BrowserContextRequest: Decodable {
        let clientId: String
        let focused: Bool
        let url: String?
        let title: String?

        enum CodingKeys: String, CodingKey {
            case clientId = "client_id"
            case focused
            case url
            case title
        }
    }

    private func handlePutBrowserContext(_ request: HTTPRequest) async -> HTTPResponse {
        guard let payload = try? JSONDecoder().decode(BrowserContextRequest.self, from: request.body) else {
            return .error(status: 400, message: "Invalid JSON body")
        }
        let clientID = payload.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty, clientID.count <= 128 else {
            return .error(status: 400, message: "Missing or invalid 'client_id'")
        }

        // New tabs and browser pages such as chrome://settings show no website.
        let url = payload.url.flatMap(BrowserURLResolver.validURL)
        let title = payload.title
            .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(512)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let report = await browserExtensionContext.report(
            clientID: clientID,
            focused: payload.focused,
            url: url,
            title: title
        )

        struct BrowserContextResponse: Encodable {
            let status: String
            let app_bundle_id: String?
            let url: String?
        }
        let status = if !payload.focused {
            "cleared"
        } else if report != nil {
            "active"
        } else {
            "ignored"
        }
        // Without the page address, only whether one arrived: Safari leaves it out until the
        // user grants the extension access to the website.
        apiLogger.debug(
            "Browser context report: status=\(status, privacy: .public), bundle=\(report?.bundleIdentifier ?? "nil", privacy: .public), hasURL=\(url != nil, privacy: .public), hasTitle=\(title != nil, privacy: .public)"
        )
        return .json(BrowserContextResponse(
            status: status,
            app_bundle_id: report?.bundleIdentifier,
            url: report?.url?.absoluteString
        ))
    }

    // MARK: - GET /v1/dictation/transcription

    private func handleDictationTranscription(_ request: HTTPRequest) async -> HTTPResponse {
        guard let idString = request.queryParams["id"],
              let uuid = UUID(uuidString: idString) else {
            return .error(status: 400, message: "Missing or invalid 'id' query parameter")
        }

        let dictationViewModel = self.dictationViewModel
        return await MainActor.run {
            guard let session = dictationViewModel.apiDictationSession(id: uuid) else {
                return .error(status: 404, message: "Dictation session not found")
            }

            struct DictationTranscriptionPayload: Encodable {
                let text: String
                let raw_text: String
                let timestamp: Date
                let app_name: String?
                let app_bundle_id: String?
                let app_url: String?
                let duration: Double
                let language: String?
                let engine: String
                let model: String?
                let words_count: Int
            }

            struct DictationLatencyPayload: Encodable {
                let complete: Bool
                let failed: Bool
                let engine_ready_at_start: Bool?
                let input_transport: String?
                let request_to_first_audio_buffer_ms: Double?
                let preroll_ms: Double
                let recording_seconds: Double?
                let stop_to_final_transcript_ms: Double?
                let post_processing_ms: Double?
                let llm_post_processing: Bool?
                let stop_to_insertion_ms: Double?
                let insertion: String?
                let paste_verification: String?
                let paste_verification_failure: String?
                let stop_to_verified_insertion_ms: Double?
                let stop_to_clipboard_restored_ms: Double?
                let engine: String?
                let model: String?
                let used_live_result: Bool?
            }

            struct DictationTranscriptionResponse: Encodable {
                let id: String
                let status: String
                let transcription: DictationTranscriptionPayload?
                let error: String?
                let latency: DictationLatencyPayload?
            }

            let transcription = session.transcription.map {
                DictationTranscriptionPayload(
                    text: $0.text,
                    raw_text: $0.rawText,
                    timestamp: $0.timestamp,
                    app_name: $0.appName,
                    app_bundle_id: $0.appBundleIdentifier,
                    app_url: $0.appURL,
                    duration: $0.duration,
                    language: $0.language,
                    engine: $0.engine,
                    model: $0.model,
                    words_count: $0.wordsCount
                )
            }

            let latency = dictationViewModel.apiDictationLatency(id: uuid).map { trace in
                let pasteVerificationFailure: String? = if case .unverified(let reason)? = trace.pasteVerification {
                    reason
                } else {
                    nil
                }
                return DictationLatencyPayload(
                    complete: trace.isComplete,
                    failed: trace.failed,
                    engine_ready_at_start: trace.engineReadyAtStart,
                    input_transport: trace.inputTransport,
                    request_to_first_audio_buffer_ms: trace.requestToFirstAudioBufferMs,
                    preroll_ms: trace.prerollMs,
                    recording_seconds: trace.recordingSeconds,
                    stop_to_final_transcript_ms: trace.stopToFinalTranscriptMs,
                    post_processing_ms: trace.postProcessingMs,
                    llm_post_processing: trace.llmPostProcessing,
                    stop_to_insertion_ms: trace.stopToInsertionMs,
                    insertion: trace.insertion?.rawValue,
                    paste_verification: trace.pasteVerification?.name,
                    paste_verification_failure: pasteVerificationFailure,
                    stop_to_verified_insertion_ms: trace.stopToVerifiedInsertionMs,
                    stop_to_clipboard_restored_ms: trace.stopToClipboardRestoredMs,
                    engine: trace.engine,
                    model: trace.model,
                    used_live_result: trace.usedLiveResult
                )
            }

            return .json(DictationTranscriptionResponse(
                id: session.id.uuidString,
                status: session.status.rawValue,
                transcription: transcription,
                error: session.error,
                latency: latency
            ))
        }
    }

    // MARK: - POST /v1/recorder/start

    private func handleStartRecorder(_ request: HTTPRequest) async -> HTTPResponse {
        let micEnabled: Bool?
        let systemAudioEnabled: Bool?
        do {
            micEnabled = try parseOptionalBooleanQuery(request, name: "mic")
            systemAudioEnabled = try parseOptionalBooleanQuery(request, name: "system_audio")
        } catch {
            return .error(status: 400, message: error.localizedDescription)
        }

        do {
            let id = try await audioRecorderViewModel.apiStartRecording(
                micEnabled: micEnabled,
                systemAudioEnabled: systemAudioEnabled
            )

            struct StartResponse: Encodable {
                let id: String
                let status: String
            }
            return .json(StartResponse(id: id.uuidString, status: "recording"))
        } catch AudioRecorderViewModel.RecorderAPIError.noSourceEnabled {
            return .error(status: 400, message: AudioRecorderViewModel.RecorderAPIError.noSourceEnabled.localizedDescription)
        } catch AudioRecorderViewModel.RecorderAPIError.alreadyRecording {
            return .error(status: 409, message: AudioRecorderViewModel.RecorderAPIError.alreadyRecording.localizedDescription)
        } catch AudioRecorderViewModel.RecorderAPIError.finalizing {
            return .error(status: 409, message: AudioRecorderViewModel.RecorderAPIError.finalizing.localizedDescription)
        } catch {
            return .error(status: 409, message: error.localizedDescription)
        }
    }

    // MARK: - POST /v1/recorder/stop

    private func handleStopRecorder(_ request: HTTPRequest) async -> HTTPResponse {
        do {
            let id = try await audioRecorderViewModel.apiStopRecording()

            struct StopResponse: Encodable {
                let id: String
                let status: String
            }
            return .json(StopResponse(id: id.uuidString, status: "finalizing"))
        } catch {
            return .error(status: 409, message: error.localizedDescription)
        }
    }

    // MARK: - GET /v1/recorder/status

    private func handleRecorderStatus(_ request: HTTPRequest) async -> HTTPResponse {
        let recording = await audioRecorderViewModel.apiRecorderIsRecording

        struct RecorderStatusResponse: Encodable {
            let recording: Bool
        }
        return .json(RecorderStatusResponse(recording: recording))
    }

    // MARK: - GET /v1/recorder/session

    private func handleRecorderSession(_ request: HTTPRequest) async -> HTTPResponse {
        guard let idString = request.queryParams["id"],
              let uuid = UUID(uuidString: idString) else {
            return .error(status: 400, message: "Missing or invalid 'id' query parameter")
        }
        guard let session = await audioRecorderViewModel.apiRecorderSession(id: uuid) else {
            return .error(status: 404, message: "Recorder session not found")
        }

        struct RecorderSessionResponse: Encodable {
            let id: String
            let status: String
            let text: String?
            let output_file: String?
            let error: String?
        }
        return .json(RecorderSessionResponse(
            id: session.id.uuidString,
            status: session.status.rawValue,
            text: session.text,
            output_file: session.outputFile,
            error: session.error
        ))
    }

    // MARK: - GET /v1/recorder/recordings

    static func recorderRecordingsResponse(
        for request: HTTPRequest, recorder: AudioRecorderViewModel
    ) async -> HTTPResponse {
        let since: Date?
        if let value = request.queryParams["since"] {
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 {
                since = Date(timeIntervalSince1970: seconds)
            } else {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let fractionalDate = formatter.date(from: value)
                formatter.formatOptions = [.withInternetDateTime]
                guard let date = fractionalDate ?? formatter.date(from: value) else {
                    return .error(status: 400, message: "Invalid 'since': use Unix seconds or an ISO 8601 timestamp")
                }
                since = date
            }
        } else {
            since = nil
        }

        struct RecordingsResponse: Encodable {
            let recordings: [RecorderTranscriptReadyPayload]
        }
        do {
            return .json(RecordingsResponse(recordings: try await recorder.apiRecorderRecordings(since: since)))
        } catch {
            apiLogger.error("Recorder completion lookup failed: \(error.localizedDescription, privacy: .public)")
            // Do not silently skip unreadable receipts: consumers could advance their cursor past them.
            return .error(status: 500, message: "Could not read completed Recorder transcripts")
        }
    }

    // MARK: - Helpers

    private enum BooleanQueryError: LocalizedError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let name):
                "Invalid '\(name)' query parameter"
            }
        }
    }

    private func parseOptionalBooleanQuery(_ request: HTTPRequest, name: String) throws -> Bool? {
        guard let value = request.queryParams[name] else { return nil }
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1":
            return true
        case "false", "0":
            return false
        default:
            throw BooleanQueryError.invalid(name)
        }
    }

    private func extractBoundary(from contentType: String) -> String? {
        for part in contentType.components(separatedBy: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var boundary = String(trimmed.dropFirst("boundary=".count))
                if boundary.hasPrefix("\"") && boundary.hasSuffix("\"") {
                    boundary = String(boundary.dropFirst().dropLast())
                }
                return boundary
            }
        }
        return nil
    }

    private func extensionFromMIME(_ mime: String) -> String {
        let lower = mime.lowercased().trimmingCharacters(in: .whitespaces)
        if lower.contains("wav") || lower.contains("wave") { return "wav" }
        if lower.contains("mp3") || lower.contains("mpeg") { return "mp3" }
        if lower.contains("m4a") || lower.contains("mp4") { return "m4a" }
        if lower.contains("flac") { return "flac" }
        if lower.contains("ogg") { return "ogg" }
        if lower.contains("aac") { return "aac" }
        return "wav"
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
