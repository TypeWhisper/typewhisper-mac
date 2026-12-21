import Foundation
import SwiftUI

// MARK: - Base Plugin Protocol

public protocol TypeWhisperPlugin: AnyObject, Sendable {
    static var pluginId: String { get }
    static var pluginName: String { get }

    init()
    func activate(host: HostServices)
    func deactivate()
    @MainActor var settingsView: AnyView? { get }
}

public extension TypeWhisperPlugin {
    @MainActor
    var settingsView: AnyView? { nil }
}

public protocol PluginSettingsWindowLayoutProviding: TypeWhisperPlugin {
    var settingsViewManagesScrolling: Bool { get }
    var preferredSettingsWindowSize: CGSize? { get }
    var minimumSettingsWindowSize: CGSize? { get }
}

public extension PluginSettingsWindowLayoutProviding {
    var settingsViewManagesScrolling: Bool { false }
    var preferredSettingsWindowSize: CGSize? { nil }
    var minimumSettingsWindowSize: CGSize? { nil }
}

// MARK: - Plugin User Interface Contributions

/// A host-rendered command contributed by a plugin.
///
/// Titles must already be localized by the plugin. Command identifiers are
/// scoped to the plugin and are passed back to `performPluginCommand(_:)`.
public struct PluginCommandDescriptor: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let systemImageName: String?
    public let isEnabled: Bool

    public init(
        id: String,
        title: String,
        systemImageName: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.title = title
        self.systemImageName = systemImageName
        self.isEnabled = isEnabled
    }
}

/// A plugin-owned destination rendered in TypeWhisper's settings sidebar.
///
/// Titles must already be localized by the plugin. Identifiers are scoped to
/// the plugin and are passed to `settingsSidebarView(for:)` when selected.
public struct PluginSettingsSidebarItemDescriptor: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let systemImageName: String

    public init(id: String, title: String, systemImageName: String) {
        self.id = id
        self.title = title
        self.systemImageName = systemImageName
    }
}

/// Optional capability for contributing commands to TypeWhisper's application
/// menu and primary menu-bar menu, plus plugin-owned settings-sidebar pages.
///
/// The host owns all native menu objects. Call
/// `HostServices.notifyCapabilitiesChanged()` after changing a descriptor so
/// the host refreshes the rendered menus and sidebar.
public protocol PluginUserInterfaceProviding: TypeWhisperPlugin {
    @MainActor var appMenuCommands: [PluginCommandDescriptor] { get }
    @MainActor var primaryMenuBarCommands: [PluginCommandDescriptor] { get }
    @MainActor var settingsSidebarItems: [PluginSettingsSidebarItemDescriptor] { get }
    @MainActor func settingsSidebarView(for itemId: String) -> AnyView?
    @MainActor func performPluginCommand(_ commandId: String)
}

public extension PluginUserInterfaceProviding {
    @MainActor var appMenuCommands: [PluginCommandDescriptor] { [] }
    @MainActor var primaryMenuBarCommands: [PluginCommandDescriptor] { [] }
    @MainActor var settingsSidebarItems: [PluginSettingsSidebarItemDescriptor] { [] }
    @MainActor func settingsSidebarView(for itemId: String) -> AnyView? { nil }
}

public protocol HostModelLifecyclePolicyAwarePlugin: TypeWhisperPlugin {}

/// Optional notification after the host reconciles its selected transcription engine.
/// Implementations must re-check the live host policy, restore only installed assets,
/// and coalesce this request with activation, settings and first-use model loads.
/// The host may call this more than once; a request must not retry failed loads forever.
public protocol PassiveModelRestoreProviding: HostModelLifecyclePolicyAwarePlugin {
    func requestPassiveModelRestore()
}

/// Coalesces passive requests from activation and host selection reconciliation.
/// Own one controller per plugin instance and cancel it on deactivation.
public final class PluginPassiveModelRestoreController: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var pendingRestore: (@Sendable () async -> Void)?
    private var generation = 0

    public init() {}

    public func request(_ restore: @escaping @Sendable () async -> Void) {
        lock.withLock {
            // Keep the newest request even when an older gate read is finishing.
            // Dropping it could miss a rapid away-and-back selection change.
            pendingRestore = restore
            guard task == nil else { return }
            generation += 1
            let currentGeneration = generation
            // Start after the current main-actor selection/model update has finished.
            // Correctness still comes from explicit reconciliation and the live gate.
            task = Task { @MainActor [weak self] in
                while !Task.isCancelled,
                      let next = self?.takePending(currentGeneration) {
                    await next()
                }
            }
        }
    }

    public func cancel() {
        lock.withLock {
            generation += 1
            task?.cancel()
            task = nil
            pendingRestore = nil
        }
    }

    private func takePending(_ currentGeneration: Int) -> (@Sendable () async -> Void)? {
        lock.withLock {
            guard generation == currentGeneration else { return nil }
            guard let next = pendingRestore else {
                task = nil
                return nil
            }
            pendingRestore = nil
            return next
        }
    }
}


// MARK: - Shared Settings Activity

public struct PluginSettingsActivity: Sendable, Equatable {
    public let message: String
    public let progress: Double?
    public let isError: Bool

    public init(message: String, progress: Double? = nil, isError: Bool = false) {
        self.message = message
        self.progress = progress
        self.isError = isError
    }
}

public protocol PluginSettingsActivityReporting: TypeWhisperPlugin {
    var currentSettingsActivity: PluginSettingsActivity? { get }
}

public extension PluginSettingsActivityReporting {
    var currentSettingsActivity: PluginSettingsActivity? { nil }
}

// MARK: - Auth Role Status

public enum PluginAuthRole: String, CaseIterable, Sendable {
    case transcription
    case llm
    case tts
}

public struct PluginAuthRoleStatus: Sendable, Equatable {
    public let isAvailable: Bool
    public let unavailableReason: String?
    public let requiredCredentialLabel: String?

    public init(
        isAvailable: Bool,
        unavailableReason: String? = nil,
        requiredCredentialLabel: String? = nil
    ) {
        self.isAvailable = isAvailable
        self.unavailableReason = unavailableReason
        self.requiredCredentialLabel = requiredCredentialLabel
    }

    public static let available = PluginAuthRoleStatus(isAvailable: true)

    public static func unavailable(
        reason: String,
        requiredCredentialLabel: String? = nil
    ) -> PluginAuthRoleStatus {
        PluginAuthRoleStatus(
            isAvailable: false,
            unavailableReason: reason,
            requiredCredentialLabel: requiredCredentialLabel
        )
    }

