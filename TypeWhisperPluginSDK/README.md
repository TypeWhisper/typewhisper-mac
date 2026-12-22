# TypeWhisper Plugin SDK

Build plugins for [TypeWhisper](https://github.com/TypeWhisper/typewhisper-mac) to add transcription engines, text-to-speech providers, LLM providers, post-processors, and custom actions.

## Quick Start

### 1. Create an Xcode Bundle Target

In your Xcode project (or the TypeWhisper project itself):

1. **File > New > Target > macOS > Bundle**
2. Set **Product Name** to your plugin name (e.g. `MyPlugin`)
3. Add the `TypeWhisperPluginSDK` package as a dependency

### 2. Add a Manifest

Create `Contents/Resources/manifest.json` in your bundle:

```json
{
  "id": "com.yourname.myplugin",
  "name": "My Plugin",
  "version": "1.0.0",
  "minHostVersion": "1.7.0",
  "sdkCompatibilityVersion": "v1",
  "minOSVersion": "14.0",
  "author": "Your Name",
  "principalClass": "MyPlugin"
}
```

- `id` - Unique reverse-domain identifier: ASCII letters, digits, `-` and `_` in at least two parts separated by dots. TypeWhisper names the plugin's data folder and Keychain items after it and does not load a plugin with any other `id`
- `principalClass` - Must match `@objc(ClassName)` on your plugin class
- `minHostVersion` - Minimum published stable TypeWhisper version required; new releases must use `1.7.0` or newer. Official releases verify the built plugin's SDK imports against the framework shipped by this exact host release.
- `sdkCompatibilityVersion` - Must match `PluginSDKCompatibility.currentVersion` for marketplace/external plugins
- `minOSVersion` - Minimum macOS version required (plugin is skipped on older systems)

New plugin releases are built from the TypeWhisper 1.7 SDK line and require at
least TypeWhisper 1.7.0. Keep `sdkCompatibilityVersion` at `v1`; raising the host
minimum does not change the SDK compatibility line. Validate a release manifest
before building:

```sh
python3 scripts/validate_plugin_release_manifest.py path/to/manifest.json --version 1.0.0
```

The release workflow rejects older minimum hosts before building and verifies
the resulting binary against the SDK shipped by the declared host release.
Manual preview releases targeting a host version without a published stable
release require the explicit `allow_prerelease_host` option to use a matching
daily or RC host for that check.
Previously published plugin binaries and registry releases retain their original
host requirements. Use a new plugin version for a new build; preserve old release
entries so TypeWhisper 1.6 can keep selecting its newest compatible release.

### 3. Implement the Plugin

```swift
import Foundation
import SwiftUI
import TypeWhisperPluginSDK

@objc(MyPlugin)
final class MyPlugin: NSObject, PostProcessorPlugin, @unchecked Sendable {
    static let pluginId = "com.yourname.myplugin"
    static let pluginName = "My Plugin"

    private var host: HostServices?

    required override init() { super.init() }

    func activate(host: HostServices) {
        self.host = host
    }

    func deactivate() {
        host = nil
    }

    // PostProcessorPlugin
    var processorName: String { "My Processor" }
    var priority: Int { 500 }

    @MainActor
    func process(text: String, context: PostProcessingContext) async throws -> String {
        // Transform text here
        return text.uppercased()
    }
}
```

### 4. Install and Test

Build your plugin, then install it using one of:

- **Install from File**: Settings > Integrations > Install from File... (select the `.bundle`)
- **Manual**: Copy the `.bundle` to `~/Library/Application Support/TypeWhisper/Plugins/`
- **Symlink** (development): `ln -s /path/to/DerivedData/.../MyPlugin.bundle ~/Library/Application\ Support/TypeWhisper/Plugins/`

Enable your plugin in Settings > Integrations.

---

## Plugin Types

### TranscriptionEnginePlugin

Add a speech-to-text engine. Receives raw audio, returns text.

```swift
@objc(MyTranscriptionEngine)
final class MyTranscriptionEngine: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.yourname.mytranscription"
    static let pluginName = "My Transcription"

    private var host: HostServices?

    required override init() { super.init() }
    func activate(host: HostServices) { self.host = host }
    func deactivate() { host = nil }

    var providerId: String { "my-engine" }
    var providerDisplayName: String { "My Engine" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] {
        [PluginModelInfo(id: "default", displayName: "Default Model")]
    }
    var selectedModelId: String? { "default" }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        // audio.samples  - [Float] 16kHz mono PCM
        // audio.wavData   - Pre-encoded WAV Data
        // audio.duration  - TimeInterval
        let text = "transcribed text"
        return PluginTranscriptionResult(text: text)
    }
}
```

If your engine exposes a wider selectable catalog than its currently loaded
`transcriptionModels`, add the optional `TranscriptionModelCatalogProviding`
conformance:

```swift
extension MyTranscriptionEngine: TranscriptionModelCatalogProviding {
    var availableModels: [PluginModelInfo] {
        [
            PluginModelInfo(id: "small", displayName: "Small"),
            PluginModelInfo(id: "large", displayName: "Large")
        ]
    }
}
```

If your engine accepts custom dictionary terms and has documented limits, you can
optionally add `DictionaryTermsBudgetProviding` so TypeWhisper clips the global
dictionary before your engine sees it:

```swift
extension MyTranscriptionEngine: DictionaryTermsBudgetProviding {
    var dictionaryTermsBudget: DictionaryTermsBudget {
        DictionaryTermsBudget(
            maxTerms: 1000,
            maxCharsPerTerm: 50,
            maxWordsPerTerm: 6,
            maxTotalChars: 10_000
        )
    }
}
```

This protocol is optional. Legacy plugins that do not adopt it remain compatible on
`sdkCompatibilityVersion = "v1"` and automatically continue to use TypeWhisper's
default 600-character fallback when building dictionary prompts.

If your engine reports `.requiresPluginSetting` through
`DictionaryTermsCapabilityProviding` and can turn that setting on by itself, adopt
`DictionaryTermsSettingEnabling`. When a user adds a dictionary term while your
engine is selected, TypeWhisper suggests the setting with an Enable button and
offers the same action in the dictionary's engine overview:

```swift
extension MyTranscriptionEngine: DictionaryTermsSettingEnabling {
    var dictionaryTermsSettingSummary: String {
        String(localized: "My Engine recognizes your terms better with term boosting (about 50 MB download).")
    }

    func enableDictionaryTermsSetting() async throws {
        setTermBoostingEnabled(true)         // dictionaryTermsSupport now returns .supported
        host?.notifyCapabilitiesChanged()
        try await downloadTermBoostingModel() // throw a localized error on failure
    }
}
```

`DictionaryTermsSettingEnabling` requires TypeWhisper 1.8.0 or later; declare
`"minHostVersion": "1.8.0"` when you adopt it. Plugins without it keep working and
TypeWhisper continues to show its static plugin-setting hint for them.

If your engine offers several models, adopt `TransientModelSelectionProviding` so
TypeWhisper can use a model for a while without changing the user's saved selection,
for example a model that managed settings enforce. While a transient selection lasts,
`selectedModelId` reports the transient model and restores load it, but the plugin
saves neither it nor the model it loads; selections the user makes meanwhile are saved
and apply once it ends. Ending it returns to the saved selection, including no
selection. Neither call downloads a model, and deactivation drops the transient
selection. `PluginTransientModelSelection` keeps the state thread-safe and tells model
loads that finish late whether they may still be used:

```swift
extension MyTranscriptionEngine: TransientModelSelectionProviding {
    var transientModelId: String? { transientSelection.modelId }

    func beginTransientModelSelection(_ modelId: String) {
        guard offersModel(modelId), transientSelection.begin(modelId) else { return }
        unloadModelIfOtherThan(modelId)   // without clearing what you saved for the user
    }

    func endTransientModelSelection() {
        guard transientSelection.end() != nil else { return }
        selectedModel = savedSelection()  // nil when the user had none
        unloadModelIfOtherThan(savedLoadedModel())
    }
}

// When a load starts: let revision = transientSelection.revision
// When it finishes:
transientSelection.installIfPermitted(modelId, requestedAt: revision) { isTransient in
    loadedModel = model                   // in-memory only; save it afterwards unless isTransient
}
```

`TransientModelSelectionProviding` requires TypeWhisper 1.8.0 or later; declare
`"minHostVersion": "1.8.0"` when you adopt it. Without it, TypeWhisper switches an
enforced model with `selectModel(_:)` and selects the user's model again afterwards,
which cannot restore "no selection".

### LLMProviderPlugin

Add an LLM for prompt processing (text transformation, summarization, etc.).

```swift
@objc(MyLLMProvider)
final class MyLLMProvider: NSObject, LLMProviderPlugin, @unchecked Sendable {
    static let pluginId = "com.yourname.myllm"
    static let pluginName = "My LLM"

    private var host: HostServices?

    required override init() { super.init() }
    func activate(host: HostServices) { self.host = host }
    func deactivate() { host = nil }

    var providerName: String { "My LLM" }
    var isAvailable: Bool { host?.loadSecret(key: "apiKey") != nil }
    var supportedModels: [PluginModelInfo] {
        [PluginModelInfo(id: "my-model", displayName: "My Model")]
    }

    func process(systemPrompt: String, userText: String, model: String?) async throws -> String {
        let apiKey = host?.loadSecret(key: "apiKey") ?? ""
        // Call your LLM API here
        return "processed result"
    }
}
```

For OpenAI-compatible APIs, use the built-in helper:

```swift
let helper = PluginOpenAIChatHelper(baseURL: "https://api.example.com")
let result = try await helper.process(
    apiKey: apiKey, model: "my-model",
    systemPrompt: systemPrompt, userText: userText
)
```

#### Token usage

TypeWhisper records which provider and model processed a dictation in its
history, and the token counts when the provider reports them. Usage reporting
is optional: `process` keeps returning plain text, and a provider that reports
nothing is recorded with its name and model only. To report the token counts
of a response, call `PluginLLMUsageReporting.report` from the task that runs
`process`, once per request you send:

```swift
let (data, response) = try await PluginHTTPClient.data(for: request)
// ...check the status code...
// Before parsing: a reply that is cut off or refused still used the tokens.
PluginLLMUsageReporting.report(.openAICompatible(from: data))
return try parseReply(data)
```

- `PluginLLMUsage.openAICompatible(from:)` reads Chat Completions
  (`prompt_tokens`, `completion_tokens`) and Responses API (`input_tokens`,
  `output_tokens`) bodies, and `PluginLLMUsage.anthropicMessages(from:)` reads
  Anthropic Messages bodies. For other formats, create a
  `PluginLLMUsage(inputTokens:outputTokens:model:)` yourself. Input counts every
  prompt token including cached ones, output includes reasoning tokens, and
  `model` is the model that answered when the response names it.
- Report only counts the response contains; never estimate them. Leave a count
  nil when the response does not include it.
- Report from the same task, not from a detached task: the host collects the
  reports through a task-local value. Outside a host request the call does nothing.
- `PluginOpenAIChatHelper.process` reports usage on its own.

`PluginLLMUsageReporting` requires TypeWhisper 1.8.0 or later; declare
`"minHostVersion": "1.8.0"` when you call it. Plugins that only use
`PluginOpenAIChatHelper` need no change: on TypeWhisper 1.8.0 the helper reports
for them.

### TTSProviderPlugin

Add a text-to-speech provider for spoken feedback and manual readback.

```swift
@objc(MyTTSProvider)
final class MyTTSProvider: NSObject, TTSProviderPlugin, @unchecked Sendable {
    static let pluginId = "com.yourname.mytts"
    static let pluginName = "My TTS"

    private var host: HostServices?

    required override init() { super.init() }
    func activate(host: HostServices) { self.host = host }
    func deactivate() { host = nil }

    var providerId: String { "my-tts" }
    var providerDisplayName: String { "My TTS" }
    var isConfigured: Bool { true }
    var availableVoices: [PluginVoiceInfo] {
        [PluginVoiceInfo(id: "default", displayName: "Default Voice")]
    }
    var selectedVoiceId: String? { nil }
    func selectVoice(_ voiceId: String?) {}

    func speak(_ request: TTSSpeakRequest) async throws -> any TTSPlaybackSession {
        // request.text     - text to speak
        // request.language - optional language hint
        // request.purpose  - .status, .transcription, or .manualReadback
        MyPlaybackSession()
    }
}
```

`TTSPlaybackSession` must keep track of active playback so TypeWhisper can stop or replace it:

```swift
final class MyPlaybackSession: TTSPlaybackSession, @unchecked Sendable {
    var isActive: Bool = true
    var onFinish: (@Sendable () -> Void)?

    func stop() {
        isActive = false
        onFinish?()
    }
}
```

### PostProcessorPlugin

Transform text after transcription. Runs in priority order (lower = earlier).

```swift
var processorName: String { "My Processor" }
var priority: Int { 500 }  // Built-in: LLM=300, Snippets=500, Dictionary=600

@MainActor
func process(text: String, context: PostProcessingContext) async throws -> String {
    // context.appName           - Active app name
    // context.bundleIdentifier  - Active app bundle ID
    // context.url               - Browser URL (if available)
    // context.language          - Detected language
    return text
}
```

### ActionPlugin

Perform custom actions on text (e.g. create issues, send to APIs).

```swift
@objc(MyAction)
final class MyAction: NSObject, ActionPlugin, @unchecked Sendable {
    static let pluginId = "com.yourname.myaction"
    static let pluginName = "My Action"

    private var host: HostServices?

    required override init() { super.init() }
    func activate(host: HostServices) { self.host = host }
    func deactivate() { host = nil }

    var actionName: String { "Do Something" }
    var actionId: String { "my-action" }
    var actionIcon: String { "star.fill" }  // SF Symbol name

    func execute(input: String, context: ActionContext) async throws -> ActionResult {
        // context.originalText - text before LLM processing
        // input                - text after LLM processing
        return ActionResult(
            success: true,
            message: "Done!",
            url: "https://example.com",       // optional, makes result clickable
            icon: "checkmark.circle.fill",     // optional SF Symbol
            displayDuration: 3.0              // optional, seconds to show feedback
        )
    }
}
```

### SpokenLanguageIdentificationProviderPlugin

Tell which of the user's selected languages is spoken. The host asks before a transcription when
the user selected several languages and the engine accepts only one; without a provider, or when
the answer's `margin` is below 0.25, the engine gets the first selected language. Return nil when
the audio holds no speech. Audio must stay on the Mac.

```swift
var spokenLanguageIdentificationProviderId: String { "my-language-id" }

func identifySpokenLanguage(
    samples: [Float],          // 16 kHz mono, the whole recording
    among candidates: [String] // ISO 639-1 codes as the user selected them, e.g. ["de", "en"]
) async throws -> PluginSpokenLanguageIdentification? {
    // Return one of `candidates` unchanged, or nil to keep the host's choice.
    PluginSpokenLanguageIdentification(language: "en", confidence: 0.97, margin: 0.94)
}
```

A transcription engine that cannot detect the spoken language itself adopts
`HostLanguageDetectionEnginePlugin`. When the user leaves the language on automatic detection and a
provider is enabled, the host picks one of these languages and passes it as `language`. When no
provider is enabled or it is unsure, the host passes the first of the user's preferred macOS
languages that is among them (compared by language, so `de-DE` finds `de`), and no language when
none is. An engine with a default language of its own declares the `default-spoken-language`
manifest capability and keeps getting no language in that case:

```swift
// One code per language, as transcribe(language:) expects it; empty when the model detects itself.
var languagesForHostDetection: [String] { ["en-US", "de-DE", "fr-FR"] }
```

### SpeakerDiarizationProviderPlugin

Tell who spoke when in a recording. The host owns the audio file, aligns the turns with the
transcription's timing and numbers the speakers; the provider owns its models and the inference.
`request.speakerCount` is a fixed number of speakers from `supportedSpeakerCounts`, or nil to
detect it.

A provider that can take a lower bound adopts `SpeakerDiarizationMinimumCountProviding`. The host
then asks for at least two speakers where it knows that more than one person talks, such as a call
recorded with the user's microphone and the other side on the system audio:

```swift
func diarize(
    _ request: PluginDiarizationRequest,   // speakerCount is nil
    minimumSpeakerCount: Int,
    onProgress: @Sendable @escaping (Double) -> Void
) async throws -> PluginDiarizationResult
```

`SpeakerDiarizationMinimumCountProviding` requires TypeWhisper 1.9.0 or later; declare
`"minHostVersion": "1.9.0"` when you adopt it. Providers without it get
`diarize(_:onProgress:)` for these recordings as well.

### Multi-Purpose Plugins

A single plugin class can conform to multiple protocols:

```swift
@objc(MyCloudPlugin)
final class MyCloudPlugin: NSObject, TranscriptionEnginePlugin, LLMProviderPlugin, @unchecked Sendable {
    // Implement both protocols in one plugin
}
```

---

## Host Services

Plugins receive a `HostServices` instance on activation:

```swift
func activate(host: HostServices) {
    self.host = host

    // Secure storage (plugin-scoped keychain)
    try host.storeSecret(key: "apiKey", value: "sk-...")
    let key = host.loadSecret(key: "apiKey")

    // Preferences (plugin-scoped UserDefaults)
    host.setUserDefault("value", forKey: "myPref")
    let pref = host.userDefault(forKey: "myPref")

    // File storage (~/Library/Application Support/TypeWhisper/PluginData/<pluginId>/)
    let dataDir = host.pluginDataDirectory

    // App context
    let appName = host.activeAppName
    let bundleId = host.activeAppBundleId

    // Rule names
    let rules = host.availableRuleNames

    // User workflows as read-only SDK snapshots
    let workflows = host.availableWorkflows
    let workflowTriggerWords = workflows.compactMap { workflow in
        workflow.behavior.settings["triggerWord"]
    }

    // Host UI coordination
    host.notifyCapabilitiesChanged()
    host.setStreamingDisplayActive(true)
}
```

`availableWorkflows` exposes read-only `PluginWorkflowInfo` snapshots. Plugins can inspect workflow names, templates, enabled state, trigger metadata, behavior settings, LLM provider/model choices, temperature directives, and output routing without depending on TypeWhisper's internal SwiftData models.

Local model plugins that restore a previously loaded model during activation should first check `host.shouldRestoreLoadedModelsPassively`. Rebuilt plugins that already honor that policy can adopt `HostModelLifecyclePolicyAwarePlugin` so TypeWhisper does not apply the legacy external-plugin `loadedModel` masking shim during `activate(host:)`.

When the user sets auto-unload to "Immediate", a model loaded from the plugin settings is unloaded again right away and loaded on demand for each use. `host.unloadsModelsImmediatelyAfterUse` reports that policy, and `host.modelIdLoadedOnDemand` returns the persisted `loadedModel` while it applies. Show `PluginModelLoadsOnDemandStatus` for that model instead of a Load button, and add its two strings to the plugin's string catalog.

---

## Event Bus

Subscribe to app events:

```swift
func activate(host: HostServices) {
    host.eventBus.subscribe { event in
        switch event {
        case .transcriptionCompleted(let payload):
            print("Transcribed: \(payload.finalText)")
            print("Engine: \(payload.engineUsed)")
            print("App: \(payload.appName ?? "unknown")")
        case .recordingStarted(let payload):
            print("Recording started at \(payload.timestamp)")
        case .recordingStopped(let payload):
            print("Duration: \(payload.durationSeconds)s")
        case .recorderTranscriptReady(let payload):
            print("Saved Recorder transcript: \(payload.transcriptFilePath)")
            print("Completion: \(payload.completionID)")
        case .recorderTranscriptUpdated(let payload):
            print("Speakers changed: \(payload.speakers?.map(\.name) ?? [])")
        case .textInserted(let payload):
            print("Inserted: \(payload.text)")
        case .actionCompleted(let payload):
            print("Action \(payload.actionId): \(payload.message)")
        case .transcriptionFailed(let payload):
            print("Error: \(payload.error)")
        default:
            break
        }
    }
}
```

`recorderTranscriptReady` requires TypeWhisper 1.8.0 or later. It is separate from
`transcriptionCompleted`, so existing dictation subscribers do not receive meetings.
Subscribe only with an explicit Recorder opt-in. The payload contains the saved text,
stable `recordingID`, per-save `completionID`, `completedAt`, `audioFilePath`,
`transcriptFilePath`, and an optional `markdownFilePath`, plus `recordedAt`,
`durationSeconds` and, for calendar recordings, `calendarEvent` when known. It is
emitted after a successful save, including retranscription, regardless of
live-preview settings. With speaker detection it waits until detection has finished
and carries `speakerState`, `speakers` (`isMe` marks the microphone speaker) and
`speakerSegments`. Its JSON uses snake_case keys, `source: "recorder"`, and Unix
seconds for `completed_at`, `recorded_at` and the calendar times.
Delivery is best effort; `/v1/recorder/recordings?since=...` provides the latest durable
completion per recording for catch-up. Retain the subscription ID and unsubscribe
when deactivating your plugin.

`recorderTranscriptUpdated` carries the same payload when a transcript that
`recorderTranscriptReady` announced changes afterwards: the user named, merged or
confirmed its speakers, speaker detection ran again, or the user linked the recording
to another calendar event or removed the link, which changes `calendarEvent` and
`markdownFilePath`. It holds the whole current
state, and its `completionID` and `completedAt` identify the change, so a plugin that
keeps a copy, such as a note, can replace it and skip a late, older delivery.
Automations that act once per transcript can ignore it. TypeWhisper 1.9.0 and later
send it; before the event, TypeWhisper writes the speakers into `transcriptFilePath`
and, for calendar recordings, `markdownFilePath`.

---

## Settings UI

Provide a SwiftUI view for plugin configuration:

```swift
var settingsView: AnyView? {
    AnyView(MySettingsView(plugin: self))
}
```

The view appears as a sheet when the user clicks the gear icon in Settings > Integrations.

---

## Built-in Helpers

### PluginOpenAITranscriptionHelper

For OpenAI-compatible Whisper APIs. Clips shorter than one second are padded automatically before upload so providers do not reject them as too short:

```swift
let helper = PluginOpenAITranscriptionHelper(baseURL: "https://api.groq.com/openai")
let result = try await helper.transcribe(
    audio: audio, apiKey: apiKey, modelName: "whisper-large-v3",
    language: "en", translate: false, prompt: nil
)
```

For large file transcription paths, use the compressed upload variant. It normalizes the audio for upload, encodes it as M4A before sending the OpenAI-compatible multipart request, and keeps the same response parsing behavior:

```swift
let result = try await helper.transcribeCompressedAudio(
    audio: audio, apiKey: apiKey, modelName: "whisper-large-v3",
    language: nil, translate: false, prompt: nil,
    requestTimeout: 600
)
```

### PluginAudioUtils

Helpers for short-clip handling:

```swift
let padded = PluginAudioUtils.paddedSamples(samples, minimumDuration: 1.0)
let shouldKeep = PluginAudioUtils.shouldAcceptShortClipTranscription(
    audioDuration: audio.duration,
    confidence: confidence
)
```

### PluginOpenAIChatHelper

For OpenAI-compatible chat APIs:

```swift
let helper = PluginOpenAIChatHelper(baseURL: "https://api.openai.com")
let result = try await helper.process(
    apiKey: apiKey, model: "gpt-4o",
    systemPrompt: "Fix grammar", userText: inputText
)
```

You can override or omit the output-token parameter for providers that do not use the
default `max_tokens` field, and optionally control whether `temperature` is sent:

```swift
let result = try await helper.process(
    apiKey: apiKey,
    model: "gpt-5.4",
    systemPrompt: "Fix grammar",
    userText: inputText,
    maxOutputTokens: 4096,
    maxOutputTokenParameter: "max_completion_tokens"
)
```

For GPT-5 chat-completions requests with reasoning enabled, omit `temperature` entirely:

```swift
let result = try await helper.process(
    apiKey: apiKey,
    model: "gpt-5.4",
    systemPrompt: "Fix grammar",
    userText: inputText,
    maxOutputTokens: 4096,
    maxOutputTokenParameter: "max_completion_tokens",
    reasoningEffort: "medium",
    temperature: nil
)
```

This helper stays provider-agnostic. OpenAI-compatible servers may expect different
token-limit parameter names, so plugin authors should set the appropriate field for
their provider when needed.

### PluginWavEncoder

Encode audio samples to WAV:

```swift
let wavData = PluginWavEncoder.encode(samples, sampleRate: 16000)
```

---

## Manifest Reference

| Field | Required | Description |
|-------|----------|-------------|
| `id` | Yes | Unique reverse-domain ID (e.g. `com.yourname.myplugin`) |
| `name` | Yes | Display name |
| `version` | Yes | Semver string (e.g. `1.0.0`) |
| `minHostVersion` | Yes | Minimum TypeWhisper version; new releases must use `1.7.0` or newer |
| `sdkCompatibilityVersion` | No | Exact plugin SDK compatibility line. Marketplace/external plugins must match `PluginSDKCompatibility.currentVersion`. |
| `minOSVersion` | No | Minimum macOS version (e.g. `14.0`, `26.0`). Plugin is skipped on older systems. |
| `author` | No | Author name |
| `principalClass` | Yes | Objective-C class name, must match `@objc(Name)` |
| `category` | No | Primary/legacy marketplace category: `transcription`, `tts`, `llm`, `post-processor`, `action`, `memory`, or `utility`. |
| `categories` | No | Optional list of all plugin capabilities. Use this for plugins that cover multiple surfaces, for example `["transcription", "llm"]`. |
| `capabilities` | No | Optional list of feature-level capability identifiers for overview/filter UI. Use `source-footage-progress` for engines that report real source-audio progress during file transcription. Use `live-dictation` for live-capable engines whose live session should produce the final dictation result: TypeWhisper then streams dictation through it even when the transcript preview is hidden, instead of sending one batch request after recording stops. Use `default-spoken-language` for a `HostLanguageDetectionEnginePlugin` that uses a default language of its own when it gets none: TypeWhisper then leaves the language to it when automatic detection cannot pick one, instead of passing the user's preferred macOS language. Older hosts ignore them. |
| `hosting` | No | Marketplace hosting classification: `local` or `cloud`. If omitted, TypeWhisper falls back to `requiresAPIKey == true` as cloud and otherwise local. |
| `requiresAPIKey` | No | Whether the plugin specifically needs an API key credential. This is not the Local/Cloud category; use `hosting` for that. |
| `iconSystemName` | No | SF Symbol name for marketplace and settings UI. |

---

## Publishing

To distribute via the TypeWhisper plugin marketplace:

1. Submit a PR to `main` that adds the plugin source under
   `TypeWhisperPluginSDK/Plugins/<Name>Plugin/`, its Xcode bundle target, and
   a slug-to-target mapping in `.github/workflows/plugin-release.yml`.
   The release workflow only builds plugins from this repository, so a link to
   an external source repository is not enough.
2. In the same PR, or after source review, add
   `PluginRegistry/community-v1/com.yourname.myplugin.json`.
3. Keep `releases[]` omitted or empty until a TypeWhisper maintainer publishes
   the installable artifact.
4. After review, a maintainer runs `plugin-release.yml` with
   `distribution_source=community`. The workflow builds, signs, hosts, and
   publishes the TypeWhisper-owned ZIP to `gh-pages/plugins-community-v1.json`.

Community plugins must use their own ID namespace and author name. The
`com.typewhisper` ID namespace and the author `TypeWhisper` are reserved for
official plugins and rejected by registry validation. The author check ignores
case and surrounding whitespace, so variants like ` typewhisper ` are rejected
too. The bundled `manifest.json` must use the same `id` and `author` as the
registry entry, or the community release workflow stops before building.

Community marketplace artifacts must be built and hosted by TypeWhisper.
Contributor-hosted ZIPs, personal GitHub Release assets, and other external
artifact URLs are not supported in the community registry.

The supported marketplace feed is `plugins-community-v1.json`. The older
`plugins.json` and `plugins-v1.json` feeds remain published only for historical
host releases.

Registry entry format:

```json
{
  "id": "com.yourname.myplugin",
  "name": "My Plugin",
  "author": "Your Name",
  "description": "What your plugin does.",
  "source": "community",
  "category": "transcription|tts|llm|post-processor|action|memory|utility",
  "categories": ["transcription", "llm"],
  "capabilities": ["source-footage-progress"],
  "hosting": "local|cloud",
  "requiresAPIKey": false,
  "iconSystemName": "star.fill",
  "releases": []
}
```

`source` is registry metadata for the TypeWhisper Integrations UI. Omit it for official marketplace entries; TypeWhisper treats missing values as `official`. Use `"source": "community"` for community-maintained plugins submitted to the supported `plugins-community-v1.json` feed for TypeWhisper 1.6 and newer. This field is not required in the plugin bundle manifest.

Release metadata belongs only inside `releases[]`. Community entries may omit
`releases[]` or keep it empty while source review is in progress. Once a
TypeWhisper maintainer publishes the artifact, release entries are written with
`version`, `minHostVersion`, `sdkCompatibilityVersion`, `minOSVersion`,
`supportedArchitectures`, `size`, and a TypeWhisper-owned `downloadURL`.
Do not duplicate release fields as top-level registry fields. `category` and
`categories` remain plugin-level metadata.

---

## Requirements

- macOS 14.0+
- Swift 6.0
- TypeWhisper 1.0+