    public static func legacyFallback(
        isConfigured: Bool,
        unavailableReason: String = "Plugin is not configured.",
        requiredCredentialLabel: String? = nil
    ) -> PluginAuthRoleStatus {
        isConfigured
            ? .available
            : .unavailable(
                reason: unavailableReason,
                requiredCredentialLabel: requiredCredentialLabel
            )
    }
}

public protocol PluginAuthRoleStatusProviding: TypeWhisperPlugin {
    func authStatus(for role: PluginAuthRole) -> PluginAuthRoleStatus
}

public enum PluginAuthRoleStatusResolver {
    public static func status(
        for plugin: any TypeWhisperPlugin,
        role: PluginAuthRole,
        legacyIsConfigured: Bool = true,
        legacyUnavailableReason: String = "Plugin is not configured.",
        legacyRequiredCredentialLabel: String? = nil
    ) -> PluginAuthRoleStatus {
        if let provider = plugin as? any PluginAuthRoleStatusProviding {
            return provider.authStatus(for: role)
        }

        return .legacyFallback(
            isConfigured: legacyIsConfigured,
            unavailableReason: legacyUnavailableReason,
            requiredCredentialLabel: legacyRequiredCredentialLabel
        )
    }
}

// MARK: - Settings Window Environment

private struct PluginSettingsCloseActionKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}

public extension EnvironmentValues {
    var pluginSettingsClose: (@MainActor @Sendable () -> Void)? {
        get { self[PluginSettingsCloseActionKey.self] }
        set { self[PluginSettingsCloseActionKey.self] = newValue }
    }
}

// MARK: - LLM Provider Plugin

public final class PluginModelInfo: @unchecked Sendable {
    public let id: String
    public let displayName: String
    public let sizeDescription: String
    public let languageCount: Int
    /// Whether the model's weights are available locally (nil when the plugin does not report this).
    public let downloaded: Bool?
    /// Whether the model is currently loaded into memory (nil when the plugin does not report this).
    public let loaded: Bool?

    public init(
        id: String,
        displayName: String,
        sizeDescription: String = "",
        languageCount: Int = 0,
        downloaded: Bool? = nil,
        loaded: Bool? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.sizeDescription = sizeDescription
        self.languageCount = languageCount
        self.downloaded = downloaded
        self.loaded = loaded
    }
}

public protocol LLMProviderPlugin: TypeWhisperPlugin {
    var providerName: String { get }
    var isAvailable: Bool { get }
    var supportedModels: [PluginModelInfo] { get }
    func process(systemPrompt: String, userText: String, model: String?) async throws -> String
}

/// Optional identity extension for LLM providers that need a stable storage ID
/// separate from their display name.
public protocol LLMProviderIdentityProviding: LLMProviderPlugin {
    var providerId: String { get }
    var providerDisplayName: String { get }
    var providerLegacyAliases: [String] { get }
}

public extension LLMProviderIdentityProviding {
    var providerLegacyAliases: [String] { [] }
}

public extension LLMProviderPlugin {
    var llmProviderId: String {
        (self as? any LLMProviderIdentityProviding)?.providerId ?? providerName
    }

    var llmProviderDisplayName: String {
        (self as? any LLMProviderIdentityProviding)?.providerDisplayName ?? providerName
    }

    var llmProviderLegacyAliases: [String] {
        (self as? any LLMProviderIdentityProviding)?.providerLegacyAliases ?? []
    }
}

/// Optional extension for plugins that expose multiple independently selectable
/// LLM providers from one bundle.
public protocol AdditionalLLMProvidersProviding: TypeWhisperPlugin {
    var additionalLLMProviders: [any LLMProviderPlugin] { get }
}

/// Optional extension for plugins that manage downloaded model assets.
/// Hosts can use this to show and remove model caches without knowing the
/// plugin's storage layout.
public protocol PluginDownloadedModelManaging: TypeWhisperPlugin {
    var downloadedModels: [PluginModelInfo] { get }
    func deleteDownloadedModel(_ modelId: String) async throws
}

/// Optional protocol for LLM plugins that can describe why they are currently unavailable.
/// This lets the host distinguish local model setup from missing remote credentials.
public protocol LLMProviderSetupStatusProviding {
    var requiresExternalCredentials: Bool { get }
    var unavailableReason: String? { get }
}

/// Optional protocol for LLM plugins that expose their selected model.
/// Kept separate from LLMProviderPlugin to preserve binary compatibility with existing plugins.
@objc public protocol LLMModelSelectable {
    /// The model the user explicitly selected, or nil when no deliberate
    /// selection exists. Hosts may treat this as a persistable preference.
    @objc optional var preferredModelId: String? { get }
    /// The model the provider recommends when no explicit selection exists.
    /// A transient fallback hint, not a user choice: hosts should prefer it
    /// over picking from `supportedModels` themselves (whose ordering may put
    /// a retired model first), but must not surface it as a user preference.
    @objc optional var defaultModelId: String? { get }
}

// MARK: - Post-Processor Plugin

public struct PostProcessingContext: Sendable {
    public let appName: String?
    public let bundleIdentifier: String?
    public let url: String?
    public let language: String?
    public let ruleName: String?
    public let selectedText: String?

    public init(appName: String? = nil, bundleIdentifier: String? = nil, url: String? = nil, language: String? = nil, ruleName: String? = nil, selectedText: String? = nil) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.url = url
        self.language = language
        self.ruleName = ruleName
        self.selectedText = selectedText
    }

    @available(*, deprecated, renamed: "init(appName:bundleIdentifier:url:language:ruleName:selectedText:)")
    public init(appName: String? = nil, bundleIdentifier: String? = nil, url: String? = nil, language: String? = nil, profileName: String?, selectedText: String? = nil) {
        self.init(appName: appName, bundleIdentifier: bundleIdentifier, url: url, language: language, ruleName: profileName, selectedText: selectedText)
    }

    @available(*, deprecated, renamed: "ruleName")
    public var profileName: String? { ruleName }
}

public protocol PostProcessorPlugin: TypeWhisperPlugin {
    var processorName: String { get }
    var priority: Int { get }
    @MainActor func process(text: String, context: PostProcessingContext) async throws -> String
}

// MARK: - File Job Automation Plugin

public enum FileJobKind: String, Codable, Sendable {
    case watchFolder = "watch-folder"
    case fileTranscription = "file-transcription"
    case dictation
}

public struct FileJobTranscriptSegment: Codable, Equatable, Sendable {
    public let text: String
    public let start: TimeInterval
    public let end: TimeInterval
    public let speakerLabel: String?
    public let speakerConfidence: Double?

    enum CodingKeys: String, CodingKey {
        case text
        case start
        case end
        case speakerLabel = "speaker"
        case speakerConfidence = "speaker_confidence"
    }

    public init(
        text: String,
        start: TimeInterval,
        end: TimeInterval,
        speakerLabel: String? = nil,
        speakerConfidence: Double? = nil
    ) {
        self.text = text
        self.start = start
        self.end = end
        self.speakerLabel = speakerLabel
        self.speakerConfidence = speakerConfidence
    }
}

public struct FileJobContext: Codable, Equatable, Sendable {
    public let jobKind: FileJobKind
    public let sourceFilePath: String?
    public let sourceFileName: String?
    public let outputDirectoryPath: String?
    public let outputFilePath: String?
    public let outputFormat: String?
    public let engineId: String?
    public let engineName: String?
    public let modelId: String?
    public let transcriptText: String
    public let detectedLanguage: String?
    public let segments: [FileJobTranscriptSegment]

    public init(
        jobKind: FileJobKind,
        sourceFilePath: String? = nil,
        sourceFileName: String? = nil,
        outputDirectoryPath: String? = nil,
        outputFilePath: String? = nil,
        outputFormat: String? = nil,
        engineId: String? = nil,
        engineName: String? = nil,
        modelId: String? = nil,
        transcriptText: String,
        detectedLanguage: String? = nil,
        segments: [FileJobTranscriptSegment] = []
    ) {
        self.jobKind = jobKind
        self.sourceFilePath = sourceFilePath
        if let sourceFileName {
            self.sourceFileName = sourceFileName
        } else if let sourceFilePath {
            self.sourceFileName = URL(fileURLWithPath: sourceFilePath).lastPathComponent
        } else {
            self.sourceFileName = nil
        }
        self.outputDirectoryPath = outputDirectoryPath
        self.outputFilePath = outputFilePath
        self.outputFormat = outputFormat
        self.engineId = engineId
        self.engineName = engineName
        self.modelId = modelId
        self.transcriptText = transcriptText
        self.detectedLanguage = detectedLanguage
        self.segments = segments
    }
}

public struct FileJobArtifact: Codable, Equatable, Sendable {
    public let fileExtension: String
    public let content: String

    public init(fileExtension: String, content: String) {
        self.fileExtension = fileExtension
        self.content = content
    }
}

public struct FileJobAutomationResult: Codable, Equatable, Sendable {
    public let artifact: FileJobArtifact
    public let appliedSteps: [String]
    public let outputPathWasWritten: Bool

    public init(
        artifact: FileJobArtifact,
        appliedSteps: [String] = [],
        outputPathWasWritten: Bool = false
    ) {
        self.artifact = artifact
        self.appliedSteps = appliedSteps
        self.outputPathWasWritten = outputPathWasWritten
    }
}

public protocol FileJobAutomationPlugin: TypeWhisperPlugin {
    var automationName: String { get }
    var priority: Int { get }
    @MainActor func process(artifact: FileJobArtifact, context: FileJobContext) async throws -> FileJobAutomationResult
}

public extension FileJobAutomationPlugin {
    var priority: Int { 400 }
}

// MARK: - Media Import Plugin

/// Progress emitted while a plugin resolves a remote media source into a local file.
public struct PluginMediaImportProgress: Sendable, Equatable {
    public let fractionCompleted: Double?
    public let status: String?

    public init(fractionCompleted: Double? = nil, status: String? = nil) {
        self.fractionCompleted = fractionCompleted
        self.status = status
    }
}

/// A local media file produced by a media-import plugin.
///
/// `cleanupToken` is opaque to the host. The host returns the complete value to
/// `removeImportedMedia(_:)` when the queue item is removed or reset.
public struct PluginImportedMedia: Sendable, Equatable {
    public let localFileURL: URL
    public let displayName: String?
    public let cleanupToken: String?

    public init(
        localFileURL: URL,
        displayName: String? = nil,
        cleanupToken: String? = nil
    ) {
        self.localFileURL = localFileURL
        self.displayName = displayName
        self.cleanupToken = cleanupToken
    }
}

public struct PluginMediaImportAvailability: Sendable, Equatable {
    public let isAvailable: Bool
    public let unavailableReason: String?

    public init(isAvailable: Bool, unavailableReason: String? = nil) {
        self.isAvailable = isAvailable
        self.unavailableReason = unavailableReason
    }

    public static let available = PluginMediaImportAvailability(isAvailable: true)
}

/// Optional plugin capability for turning a remote URL into a local audio or
/// video file that the host can feed through its regular file-transcription pipeline.
public protocol MediaImportPlugin: TypeWhisperPlugin {
    @MainActor var mediaImportId: String { get }
    @MainActor var mediaImportDisplayName: String { get }
    @MainActor var mediaImportAvailability: PluginMediaImportAvailability { get }
    @MainActor func canImportMedia(from url: URL) -> Bool
    @MainActor func importMedia(
        from url: URL,
        onProgress: @Sendable @escaping (PluginMediaImportProgress) -> Bool
    ) async throws -> PluginImportedMedia
    @MainActor func removeImportedMedia(_ media: PluginImportedMedia) async
}

public extension MediaImportPlugin {
    @MainActor var mediaImportAvailability: PluginMediaImportAvailability { .available }
    @MainActor func removeImportedMedia(_ media: PluginImportedMedia) async {}
}

/// Optional extension for bundles that expose more than one media importer.
public protocol AdditionalMediaImportPluginsProviding: TypeWhisperPlugin {
    @MainActor var additionalMediaImportPlugins: [any MediaImportPlugin] { get }
}

// MARK: - Transcription Engine Plugin

public struct AudioData: Sendable {
    public let samples: [Float]       // 16kHz mono
    public let wavData: Data          // Pre-encoded WAV
    public let duration: TimeInterval

    public init(samples: [Float], wavData: Data, duration: TimeInterval) {
        self.samples = samples
        self.wavData = wavData
        self.duration = duration
    }
}

public enum PluginAudioUtils {
    public static func paddedSamples(
        _ samples: [Float],
        minimumDuration: TimeInterval,
        sampleRate: Int = 16_000
    ) -> [Float] {
        let minimumSampleCount = Int(minimumDuration * Double(sampleRate))
        guard samples.count < minimumSampleCount else { return samples }

        var paddedSamples = samples
        paddedSamples.append(contentsOf: repeatElement(Float.zero, count: minimumSampleCount - samples.count))
        return paddedSamples
    }

    public static func shouldAcceptShortClipTranscription(
        audioDuration: TimeInterval,
        confidence: Float,
        minimumDuration: TimeInterval = 1.0,
        minimumConfidence: Float = 0.55
    ) -> Bool {
        guard audioDuration < minimumDuration else { return true }
        return confidence >= minimumConfidence
    }
}

// Backward-compatibility shim for older plugins that referenced `AudioUtils`.
@available(*, deprecated, message: "Use PluginAudioUtils instead")
public enum AudioUtils {
    public static func paddedSamples(
        _ samples: [Float],
        minimumDuration: TimeInterval,
        sampleRate: Int = 16_000
    ) -> [Float] {
        PluginAudioUtils.paddedSamples(
            samples,
            minimumDuration: minimumDuration,
            sampleRate: sampleRate
        )
    }

    public static func shouldAcceptShortClipTranscription(
        audioDuration: TimeInterval,
        confidence: Float,
        minimumDuration: TimeInterval = 1.0,
        minimumConfidence: Float = 0.55
    ) -> Bool {
        PluginAudioUtils.shouldAcceptShortClipTranscription(
            audioDuration: audioDuration,
            confidence: confidence,
            minimumDuration: minimumDuration,
            minimumConfidence: minimumConfidence
        )
    }
}

public struct PluginTranscriptionSegment: Sendable {
    public let text: String
    public let start: Double
    public let end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

public struct PluginTranscriptionResult: Sendable {
    public let text: String
    public let detectedLanguage: String?
    public let segments: [PluginTranscriptionSegment]

    public init(text: String, detectedLanguage: String? = nil, segments: [PluginTranscriptionSegment] = []) {
        self.text = text
        self.detectedLanguage = detectedLanguage
        self.segments = segments
    }
}

public struct PluginTranscriptionSourceProgress: Sendable, Equatable {
    public let processedDuration: TimeInterval
    public let totalDuration: TimeInterval
    public let previewText: String?

    public init(
        processedDuration: TimeInterval,
        totalDuration: TimeInterval,
        previewText: String? = nil
    ) {
        self.processedDuration = processedDuration
        self.totalDuration = totalDuration
        self.previewText = previewText
    }

    public var fractionCompleted: Double? {
        guard processedDuration.isFinite,
              totalDuration.isFinite,
              totalDuration > 0 else {
            return nil
        }
        return min(max(processedDuration / totalDuration, 0), 1)
    }
}

public struct PluginStructuredTranscriptionSegment: Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public let speakerLabel: String?
    public let speakerConfidence: Double?

    public init(
        text: String,
        start: Double,
        end: Double,
        speakerLabel: String? = nil,
        speakerConfidence: Double? = nil
    ) {
        self.text = text
        self.start = start
        self.end = end
        self.speakerLabel = speakerLabel
        self.speakerConfidence = speakerConfidence
    }
}

public struct PluginStructuredTranscriptionResult: Sendable {
    public let text: String
    public let detectedLanguage: String?
    public let segments: [PluginStructuredTranscriptionSegment]

    public init(
        text: String,
        detectedLanguage: String? = nil,
        segments: [PluginStructuredTranscriptionSegment] = []
    ) {
        self.text = text
        self.detectedLanguage = detectedLanguage
        self.segments = segments
    }
}

public struct PluginLanguageSelection: Sendable, Equatable {
    public let requestedLanguage: String?
    public let languageHints: [String]

    public init(requestedLanguage: String? = nil, languageHints: [String] = []) {
        self.requestedLanguage = requestedLanguage
        self.languageHints = languageHints
    }
}

public struct PluginDictionaryTermHint: Sendable, Equatable, Codable {
    public let text: String
    public let ctcMinSimilarity: Float?

    public init(text: String, ctcMinSimilarity: Float? = nil) {
        self.text = text
        self.ctcMinSimilarity = ctcMinSimilarity
    }
}

public enum DictionaryTermsSupport: String, Sendable, CaseIterable {
    case supported
    case requiresPluginSetting
    case unsupported
}

public struct DictionaryTermsBudget: Sendable, Equatable {
    public let maxTerms: Int?
    public let maxCharsPerTerm: Int?
    public let maxWordsPerTerm: Int?
    public let maxTotalChars: Int?

    public init(
        maxTerms: Int? = nil,
        maxCharsPerTerm: Int? = nil,
        maxWordsPerTerm: Int? = nil,
        maxTotalChars: Int? = nil
    ) {
        self.maxTerms = maxTerms
        self.maxCharsPerTerm = maxCharsPerTerm
        self.maxWordsPerTerm = maxWordsPerTerm
        self.maxTotalChars = maxTotalChars
    }
}

public protocol DictionaryTermsCapabilityProviding: TypeWhisperPlugin {
    var dictionaryTermsSupport: DictionaryTermsSupport { get }
}

/// Optional companion for engines that report `.requiresPluginSetting` and can turn
/// that setting on themselves. TypeWhisper 1.8.0 and later offer the action next to
/// the dictionary, so users do not have to find it in the plugin settings. Plugins
/// adopting this protocol must declare `"minHostVersion": "1.8.0"` or later.
public protocol DictionaryTermsSettingEnabling: DictionaryTermsCapabilityProviding {
    /// Short localized sentence shown next to the Enable action. Mention any download
    /// and its approximate size.
    var dictionaryTermsSettingSummary: String { get }

    /// Turns the setting on and finishes the preparation it needs, such as a model
    /// download. Report `.supported` once the setting is on and call
    /// `HostServices.notifyCapabilitiesChanged()`. Throw a localized error when
    /// preparation fails; the host offers to try again.
    func enableDictionaryTermsSetting() async throws
}

// Turn ends: an engine whose live sessions can tell when the speaker finished a turn, a
// completed thought rather than a pause in the middle of a sentence, implements the
// Objective-C method `setLiveTranscriptionTurnEndHandler:`, which takes a block
// `void (^)(void)` or nil. TypeWhisper versions after 1.8.2 set a handler right before they
// create a live session for a toggle dictation with "Stop recording after silence" on, and
// nil right after. A session created meanwhile calls the handler at the end of each turn;
// TypeWhisper then stops the recording after half the silence duration, at least one second,
// unless the speaker goes on. An engine whose sessions report turn ends only with some
// models or settings also implements `reportsLiveTranscriptionTurnEndsForModelId:`, which
// takes a model ID or nil for the selected model and returns an `NSNumber`; with true,
// TypeWhisper keeps the live session for such a dictation even when no transcript preview is
// shown. The host looks both methods up through the Objective-C runtime, so plugins stay
// loadable by older hosts, which never call them.

// Dictation context: an engine that can use the text field a dictation goes into, such as the
// app and the text around the cursor, implements the Objective-C method
// `setLiveTranscriptionDictationContextAllowed:`, which takes an `NSNumber`. TypeWhisper
// versions after 1.9.0 pass true right before they create a live session for a dictation into
// the focused app, and false right after. Sessions for the Recorder, live subtitles or files
// never get true, and neither does any session while a cloud text restriction applies to the
// engine. Read the value once when the session is created; a plugin that reads the field also
// needs a setting of its own that the user turns on.

public protocol LiveTranscriptionSession: AnyObject, Sendable {
    func appendAudio(samples: [Float]) async throws
    func finish() async throws -> PluginTranscriptionResult
    func cancel() async
}

/// Describes whether live progress text covers all audio so far or only a recent window.
public enum LiveTranscriptionProgressMode: Sendable, Equatable {
    case rollingWindow
    case completeSnapshot
}

/// Optional provider capability for declaring how live progress callbacks should be interpreted.
public protocol LiveTranscriptionProgressModeProviding: Sendable {
    var liveTranscriptionProgressMode: LiveTranscriptionProgressMode { get }
}

public enum PluginDictionaryTerms {
    public static func normalizedTermHints(from hints: [PluginDictionaryTermHint]) -> [PluginDictionaryTermHint] {
        var seen = Set<String>()
        var normalized: [PluginDictionaryTermHint] = []

        for rawHint in hints {
            let term = rawHint.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }

            let dedupeKey = term.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            guard seen.insert(dedupeKey).inserted else { continue }
            normalized.append(PluginDictionaryTermHint(
                text: term,
                ctcMinSimilarity: normalizedCtcMinSimilarity(rawHint.ctcMinSimilarity)
            ))
        }

        return normalized
    }

    public static func normalizedTerms(from terms: [String]) -> [String] {
        normalizedTermHints(from: terms.map { PluginDictionaryTermHint(text: $0) }).map(\.text)
    }

    public static func terms(fromPrompt prompt: String?) -> [String] {
        guard let prompt, !prompt.isEmpty else { return [] }
        return normalizedTerms(from: prompt.split(separator: ",").map(String.init))
    }

    public static func termHints(fromPrompt prompt: String?) -> [PluginDictionaryTermHint] {
        guard let prompt, !prompt.isEmpty else { return [] }
        return normalizedTermHints(from: prompt.split(separator: ",").map {
            PluginDictionaryTermHint(text: String($0))
        })
    }

    public static func clippedTermHints(
        from hints: [PluginDictionaryTermHint],
        budget: DictionaryTermsBudget?
    ) -> [PluginDictionaryTermHint] {
        var clipped = normalizedTermHints(from: hints)

        if let maxCharsPerTerm = budget?.maxCharsPerTerm {
            clipped = clipped.filter { $0.text.count <= maxCharsPerTerm }
        }

        if let maxWordsPerTerm = budget?.maxWordsPerTerm {
            clipped = clipped.filter {
                $0.text.split(whereSeparator: \.isWhitespace).count <= maxWordsPerTerm
            }
        }

        if let maxTerms = budget?.maxTerms {
            let safeMaxTerms = max(0, maxTerms)
            if clipped.count > safeMaxTerms {
                clipped = Array(clipped.prefix(safeMaxTerms))
            }
        }

        if let maxTotalChars = budget?.maxTotalChars {
            var limited: [PluginDictionaryTermHint] = []
            var totalChars = 0

            for hint in clipped {
                let separatorChars = limited.isEmpty ? 0 : 2
                let nextTotal = totalChars + separatorChars + hint.text.count
                guard nextTotal <= maxTotalChars else { break }
                limited.append(hint)
                totalChars = nextTotal
            }

            clipped = limited
        }

        return clipped
    }

    public static func clippedTerms(from terms: [String], budget: DictionaryTermsBudget?) -> [String] {
        clippedTermHints(
            from: terms.map { PluginDictionaryTermHint(text: $0) },
            budget: budget
        ).map(\.text)
    }

    public static func prompt(from terms: [String], budget: DictionaryTermsBudget?) -> String? {
        let clipped = clippedTerms(from: terms, budget: budget)
        guard !clipped.isEmpty else { return nil }
        return clipped.joined(separator: ", ")
    }

    public static func prompt(from terms: [String], maxLength: Int = 600) -> String? {
        let normalized = normalizedTerms(from: terms)
        guard !normalized.isEmpty else { return nil }

        var result = ""
        for (index, term) in normalized.enumerated() {
            let separator = index > 0 ? ", " : ""
            guard result.count + separator.count + term.count <= maxLength else { break }
            result += separator + term
        }

        return result.isEmpty ? nil : result
    }

    public static func contextBiasTokens(fromPrompt prompt: String?) -> [String] {
        let tokens = terms(fromPrompt: prompt).flatMap { term in
            term.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        }
        return normalizedTerms(from: tokens)
    }

    private static func normalizedCtcMinSimilarity(_ value: Float?) -> Float? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }
}

public protocol TranscriptionEnginePlugin: TypeWhisperPlugin {
    var providerId: String { get }
    var providerDisplayName: String { get }
    var isConfigured: Bool { get }
    var transcriptionModels: [PluginModelInfo] { get }
    var selectedModelId: String? { get }
    func selectModel(_ modelId: String)
    var supportsTranslation: Bool { get }
    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult

    var supportsStreaming: Bool { get }
    var supportedLanguages: [String] { get }
    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?,
                    onProgress: @Sendable @escaping (String) -> Bool) async throws -> PluginTranscriptionResult
}

/// Optional extension for plugins that expose multiple independently selectable
/// transcription engines from one bundle.
public protocol AdditionalTranscriptionEnginesProviding: TypeWhisperPlugin {
    var additionalTranscriptionEngines: [any TranscriptionEnginePlugin] { get }
}

public protocol StructuredTranscriptionEnginePlugin: TranscriptionEnginePlugin {
    func transcribeStructured(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginStructuredTranscriptionResult
}

public protocol StructuredLanguageHintTranscriptionEnginePlugin: StructuredTranscriptionEnginePlugin {
    func transcribeStructured(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginStructuredTranscriptionResult
}

public protocol DictionaryTermHintTranscriptionEnginePlugin: TranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult
}

public protocol StructuredDictionaryTermHintTranscriptionEnginePlugin:
    StructuredTranscriptionEnginePlugin,
    DictionaryTermHintTranscriptionEnginePlugin
{
    func transcribeStructured(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginStructuredTranscriptionResult
}

public protocol DictionaryTermsBudgetProviding: TranscriptionEnginePlugin {
    var dictionaryTermsBudget: DictionaryTermsBudget { get }
}

/// Optional model-catalog extension for engines that expose a broader model list than
/// their currently active `transcriptionModels`. Kept separate to preserve binary
/// compatibility with existing transcription plugins.
public protocol TranscriptionModelCatalogProviding: TranscriptionEnginePlugin {
    var availableModels: [PluginModelInfo] { get }
}

/// Optional capability for engines whose model the host can replace for a while without
/// changing the user's saved selection. TypeWhisper uses it for a model that managed
/// settings enforce: once the enforcement ends, the engine is back at the user's own
/// selection, including no selection, and the host never stores a copy of it.
///
/// - `beginTransientModelSelection(_:)` makes a model of the engine's catalog the one in
///   use: `selectedModelId` reports it, and restores and first-use loads load it. A loaded
///   model that differs is unloaded. Beginning again with another model replaces it.
/// - While it lasts, the plugin saves nothing about it, neither the selection nor the
///   model it loads. `selectModel(_:)` and model choices in the plugin's own settings
///   save the user's selection without using it.
/// - `endTransientModelSelection()` returns to the saved selection and unloads the
///   transient model unless the saved selection names it.
/// - Neither call downloads a model. A passive restore may load an installed model when
///   `HostServices.shouldRestoreLoadedModelsPassively` allows it.
/// - Deactivation drops a transient selection, so a relaunched or reloaded plugin starts
///   from the saved selection; the host begins the transient selection again if it
///   still needs it.
///
/// The host calls these members on the main actor. `PluginTransientModelSelection` keeps
/// the state for model loads that finish elsewhere. Requires TypeWhisper 1.8.0 or later.
/// Without this conformance TypeWhisper switches the model with `selectModel(_:)` and
/// selects the user's model again afterwards, which cannot restore "no selection".
public protocol TransientModelSelectionProviding: TranscriptionEnginePlugin {
    /// The model in use in place of the user's selection, or nil when there is none.
    var transientModelId: String? { get }

    /// Uses `modelId` until `endTransientModelSelection()` without saving it.
    /// IDs the engine does not offer are ignored.
    func beginTransientModelSelection(_ modelId: String)

    /// Returns to the user's saved selection, including no selection.
    func endTransientModelSelection()
}

/// Thread-safe state of a transient model selection for plugins that adopt
/// `TransientModelSelectionProviding`. A model load can finish after the selection
/// changed: read `revision` when the load is requested, check
/// `permitsLoad(of:requestedAt:)` before starting it, and hand the loaded model over
/// with `installIfPermitted(_:requestedAt:_:)`.
public final class PluginTransientModelSelection: @unchecked Sendable {
    private let lock = NSLock()
    private var current: String?
    private var currentRevision = 0

    public init() {}

    /// The model in use in place of the user's selection, or nil when there is none.
    public var modelId: String? {
        lock.withLock { current }
    }

    /// Changes whenever a transient selection begins, changes or ends.
    public var revision: Int {
        lock.withLock { currentRevision }
    }

    /// Makes `modelId` the transient selection. Returns false, changing nothing, when it already is.
    @discardableResult
    public func begin(_ modelId: String) -> Bool {
        lock.withLock {
            guard current != modelId else { return false }
            current = modelId
            currentRevision += 1
            return true
        }
    }

    /// Ends the transient selection. Returns the model it named, or nil when there was none.
    @discardableResult
    public func end() -> String? {
        lock.withLock {
            guard let ended = current else { return nil }
            current = nil
            currentRevision += 1
            return ended
        }
    }

    /// Whether a load of `modelId` requested at `revision` may be used now. While a transient
    /// selection lasts, only its model may be; after it ended, loads requested before are stale.
    public func permitsLoad(of modelId: String, requestedAt revision: Int) -> Bool {
        lock.withLock { isPermitted(modelId, requestedAt: revision) }
    }

    /// Runs `install` when `permitsLoad(of:requestedAt:)` allows the model, and keeps the
    /// selection from changing until it returns, so a selection that ends meanwhile finds
    /// the model installed and can unload it. `install` learns whether the model is the
    /// transient one, which the plugin must not save. Keep it to in-memory assignments:
    /// it must not call back into this object or into the host. Returns whether it ran.
    @discardableResult
    public func installIfPermitted(
        _ modelId: String,
        requestedAt revision: Int,
        _ install: (_ isTransient: Bool) -> Void
    ) -> Bool {
        lock.withLock {
            guard isPermitted(modelId, requestedAt: revision) else { return false }
            install(current != nil)
            return true
        }
    }

    private func isPermitted(_ modelId: String, requestedAt revision: Int) -> Bool {
        if let current {
            return current == modelId
        }
        return revision == currentRevision
    }
}

public protocol TranscriptPreviewFallbackPolicyProviding: TranscriptionEnginePlugin {
    var allowsTranscriptPreviewFallback: Bool { get }
}

public extension TranscriptPreviewFallbackPolicyProviding {
    var allowsTranscriptPreviewFallback: Bool { true }
}

public protocol SourceProgressTranscriptionEnginePlugin: TranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult
}

public protocol DictionaryTermHintSourceProgressTranscriptionEnginePlugin:
    DictionaryTermHintTranscriptionEnginePlugin,
    SourceProgressTranscriptionEnginePlugin
{
    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult
}

public extension DictionaryTermHintSourceProgressTranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress,
            onSourceProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress,
            onSourceProgress: onSourceProgress
        )
    }
}

public protocol LanguageHintDictionaryTermHintTranscriptionEnginePlugin:
    LanguageHintTranscriptionEnginePlugin,
    DictionaryTermHintTranscriptionEnginePlugin
{
    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult
}

public protocol StructuredLanguageHintDictionaryTermHintTranscriptionEnginePlugin:
    StructuredLanguageHintTranscriptionEnginePlugin,
    StructuredDictionaryTermHintTranscriptionEnginePlugin,
    LanguageHintDictionaryTermHintTranscriptionEnginePlugin
{
    func transcribeStructured(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginStructuredTranscriptionResult
}

public protocol SourceProgressLanguageHintTranscriptionEnginePlugin:
    SourceProgressTranscriptionEnginePlugin,
    LanguageHintTranscriptionEnginePlugin
{
    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult
}

public protocol LanguageHintDictionaryTermHintSourceProgressTranscriptionEnginePlugin:
    SourceProgressLanguageHintTranscriptionEnginePlugin,
    DictionaryTermHintSourceProgressTranscriptionEnginePlugin,
    LanguageHintDictionaryTermHintTranscriptionEnginePlugin
{
    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult
}

public extension LanguageHintDictionaryTermHintSourceProgressTranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress,
            onSourceProgress: onSourceProgress
        )
    }
}

public extension SourceProgressLanguageHintTranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: languageSelection.requestedLanguage,
            translate: translate,
            prompt: prompt,
            onProgress: onProgress,
            onSourceProgress: onSourceProgress
        )
    }
}

public extension TranscriptionEnginePlugin {
    var modelCatalog: [PluginModelInfo] {
        (self as? any TranscriptionModelCatalogProviding)?.availableModels ?? transcriptionModels
    }
}

public enum PluginSDKCompatibility {
    /// Opaque compatibility line for plugin ABI/protocol contracts. Bump only when the
    /// host and marketplace plugins must be rebuilt together against a new SDK contract.
    public static let currentVersion = "v1"

    /// Additive capability marker for hosts exporting the custom model import API.
    /// Older v1 hosts compare markers exactly and reject these bundles before load.
    public static let modelImportVersion = "v1-model-import"

    public static func isCompatible(manifestVersion: String?, isBundled: Bool) -> Bool {
        guard !isBundled else { return true }
        return manifestVersion == currentVersion || manifestVersion == modelImportVersion
    }

    public static func incompatibilityReason(manifestVersion: String?, isBundled: Bool) -> String? {
        guard !isBundled else { return nil }
        guard let manifestVersion else {
            return "missing sdkCompatibilityVersion (expected \(currentVersion))"
        }
        guard isCompatible(manifestVersion: manifestVersion, isBundled: false) else {
            return "requires sdkCompatibilityVersion \(currentVersion) (found \(manifestVersion))"
        }
        return nil
    }
}

public protocol LiveTranscriptionCapablePlugin: TranscriptionEnginePlugin {
    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession
}

/// Optional companion for live-capable engines whose models do not all stream.
///
/// TypeWhisper asks with the model a transcription would use before it opens a live
/// session. For a model that returns false, it treats the engine like one without live
/// sessions: it previews the recording in batches and transcribes the whole recording
/// when it stops. Plugins adopting this protocol must declare `"minHostVersion": "1.8.0"`
/// or later.
public protocol LiveTranscriptionModelSupportProviding: LiveTranscriptionCapablePlugin {
    /// Whether `createLiveTranscriptionSession` streams with `modelId`, or with the
    /// selected model when `modelId` is nil.
    func supportsLiveTranscriptionSession(forModelId modelId: String?) -> Bool
}

public extension TranscriptionEnginePlugin {
    /// The engine's live-session interface when it streams with `modelId` (nil for the
    /// selected model), or nil when the engine or that model has no live sessions.
    func liveTranscriptionPlugin(forModelId modelId: String?) -> (any LiveTranscriptionCapablePlugin)? {
        guard let livePlugin = self as? any LiveTranscriptionCapablePlugin else { return nil }
        if let modelSupport = self as? any LiveTranscriptionModelSupportProviding,
           !modelSupport.supportsLiveTranscriptionSession(forModelId: modelId) {
            return nil
        }
        return livePlugin
    }
}

public protocol LanguageHintTranscriptionEnginePlugin: TranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult
}

public protocol LiveLanguageHintTranscriptionCapablePlugin: LiveTranscriptionCapablePlugin {
    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession
}

public protocol LiveDictionaryTermHintTranscriptionCapablePlugin: LiveTranscriptionCapablePlugin {
    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession
}

public protocol LiveLanguageHintDictionaryTermHintTranscriptionCapablePlugin:
    LiveLanguageHintTranscriptionCapablePlugin,
    LiveDictionaryTermHintTranscriptionCapablePlugin
{
    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession
}

public extension LanguageHintTranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt
        )
    }
}

public extension LanguageHintDictionaryTermHintTranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let result = try await transcribe(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints
        )
        let _ = onProgress(result.text)
        return result
    }
}

public extension DictionaryTermHintTranscriptionEnginePlugin {
    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let result = try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints
        )
        let _ = onProgress(result.text)
        return result
    }
}

public extension TranscriptionEnginePlugin {
    var supportsStreaming: Bool { false }
    var supportedLanguages: [String] { [] }
    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?,
                    onProgress: @Sendable @escaping (String) -> Bool) async throws -> PluginTranscriptionResult {
        try await transcribe(audio: audio, language: language, translate: translate, prompt: prompt)
    }
}

// MARK: - Text-to-Speech Provider Plugin

public enum TTSPurpose: String, Sendable, Codable, CaseIterable {
    case status
    case transcription
    case manualReadback
}

public struct TTSSpeakRequest: Sendable, Equatable {
    public let text: String
    public let language: String?
    public let purpose: TTSPurpose

    public init(text: String, language: String? = nil, purpose: TTSPurpose) {
        self.text = text
        self.language = language
        self.purpose = purpose
    }
}

public struct PluginVoiceInfo: Sendable, Equatable, Hashable {
    public let id: String
    public let displayName: String
    public let localeIdentifier: String?

    public init(id: String, displayName: String, localeIdentifier: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.localeIdentifier = localeIdentifier
    }
}

public protocol TTSPlaybackSession: AnyObject, Sendable {
    var isActive: Bool { get }
    var onFinish: (@Sendable () -> Void)? { get set }
    func stop()
}

public protocol TTSProviderPlugin: TypeWhisperPlugin {
    var providerId: String { get }
    var providerDisplayName: String { get }
    var isConfigured: Bool { get }
    var availableVoices: [PluginVoiceInfo] { get }
    var selectedVoiceId: String? { get }
    var settingsSummary: String? { get }
    func selectVoice(_ voiceId: String?)
    func speak(_ request: TTSSpeakRequest) async throws -> any TTSPlaybackSession
}

public extension TTSProviderPlugin {
    var settingsSummary: String? { nil }
}

// MARK: - Action Plugin

public struct ActionContext: Sendable {
    public let appName: String?
    public let bundleIdentifier: String?
    public let url: String?
    public let language: String?
    public let originalText: String

    public init(appName: String? = nil, bundleIdentifier: String? = nil,
                url: String? = nil, language: String? = nil, originalText: String = "") {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.url = url
        self.language = language
        self.originalText = originalText
    }
}

public struct ActionResult: Sendable {
    public let success: Bool
    public let message: String
    public let url: String?
    public let icon: String?
    public let displayDuration: TimeInterval?

    public init(success: Bool, message: String, url: String? = nil, icon: String? = nil, displayDuration: TimeInterval? = nil) {
        self.success = success
        self.message = message
        self.url = url
        self.icon = icon
        self.displayDuration = displayDuration
    }
}

public protocol ActionPlugin: TypeWhisperPlugin {
    var actionName: String { get }
    var actionId: String { get }
    var actionIcon: String { get }
    func execute(input: String, context: ActionContext) async throws -> ActionResult
}

/// Optional extension for plugins that expose multiple independently selectable
/// workflow actions from one bundle.
public protocol AdditionalActionPluginsProviding: TypeWhisperPlugin {
    var additionalActionPlugins: [any ActionPlugin] { get }
}

// MARK: - Memory Storage Plugin

public enum MemoryType: String, Codable, Sendable, CaseIterable {
    case fact
    case preference
    case pattern
    case correction
    case context
    case instruction
}

public struct MemorySource: Codable, Sendable {
    public let appName: String?
    public let bundleIdentifier: String?
    public let ruleName: String?
    public let timestamp: Date

    enum CodingKeys: String, CodingKey {
        case appName
        case bundleIdentifier
        case ruleName
        case profileName
        case timestamp
    }

    public init(appName: String? = nil, bundleIdentifier: String? = nil,
                ruleName: String? = nil, timestamp: Date = Date()) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.ruleName = ruleName
        self.timestamp = timestamp
    }

    @available(*, deprecated, renamed: "init(appName:bundleIdentifier:ruleName:timestamp:)")
    public init(appName: String? = nil, bundleIdentifier: String? = nil,
                profileName: String?, timestamp: Date = Date()) {
        self.init(appName: appName, bundleIdentifier: bundleIdentifier, ruleName: profileName, timestamp: timestamp)
    }

    @available(*, deprecated, renamed: "ruleName")
    public var profileName: String? { ruleName }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appName = try container.decodeIfPresent(String.self, forKey: .appName)
        bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        ruleName = try container.decodeIfPresent(String.self, forKey: .ruleName)
            ?? container.decodeIfPresent(String.self, forKey: .profileName)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(appName, forKey: .appName)
        try container.encodeIfPresent(bundleIdentifier, forKey: .bundleIdentifier)
        try container.encodeIfPresent(ruleName, forKey: .ruleName)
        try container.encodeIfPresent(ruleName, forKey: .profileName)
        try container.encode(timestamp, forKey: .timestamp)
    }
}

public struct MemoryEntry: Codable, Sendable, Identifiable {
    public let id: UUID
    public var content: String
    public let type: MemoryType
    public let source: MemorySource
    public let metadata: [String: String]
    public let createdAt: Date
    public var lastAccessedAt: Date
    public var accessCount: Int
    public var confidence: Double

    public init(
        id: UUID = UUID(),
        content: String,
        type: MemoryType,
        source: MemorySource = MemorySource(),
        metadata: [String: String] = [:],
        createdAt: Date = Date(),
        lastAccessedAt: Date = Date(),
        accessCount: Int = 0,
        confidence: Double = 1.0
    ) {
        self.id = id
        self.content = content
        self.type = type
        self.source = source
        self.metadata = metadata
        self.createdAt = createdAt
        self.lastAccessedAt = lastAccessedAt
        self.accessCount = accessCount
        self.confidence = confidence
    }
}

// MARK: - Memory JSON Coding

public extension JSONEncoder {
    static var memoryEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

public extension JSONDecoder {
    static var memoryDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Memory Row View (shared across plugins)

public struct MemoryRowView: View {
    public let memory: MemoryEntry
    public let onDelete: () -> Void
    public let onSave: (String) -> Void
    @State private var isEditing = false
    @State private var editText = ""

    public init(memory: MemoryEntry, onDelete: @escaping () -> Void, onSave: @escaping (String) -> Void) {
        self.memory = memory
        self.onDelete = onDelete
        self.onSave = onSave
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isEditing {
                TextField("", text: $editText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { saveEdit() }
                    .accessibilityLabel(Text("Memory"))
                HStack {
                    Button(String(localized: "Cancel")) { isEditing = false }
                        .buttonStyle(.borderless).font(.caption)
                    Button(String(localized: "Save")) { saveEdit() }
                        .buttonStyle(.borderless).font(.caption)
                }
            } else {
                Text(memory.content).font(.body)
            }

            HStack(spacing: 8) {
                Text(memory.type.rawValue)
                    .font(.caption)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.secondary.opacity(0.15))
                    .clipShape(Capsule())
                if let app = memory.source.appName {
                    Text(app).font(.caption).foregroundStyle(.secondary)
                }
                Text(memory.createdAt, style: .relative)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { editText = memory.content; isEditing = true } label: {
                    Image(systemName: "pencil").font(.caption)
                }.buttonStyle(.borderless)
                    .accessibilityLabel(String(localized: "Edit \(memory.content)"))
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash").font(.caption)
                }.buttonStyle(.borderless)
                    .accessibilityLabel(String(localized: "Delete \(memory.content)"))
            }
        }
        .padding(.vertical, 2)
    }

    private func saveEdit() {
        let trimmed = editText.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { onSave(trimmed) }
        isEditing = false
    }
}

public struct MemoryQuery: Sendable {
    public let text: String
    public let types: [MemoryType]?
    public let maxResults: Int
    public let minConfidence: Double

    public init(text: String, types: [MemoryType]? = nil, maxResults: Int = 10, minConfidence: Double = 0.3) {
        self.text = text
        self.types = types
        self.maxResults = maxResults
        self.minConfidence = minConfidence
    }
}

public struct MemorySearchResult: Sendable {
    public let entry: MemoryEntry
    public let relevanceScore: Double

    public init(entry: MemoryEntry, relevanceScore: Double) {
        self.entry = entry
        self.relevanceScore = relevanceScore
    }
}

public protocol MemoryStoragePlugin: TypeWhisperPlugin {
    var storageName: String { get }
    var isReady: Bool { get }
    var memoryCount: Int { get }
    func store(_ entries: [MemoryEntry]) async throws
    func search(_ query: MemoryQuery) async throws -> [MemorySearchResult]
    func delete(_ ids: [UUID]) async throws
    func update(_ entry: MemoryEntry) async throws
    func listAll(offset: Int, limit: Int) async throws -> [MemoryEntry]
    func deleteAll() async throws
}
