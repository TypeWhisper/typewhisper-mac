import Combine
import SwiftData
import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

private final class BudgetedDictionaryEnginePlugin: NSObject, TranscriptionEnginePlugin, DictionaryTermsBudgetProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.tests.budgeted-dictionary-engine"
    static let pluginName = "Budgeted Dictionary Engine"
    var providerIdValue = "budgeted"
    var budgetValue = DictionaryTermsBudget()

    required override init() {}

    func activate(host: HostServices) {}
    func deactivate() {}

    var providerId: String { providerIdValue }
    var providerDisplayName: String { "Budgeted Mock" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] { [] }
    var selectedModelId: String? { nil }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }
    var dictionaryTermsBudget: DictionaryTermsBudget { budgetValue }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "ok", detectedLanguage: language)
    }
}

private final class LegacyDictionaryEnginePlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.tests.legacy-dictionary-engine"
    static let pluginName = "Legacy Dictionary Engine"
    var providerIdValue = "legacy"

    required override init() {}

    func activate(host: HostServices) {}
    func deactivate() {}

    var providerId: String { providerIdValue }
    var providerDisplayName: String { "Legacy Mock" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] { [] }
    var selectedModelId: String? { nil }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "ok", detectedLanguage: language)
    }
}

private final class UnsupportedDictionaryEnginePlugin: NSObject, TranscriptionEnginePlugin, DictionaryTermsCapabilityProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.tests.unsupported-dictionary-engine"
    static let pluginName = "Unsupported Dictionary Engine"
    var providerIdValue = "unsupported"
    var supportValue: DictionaryTermsSupport = .unsupported

    required override init() {}

    func activate(host: HostServices) {}
    func deactivate() {}

    var providerId: String { providerIdValue }
    var providerDisplayName: String { "Unsupported Mock" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] { [] }
    var selectedModelId: String? { nil }
    var dictionaryTermsSupport: DictionaryTermsSupport { supportValue }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "ok", detectedLanguage: language)
    }
}

private struct SettingEnablingTestError: LocalizedError {
    var errorDescription: String? { "Download failed" }
}

private final class SettingEnablingDictionaryEnginePlugin: NSObject, TranscriptionEnginePlugin, DictionaryTermsSettingEnabling, @unchecked Sendable {
    static let pluginId = "com.typewhisper.tests.setting-enabling-dictionary-engine"
    static let pluginName = "Setting Enabling Dictionary Engine"
    var isSettingEnabled = false
    var failsToEnable = false
    private(set) var enableCallCount = 0

    required override init() {}

    func activate(host: HostServices) {}
    func deactivate() {}

    var providerId: String { "setting-enabling" }
    var providerDisplayName: String { "Setting Enabling Mock" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] { [] }
    var selectedModelId: String? { nil }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }
    var dictionaryTermsSupport: DictionaryTermsSupport { isSettingEnabled ? .supported : .requiresPluginSetting }
    var dictionaryTermsSettingSummary: String { "Recognizes terms better (about 100 MB download)." }

    func enableDictionaryTermsSetting() async throws {
        enableCallCount += 1
        // Like Parakeet: the setting turns on before its model download can fail.
        isSettingEnabled = true
        if failsToEnable {
            throw SettingEnablingTestError()
        }
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "ok", detectedLanguage: language)
    }
}

final class DictionaryTermsSettingSuggestionTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "DictionaryTermsSettingSuggestionTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        PluginManager.shared = nil
        super.tearDown()
    }

    func testPolicySuggestsOnlyForAddedTermsOnEnablableEnginesNeedingTheSetting() {
        typealias Policy = DictionaryTermsSettingSuggestionPolicy

        XCTAssertTrue(Policy.shouldSuggest(afterAdding: .term, support: .requiresPluginSetting, canEnable: true, isDismissed: false))
        XCTAssertFalse(Policy.shouldSuggest(afterAdding: .correction, support: .requiresPluginSetting, canEnable: true, isDismissed: false))
        XCTAssertFalse(Policy.shouldSuggest(afterAdding: .term, support: .requiresPluginSetting, canEnable: false, isDismissed: false))
        XCTAssertFalse(Policy.shouldSuggest(afterAdding: .term, support: .requiresPluginSetting, canEnable: true, isDismissed: true))
        XCTAssertFalse(Policy.shouldSuggest(afterAdding: .term, support: .supported, canEnable: true, isDismissed: false))
        XCTAssertFalse(Policy.shouldSuggest(afterAdding: .term, support: .unsupported, canEnable: true, isDismissed: false))
        XCTAssertFalse(Policy.shouldSuggest(afterAdding: .term, support: nil, canEnable: true, isDismissed: false))
    }

    func testPolicyKeepsSuggestionVisibleWhileEnablingOrAfterFailure() {
        typealias Policy = DictionaryTermsSettingSuggestionPolicy

        XCTAssertTrue(Policy.isVisible(support: .requiresPluginSetting, canEnable: true, isDismissed: false, activation: nil))
        XCTAssertFalse(Policy.isVisible(support: .supported, canEnable: true, isDismissed: false, activation: nil))
        XCTAssertTrue(Policy.isVisible(support: .supported, canEnable: true, isDismissed: false, activation: .enabling))
        XCTAssertTrue(Policy.isVisible(support: .supported, canEnable: true, isDismissed: false, activation: .failed("x")))
        XCTAssertFalse(Policy.isVisible(support: .requiresPluginSetting, canEnable: true, isDismissed: true, activation: nil))
        XCTAssertFalse(Policy.isVisible(support: .requiresPluginSetting, canEnable: false, isDismissed: false, activation: nil))
    }

    @MainActor
    func testAddingTermSuggestsSettingAndEnablingHidesSuggestion() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = SettingEnablingDictionaryEnginePlugin()
        let viewModel = makeViewModel(selecting: plugin, appSupportDirectory: appSupportDirectory)

        addEntry(.correction, "teh", to: viewModel)
        XCTAssertNil(viewModel.visibleTermsSettingSuggestion)

        addEntry(.term, "Kubernetes", to: viewModel)
        let suggestion = try XCTUnwrap(viewModel.visibleTermsSettingSuggestion)
        XCTAssertEqual(suggestion.providerId, plugin.providerId)
        XCTAssertEqual(suggestion.engineName, "Setting Enabling Mock")
        XCTAssertEqual(suggestion.summary, plugin.dictionaryTermsSettingSummary)
        XCTAssertNil(suggestion.activation)

        let finished = expectation(description: "Enabling finished")
        let observation = viewModel.$termsSettingActivations
            .dropFirst()
            .sink { activations in
                if activations.isEmpty { finished.fulfill() }
            }
        viewModel.enableSuggestedTermsSetting()
        XCTAssertEqual(viewModel.visibleTermsSettingSuggestion?.activation, .enabling)
        await fulfillment(of: [finished], timeout: 5)
        observation.cancel()

        XCTAssertEqual(plugin.enableCallCount, 1)
        XCTAssertNil(viewModel.visibleTermsSettingSuggestion)
        XCTAssertNil(viewModel.termsSettingSuggestionProviderId)

        // Turning the setting off elsewhere does not bring the old suggestion back.
        plugin.isSettingEnabled = false
        XCTAssertNil(viewModel.visibleTermsSettingSuggestion)
    }

    @MainActor
    func testFailedEnablingStaysVisibleAndNotNowIsRememberedPerEngine() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = SettingEnablingDictionaryEnginePlugin()
        plugin.failsToEnable = true
        let viewModel = makeViewModel(selecting: plugin, appSupportDirectory: appSupportDirectory)

        addEntry(.term, "Kubernetes", to: viewModel)
        let failed = expectation(description: "Enabling failed")
        let observation = viewModel.$termsSettingActivations
            .sink { activations in
                if case .failed = activations[plugin.providerId] { failed.fulfill() }
            }
        viewModel.enableSuggestedTermsSetting()
        await fulfillment(of: [failed], timeout: 5)
        observation.cancel()

        XCTAssertEqual(viewModel.visibleTermsSettingSuggestion?.activation, .failed("Download failed"))

        viewModel.dismissTermsSettingSuggestion()
        XCTAssertNil(viewModel.visibleTermsSettingSuggestion)
        XCTAssertNil(viewModel.termsSettingActivations[plugin.providerId])
        XCTAssertEqual(
            defaults.stringArray(forKey: UserDefaultsKeys.dismissedDictionaryTermsSettingSuggestions),
            [plugin.providerId]
        )

        plugin.isSettingEnabled = false
        let reloadedDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(reloadedDirectory) }
        let reloadedViewModel = makeViewModel(selecting: plugin, appSupportDirectory: reloadedDirectory)
        addEntry(.term, "Kustomize", to: reloadedViewModel)
        XCTAssertNil(reloadedViewModel.visibleTermsSettingSuggestion)
    }

    @MainActor
    func testEnginesWithoutEnableActionDoNotRaiseSuggestion() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = UnsupportedDictionaryEnginePlugin()
        plugin.supportValue = .requiresPluginSetting
        let viewModel = makeViewModel(selecting: plugin, appSupportDirectory: appSupportDirectory)

        addEntry(.term, "Kubernetes", to: viewModel)

        XCTAssertNil(viewModel.termsSettingSuggestionProviderId)
        XCTAssertNil(viewModel.visibleTermsSettingSuggestion)
    }

    @MainActor
    private func makeViewModel(
        selecting plugin: any TranscriptionEnginePlugin,
        appSupportDirectory: URL
    ) -> DictionaryViewModel {
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.tests.\(plugin.providerId)",
                    name: plugin.providerDisplayName,
                    version: "1.0.0",
                    principalClass: "DictionaryTermsSettingSuggestionTestsPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        return DictionaryViewModel(
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            defaults: defaults,
            selectedTranscriptionEngine: { plugin }
        )
    }

    @MainActor
    private func addEntry(_ type: DictionaryEntryType, _ original: String, to viewModel: DictionaryViewModel) {
        viewModel.startCreating(type: type)
        viewModel.editOriginal = original
        if type == .correction {
            viewModel.editReplacement = "the"
        }
        viewModel.saveEditing()
    }
}

final class DictionaryServiceTests: XCTestCase {
    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.activatedTermPacks)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.activatedTermPackStates)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedIndustryPreset)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.activatedTermPacks)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.activatedTermPackStates)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedIndustryPreset)
        PluginManager.shared = nil
        super.tearDown()
    }

    @MainActor
    func testSyncMutationBatchMatchesApplyingEachMutationAlone() throws {
        // The batch looks entries up through an index built once per call (#2072).
        func entry(
            _ type: UserDataSyncDictionaryEntryType, _ original: String, _ replacement: String? = nil,
            isRegex: Bool = false, isRegexFieldPresent: Bool? = nil, updatedAt: TimeInterval = 10
        ) -> UserDataSyncDictionaryEntry {
            UserDataSyncDictionaryEntry(
                entryType: type, original: original, replacement: replacement, caseSensitive: false,
                isEnabled: true, isRegex: isRegex, isRegexFieldPresent: isRegexFieldPresent,
                createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: updatedAt)
            )
        }
        let local = (0..<40).flatMap { [entry(.term, "term-\($0)"), entry(.correction, "wrong-\($0)", "right-\($0)")] }
            + [entry(.correction, #"\d+"#, "#", isRegex: true)]
        let mutations: [UserDataSyncMutation] = [
            .upsertDictionary(entry(.term, "TERM-3", updatedAt: 20)),
            .deleteDictionary(itemID: UserDataSyncIdentity.dictionaryItemID(entryType: DictionaryEntryType.term, original: "term-5")),
            .upsertDictionary(entry(.term, "brand-new", updatedAt: 20)),
            .upsertDictionary(entry(.correction, "Wrong-7", "fixed", updatedAt: 20)),
            .deleteDictionary(itemID: UserDataSyncIdentity.dictionaryItemID(entryType: DictionaryEntryType.correction, original: "wrong-9")),
            .upsertDictionary(entry(.correction, #"\d+"#, "number", isRegexFieldPresent: false, updatedAt: 20)),
            .deleteDictionary(itemID: UserDataSyncIdentity.dictionaryItemID(entryType: DictionaryEntryType.term, original: "missing")),
        ]
        func apply(batched: Bool) throws -> [UserDataSyncDictionaryEntry] {
            let directory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(directory) }
            let service = DictionaryService(appSupportDirectory: directory)
            try service.applyUserDataSyncMutations(local.map(UserDataSyncMutation.upsertDictionary))
            if batched {
                try service.applyUserDataSyncMutations(mutations)
            } else {
                for mutation in mutations { try service.applyUserDataSyncMutations([mutation]) }
            }
            return service.userDataSyncEntries().sorted { ($0.entryType.rawValue, $0.original) < ($1.entryType.rawValue, $1.original) }
        }

        let batched = try apply(batched: true)

        XCTAssertEqual(batched, try apply(batched: false))
        XCTAssertEqual(batched.count, local.count)
        XCTAssertEqual(batched.first { $0.original == "TERM-3" }?.updatedAt, Date(timeIntervalSince1970: 20))
        XCTAssertEqual(batched.first { $0.original == "Wrong-7" }?.replacement, "fixed")
        // The sync decides whether such an entry means the regex.
        XCTAssertEqual(
            Set(batched.filter { $0.original == #"\d+"# }.map { "\($0.replacement ?? "") \($0.isRegex)" }), ["# true", "number false"]
        )
        XCTAssertTrue(batched.contains { $0.original == "brand-new" })
        XCTAssertFalse(batched.contains { $0.original == "term-5" || $0.original == "wrong-9" })
    }

    @MainActor
    func testExistingDictionaryStoreMigratesToLiteralCorrectionsWithoutLosingEntries() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let originalID = UUID()
        try autoreleasepool {
            let (_, context) = try SwiftDataStoreFactory.create(
                for: [DictionarySchemaBeforeRegex.DictionaryEntry.self],
                storeName: "dictionary",
                in: directory
            )
            context.insert(DictionarySchemaBeforeRegex.DictionaryEntry(id: originalID))
            try context.save()
        }

        let service = DictionaryService(appSupportDirectory: directory)
        let entry = try XCTUnwrap(service.entries.first)
        XCTAssertEqual(entry.id, originalID)
        XCTAssertFalse(entry.isRegex)
        XCTAssertEqual(entry.usageCount, 7)
        XCTAssertEqual(service.applyCorrections(to: "teh"), "the")
    }

    @MainActor
    func testRegexCorrectionsMatchWindowsExamples() throws {
        let cases: [(String, String, String, String)] = [
            (#"\s+Doppelpunkt\b"#, ":", "Text  Doppelpunkt Beispiel", "Text: Beispiel"),
            (#"\s+Neue Zeile\s+"#, #"\n"#, "Erste Neue Zeile Zweite", "Erste\nZweite"),
            (#"\d{2,}"#, "#", "Code 123 und 456 Ende", "Code # und # Ende"),
            ("new line", #"\n"#, "Hello new line.", "Hello \n."),
            ("(command)", "$1 $&", "before command after", "before $1 $& after"),
            ("colon", ":", "Semicolon COLON", "Semi: :"),
            (#"\s+ähm\b"#, "", "👋 schön ähm heute", "👋 schön heute"),
            (#"(?=x)|$"#, ".", "x", ".x.")
        ]
        for (pattern, replacement, input, expected) in cases {
            let directory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(directory) }
            let service = DictionaryService(appSupportDirectory: directory)
            service.addEntry(type: .correction, original: pattern, replacement: replacement, isRegex: true)

            XCTAssertEqual(service.previewCorrections(to: input), expected, pattern)
            XCTAssertEqual(service.corrections.first?.usageCount, 0)
            XCTAssertEqual(service.applyCorrections(to: input), expected, pattern)
            XCTAssertEqual(service.corrections.first?.usageCount, 1)
        }
    }

    @MainActor
    func testRegexReplacementEscapesPreserveUnknownEscapesAndLiteralTokens() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        let replacement = #"\s\n\r\t\\n\x$1$&\"#
        service.addEntry(type: .correction, original: "command", replacement: replacement, isRegex: true)

        XCTAssertEqual(service.applyCorrections(to: "command"), " \n\r\t\\n\\x$1$&\\")
    }

    @MainActor
    func testCorrectionToCanonicallyEqualSpellingKeepsReplacementCharacters() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        // A decomposed "e" + combining acute accent replaced by the precomposed "é".
        service.addEntry(type: .correction, original: "cafe\u{301}", replacement: "caf\u{e9}")

        let corrected = service.applyCorrections(to: ["cafe\u{301} au lait"])[0]
        let preview = service.previewCorrections(to: "cafe\u{301} au lait")

        XCTAssertEqual(Array(corrected.unicodeScalars), Array("caf\u{e9} au lait".unicodeScalars))
        XCTAssertEqual(Array(preview.unicodeScalars), Array("caf\u{e9} au lait".unicodeScalars))
    }

    @MainActor
    func testCorrectionsFindOriginalsInOtherCaseOrCompositionAndKeepCaseSensitiveRules() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        service.addEntry(type: .correction, original: "Müller", replacement: "Mueller-GmbH")
        service.addEntry(type: .correction, original: "fisch", replacement: "Fish")
        service.addEntry(type: .correction, original: "IBAN", replacement: "Kontonummer", caseSensitive: true)

        // A decomposed ü, upper case and the ﬁ ligature match the original.
        XCTAssertEqual(service.applyCorrections(to: "Herr Mu\u{308}ller kommt"), "Herr Mueller-GmbH kommt")
        XCTAssertEqual(service.applyCorrections(to: "HERR MÜLLER"), "HERR Mueller-GmbH")
        XCTAssertEqual(service.applyCorrections(to: "frischer \u{FB01}sch"), "frischer Fish")
        XCTAssertEqual(service.previewCorrections(to: "Herr MU\u{308}LLER"), "Herr Mueller-GmbH")
        XCTAssertEqual(service.applyCorrections(to: "die iban bitte"), "die iban bitte")
        XCTAssertEqual(service.applyCorrections(to: "die IBAN bitte"), "die Kontonummer bitte")
    }

    @MainActor
    func testLiteralCorrectionsKeepRegexSyntaxAndReplacementEscapesLiteral() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        service.addEntry(type: .correction, original: #"\s+colon\b"#, replacement: ":")
        service.addEntry(type: .correction, original: "command", replacement: #"\n$1"#)

        XCTAssertFalse(try XCTUnwrap(service.corrections.first).isRegex)
        XCTAssertEqual(service.applyCorrections(to: "before colon command"), #"before colon \n$1"#)
    }

    @MainActor
    func testRegexFlagCaseSensitivityAndUsagePersistAndRefreshAfterEditing() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        service.addEntry(type: .correction, original: "word[0-9]", replacement: "#", caseSensitive: true, isRegex: true)
        let entry = try XCTUnwrap(service.corrections.first)

        XCTAssertEqual(service.applyCorrections(to: ["word1 WORD2", "word3"]), ["# WORD2", "#"])
        XCTAssertEqual(entry.usageCount, 1)
        let reloaded = DictionaryService(appSupportDirectory: directory)
        XCTAssertTrue(try XCTUnwrap(reloaded.corrections.first).isRegex)
        XCTAssertEqual(reloaded.applyCorrections(to: "word4 WORD5"), "# WORD5")

        service.updateEntry(entry, original: "word[0-9]", replacement: "!", caseSensitive: false, isRegex: true)
        XCTAssertEqual(service.applyCorrections(to: "WORD6"), "!")
        service.setEntryEnabled(entry, enabled: false)
        XCTAssertEqual(service.applyCorrections(to: "word1"), "word1")
        service.setEntryEnabled(entry, enabled: true)
        service.updateEntry(entry, original: "word[0-9]", replacement: "!", caseSensitive: false, isRegex: false)
        XCTAssertEqual(service.applyCorrections(to: "word1"), "word1")
    }

    @MainActor
    func testFailedCorrectionEditRestoresRuntimeAndPreservesDeferredUsage() throws {
        for wasRegex in [false, true] {
            let directory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(directory) }
            let service = DictionaryService(appSupportDirectory: directory)
            XCTAssertTrue(service.addEntry(type: .correction, original: "word", replacement: "#", caseSensitive: true, isRegex: wasRegex))
            XCTAssertTrue(service.addEntry(type: .correction, original: "teh", replacement: "the"))
            let entry = try XCTUnwrap(service.corrections.first { $0.original == "word" })
            let other = try XCTUnwrap(service.corrections.first { $0.original == "teh" })
            let viewModel = DictionaryViewModel(dictionaryService: service)
            let previousUpdatedAt = entry.updatedAt
            let previousOrder = service.correctionsForApplication.map(\.id)
            let expected = service.previewCorrections(to: "word WORD word1 teh")
            XCTAssertEqual(service.applyCorrections(to: "word teh", deferUsageCountSave: true), "# the")
            service.updateEntrySaveOverride = { throw NSError(domain: "DictionaryEditTest", code: 1) }

            viewModel.startEditing(entry)
            viewModel.editOriginal = "changed[0-9]"
            viewModel.editReplacement = "@"
            viewModel.editCaseSensitive = false
            viewModel.editIsRegex = !wasRegex
            viewModel.saveEditing()

            XCTAssertTrue(viewModel.isEditing)
            XCTAssertEqual(entry.original, "word")
            XCTAssertEqual(entry.replacement, "#")
            XCTAssertTrue(entry.caseSensitive)
            XCTAssertEqual(entry.isRegex, wasRegex)
            XCTAssertEqual(entry.updatedAt, previousUpdatedAt)
            XCTAssertEqual(entry.usageCount, 1)
            XCTAssertEqual(other.usageCount, 1)
            XCTAssertEqual(service.correctionsForApplication.map(\.id), previousOrder)
            XCTAssertEqual(service.previewCorrections(to: "word WORD word1 teh"), expected)
            viewModel.cancelEditing()
            XCTAssertFalse(viewModel.isEditing)
            XCTAssertEqual(service.previewCorrections(to: "word WORD word1 teh"), expected)

            let beforeFlush = DictionaryService(appSupportDirectory: directory)
            XCTAssertEqual(beforeFlush.previewCorrections(to: "word WORD word1 teh"), expected)
            XCTAssertTrue(beforeFlush.corrections.allSatisfy { $0.usageCount == 0 })
            service.saveDeferredUsageCounts()
            let reloaded = DictionaryService(appSupportDirectory: directory)
            let persisted = try XCTUnwrap(reloaded.corrections.first { $0.id == entry.id })
            XCTAssertEqual(persisted.original, "word")
            XCTAssertEqual(persisted.replacement, "#")
            XCTAssertTrue(persisted.caseSensitive)
            XCTAssertEqual(persisted.isRegex, wasRegex)
            XCTAssertEqual(persisted.updatedAt, previousUpdatedAt)
            XCTAssertTrue(reloaded.corrections.allSatisfy { $0.usageCount == 1 })
            XCTAssertEqual(reloaded.previewCorrections(to: "word WORD word1 teh"), expected)

            service.updateEntrySaveOverride = nil
            viewModel.startEditing(entry)
            viewModel.editOriginal = "changed[0-9]"
            viewModel.editReplacement = "@"
            viewModel.editCaseSensitive = false
            viewModel.editIsRegex = !wasRegex
            viewModel.saveEditing()
            XCTAssertFalse(viewModel.isEditing)
            XCTAssertEqual(entry.isRegex, !wasRegex)
            XCTAssertEqual(service.previewCorrections(to: wasRegex ? "changed[0-9]" : "CHANGED5"), "@")
        }
    }

    @MainActor
    func testFailedTermEditRestoresThresholdAndMetadata() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        XCTAssertTrue(service.addEntry(type: .term, original: "Word", caseSensitive: true, ctcMinSimilarity: 0.7))
        let entry = try XCTUnwrap(service.terms.first)
        let previousUpdatedAt = entry.updatedAt
        service.updateEntrySaveOverride = { throw NSError(domain: "DictionaryEditTest", code: 1) }

        XCTAssertFalse(service.updateEntry(entry, original: "Changed", replacement: nil, caseSensitive: false, ctcMinSimilarity: 0.9))
        XCTAssertEqual(entry.original, "Word")
        XCTAssertTrue(entry.caseSensitive)
        XCTAssertEqual(entry.ctcMinSimilarity, 0.7)
        XCTAssertEqual(entry.updatedAt, previousUpdatedAt)
        XCTAssertEqual(service.enabledTermHints(), [PluginDictionaryTermHint(text: "Word", ctcMinSimilarity: 0.7)])
    }

    @MainActor
    func testInvalidAndSlowRegexCorrectionsAreSkippedWithoutPartialReplacement() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        service.addEntry(type: .correction, original: "[", replacement: "invalid", isRegex: true)
        service.addEntry(type: .correction, original: #"ok|(a+)+$"#, replacement: "slow", isRegex: true)
        service.addEntry(type: .correction, original: "teh", replacement: "the")
        let suffix = String(repeating: "a", count: 100) + "!"
        let input = "[ ok teh " + suffix
        let start = ContinuousClock.now

        XCTAssertEqual(service.applyCorrections(to: input), "[ ok the " + suffix)
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        XCTAssertTrue(service.corrections.filter(\.isRegex).allSatisfy { $0.usageCount == 0 })
        XCTAssertEqual(service.corrections.first { !$0.isRegex }?.usageCount, 1)
    }

    @MainActor
    func testRegexBudgetExcludesTimeBetweenMatchesButSharesMatchingTime() {
        var time = ContinuousClock.now
        var budget = RegexCorrectionBudget(now: { time })
        time += .seconds(2) // Literal corrections before the first regex.
        XCTAssertEqual(budget.perform { deadline in
            XCTAssertEqual(time.duration(to: deadline), .milliseconds(250))
            time += .milliseconds(100)
            return "first"
        }, "first")
        time += .seconds(2) // Literal corrections interleaved between regex rules.
        XCTAssertEqual(budget.perform { deadline in
            XCTAssertEqual(time.duration(to: deadline), .milliseconds(150))
            time += .milliseconds(150)
            return "second"
        }, "second")
        XCTAssertNil(budget.perform { _ in
            XCTFail("An exhausted budget must not run another match")
            return "unexpected"
        })
    }

    @MainActor
    func testRegexBudgetIsSharedAcrossRulesAndRelatedTextFields() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        service.addEntry(type: .correction, original: "ok|(a+)+$", replacement: "slow", isRegex: true)
        service.addEntry(type: .correction, original: "(a+)+$", replacement: "slow", isRegex: true)
        service.addEntry(type: .correction, original: "teh", replacement: "the")
        let slowText = "ok teh " + String(repeating: "a", count: 100) + "!"
        let inputs = ["ok teh"] + Array(repeating: slowText, count: 12)
        let start = ContinuousClock.now
        let results = service.applyCorrections(to: inputs)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1.5))
        // The fast first field is rolled back when the same rule times out on a later field.
        XCTAssertEqual(results, inputs.map { $0.replacingOccurrences(of: "teh", with: "the") })
        XCTAssertTrue(service.corrections.filter(\.isRegex).allSatisfy { $0.usageCount == 0 })
    }

    @MainActor
    func testRegexIdentityPreservesPatternCaseAndModeInEditorAndImport() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        let viewModel = DictionaryViewModel(dictionaryService: service)
        for pattern in [#"\d"#, #"\D"#] {
            viewModel.startCreating(type: .correction)
            viewModel.editOriginal = pattern
            viewModel.editReplacement = "#"
            viewModel.editIsRegex = true
            XCTAssertTrue(viewModel.canSaveEditing)
            viewModel.saveEditing()
            XCTAssertFalse(viewModel.isEditing)
        }
        XCTAssertEqual(service.entries.count, 2)
        XCTAssertTrue(service.appImportSnapshot.isEmpty)
        viewModel.startCreating(type: .correction)
        viewModel.editOriginal = #"\d"#
        viewModel.editIsRegex = true
        XCTAssertFalse(viewModel.canSaveEditing)
        viewModel.saveEditing()
        XCTAssertTrue(viewModel.isEditing)
        XCTAssertNotNil(viewModel.error)
        viewModel.editIsRegex = false
        XCTAssertTrue(viewModel.canSaveEditing)
        viewModel.saveEditing()
        XCTAssertEqual(service.entries.count, 3)
        let encoded = Data(DictionaryExporter.exportJSON(service.entries).utf8)
        let importedDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(importedDirectory) }
        let imported = DictionaryService(appSupportDirectory: importedDirectory)
        let parsed = try DictionaryExporter.parseJSON(encoded)
        imported.importEntries(parsed.map {
            (type: $0.type, original: $0.original, replacement: $0.replacement, caseSensitive: $0.caseSensitive,
             isRegex: $0.isRegex, isEnabled: $0.isEnabled, ctcMinSimilarity: $0.ctcMinSimilarity, source: $0.source)
        })
        XCTAssertEqual(imported.entries.count, 3)
        XCTAssertEqual(imported.entries.filter(\.isRegex).count, 2)
    }

    @MainActor
    func testRegexEditorValidatesPatternsAndPreservesMode() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        let viewModel = DictionaryViewModel(dictionaryService: service)
        viewModel.startCreating(type: .correction)
        viewModel.editOriginal = "["
        XCTAssertTrue(viewModel.canSaveEditing)
        viewModel.editIsRegex = true
        XCTAssertFalse(viewModel.canSaveEditing)
        viewModel.saveEditing()
        XCTAssertTrue(viewModel.isEditing)
        XCTAssertTrue(service.entries.isEmpty)

        viewModel.editOriginal = #"\d+"#
        viewModel.editReplacement = "#"
        XCTAssertTrue(viewModel.canSaveEditing)
        viewModel.saveEditing()
        let entry = try XCTUnwrap(service.corrections.first)
        XCTAssertTrue(entry.isRegex)
        viewModel.startEditing(entry)
        XCTAssertTrue(viewModel.editIsRegex)
        let reloadedViewModel = DictionaryViewModel(dictionaryService: service)
        XCTAssertTrue(try XCTUnwrap(reloadedViewModel.filteredListRows.first?.entryRows.first).isRegex)
        viewModel.editIsRegex = false
        viewModel.saveEditing()
        XCTAssertFalse(entry.isRegex)
        viewModel.startCreating(type: .term)
        XCTAssertFalse(viewModel.editIsRegex)
    }

    @MainActor
    func testDuplicateLookupMatchesAScanOfAllEntriesThroughEditsAndFailedSaves() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        // Synced or older stores can hold several entries with the same identity.
        try autoreleasepool {
            let (_, context) = try SwiftDataStoreFactory.create(
                for: [DictionaryEntry.self], storeName: "dictionary", in: directory
            )
            let seeded: [(DictionaryEntryType, String, Bool)] = [
                (.term, "Kubernetes", false), (.term, "kubernetes", false), (.term, "Café", false),
                (.correction, "teh", false), (.correction, "TEH", false), (.correction, "kubernetes", false),
                (.correction, #"\d+"#, true), (.correction, #"\D+"#, true), (.correction, #"\d+"#, false),
            ]
            for (type, original, isRegex) in seeded {
                context.insert(DictionaryEntry(
                    type: type, original: original, replacement: type == .term ? nil : "x", isRegex: isRegex
                ))
            }
            try context.save()
        }
        let service = DictionaryService(appSupportDirectory: directory)
        XCTAssertEqual(service.entries.count, 9)

        // The comparison the lookup replaces: the first entry in `entries` order with the same identity.
        func scan(_ type: DictionaryEntryType, _ original: String, _ isRegex: Bool, excluding id: UUID?) -> DictionaryEntry? {
            let key = DictionaryService.entryIdentity(type: type, original: original, isRegex: isRegex)
            return service.entries.first {
                $0.id != id && DictionaryService.entryIdentity(type: $0.type, original: $0.original, isRegex: $0.isRegex) == key
            }
        }
        let probes: [(DictionaryEntryType, String, Bool)] = [
            (.term, "KUBERNETES", false), (.term, "kubernetes", true), (.term, "cafe", false), (.term, "CAFÉ", false),
            (.correction, "Teh", false), (.correction, "teh", true), (.correction, #"\d+"#, true),
            (.correction, #"\D+"#, true), (.correction, #"\d+"#, false), (.correction, "tehh", false),
        ]
        func assertLookupsMatchScan(line: UInt = #line) {
            for (type, original, isRegex) in probes {
                for excluded in [nil] + service.entries.map({ $0.id as UUID? }) {
                    XCTAssertTrue(
                        service.duplicateEntry(type: type, original: original, isRegex: isRegex, excluding: excluded)
                            === scan(type, original, isRegex, excluding: excluded),
                        "\(type) \(original) regex: \(isRegex)", line: line
                    )
                }
            }
        }
        assertLookupsMatchScan()

        // The editor reads the validation on every keystroke.
        let viewModel = DictionaryViewModel(dictionaryService: service)
        let teh = try XCTUnwrap(service.entries.first { $0.original == "teh" })
        viewModel.startEditing(teh)
        for typed in ["t", "te", "teh", "Teh", "tehh"] {
            viewModel.editOriginal = typed
            XCTAssertEqual(viewModel.canSaveEditing, scan(.correction, typed, false, excluding: teh.id) == nil, typed)
        }

        // A failed save restores the edit without loading the entries again.
        service.updateEntrySaveOverride = { throw NSError(domain: "DictionaryLookupTest", code: 1) }
        XCTAssertFalse(service.updateEntry(teh, original: "tehh", replacement: "the", caseSensitive: false))
        service.updateEntrySaveOverride = nil
        assertLookupsMatchScan()
        XCTAssertTrue(service.updateEntry(teh, original: "tehh", replacement: "the", caseSensitive: false))
        assertLookupsMatchScan()
        try service.upsertAPICorrection(original: "Teh", replacement: "the", caseSensitive: false)
        assertLookupsMatchScan()
        try service.setAPITerms(["KUBERNETES"], replaceExisting: false)
        assertLookupsMatchScan()
        service.deleteEntry(try XCTUnwrap(service.entries.first { $0.type == .term && $0.original == "KUBERNETES" }))
        assertLookupsMatchScan()
    }

    @MainActor
    func testEditingATermKeepsAThresholdOutsideTheSliderRange() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        let viewModel = DictionaryViewModel(dictionaryService: service)

        for (index, stored) in ([0.2, 0.437, 1.0] as [Float]).enumerated() {
            let name = "Term\(index)"
            XCTAssertTrue(service.addEntry(type: .term, original: name, ctcMinSimilarity: stored))
            let entry = try XCTUnwrap(service.entries.first { $0.original == name })

            viewModel.startEditing(entry)
            viewModel.editCaseSensitive = true
            viewModel.saveEditing()
            XCTAssertTrue(entry.caseSensitive, name)
            XCTAssertEqual(entry.ctcMinSimilarity, stored, name)

            // Another option and back to Advanced without moving the slider changes nothing.
            viewModel.startEditing(entry)
            viewModel.editTermBoostingMode = .strong
            XCTAssertEqual(viewModel.editCtcMinSimilarity, 0.5, name)
            viewModel.editTermBoostingMode = .advanced
            XCTAssertEqual(viewModel.editCtcMinSimilarity, stored, name)

            // The slider's own value applies once it moved, also when it moves back to its end.
            let sliderStart = viewModel.editAdvancedCtcMinSimilarity
            viewModel.editAdvancedCtcMinSimilarity = 0.6
            viewModel.editAdvancedCtcMinSimilarity = sliderStart
            viewModel.saveEditing()
            XCTAssertEqual(entry.ctcMinSimilarity, Float(sliderStart), name)
        }

        // The next term starts with the default threshold, not with the last edited one.
        viewModel.startEditing(try XCTUnwrap(service.entries.first))
        viewModel.startCreating(type: .term)
        XCTAssertNil(viewModel.editCtcMinSimilarity)
        viewModel.editTermBoostingMode = .advanced
        XCTAssertEqual(viewModel.editCtcMinSimilarity, 0.65)
    }

    @MainActor
    func testSyncRoundTripPreservesRegexAndDecodesLegacyEntriesAsLiteral() throws {
        let sourceDirectory = try TestSupport.makeTemporaryDirectory()
        let destinationDirectory = try TestSupport.makeTemporaryDirectory()
        defer {
            TestSupport.remove(sourceDirectory)
            TestSupport.remove(destinationDirectory)
        }
        let source = DictionaryService(appSupportDirectory: sourceDirectory)
        source.addEntry(type: .correction, original: #"\d+"#, replacement: "#", isRegex: true)
        let data = try JSONEncoder().encode(source.userDataSyncEntries())
        let entries = try JSONDecoder().decode([UserDataSyncDictionaryEntry].self, from: data)
        XCTAssertTrue(try XCTUnwrap(entries.first).isRegex)

        let destination = DictionaryService(appSupportDirectory: destinationDirectory)
        try destination.applyUserDataSyncMutations(entries.map(UserDataSyncMutation.upsertDictionary))
        XCTAssertEqual(destination.applyCorrections(to: "Code 123"), "Code #")

        var legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        legacyJSON[0].removeValue(forKey: "isRegex")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let legacyEntries = try JSONDecoder().decode([UserDataSyncDictionaryEntry].self, from: legacyData)
        XCTAssertFalse(try XCTUnwrap(legacyEntries.first).isRegex)
        XCTAssertFalse(try XCTUnwrap(legacyEntries.first).isRegexFieldPresent)
        // An entry without the field is a literal of its own here. The sync resolves changes of a regex.
        try destination.applyUserDataSyncMutations(legacyEntries.map(UserDataSyncMutation.upsertDictionary))
        XCTAssertEqual(destination.applyCorrections(to: "Code 123"), "Code #")
        XCTAssertEqual(destination.entries.count, 2)

        legacyJSON[0]["isRegex"] = false
        let literalEntries = try JSONDecoder().decode([UserDataSyncDictionaryEntry].self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        try destination.applyUserDataSyncMutations(literalEntries.map(UserDataSyncMutation.upsertDictionary))
        XCTAssertEqual(destination.entries.count, 2)
        try destination.applyUserDataSyncMutations([.deleteDictionary(itemID:
            UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.correction, original: #"\d+"#, isRegex: true)
        )])
        XCTAssertEqual(destination.applyCorrections(to: "Code 123"), "Code 123")
    }

    @MainActor
    func testDictionaryTermsCorrectionsAndLearning() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)

        service.addEntry(type: .term, original: "TypeWhisper")
        service.addEntry(type: .term, original: "typewhisper")
        service.addEntry(type: .correction, original: "teh", replacement: "the")

        XCTAssertEqual(service.termsCount, 1)
        XCTAssertEqual(service.correctionsCount, 1)
        XCTAssertEqual(service.getTermsForPrompt(providerId: nil), "TypeWhisper")

        let corrected = service.applyCorrections(to: "teh TypeWhisper")
        XCTAssertEqual(corrected, "the TypeWhisper")
        XCTAssertEqual(service.corrections.first?.usageCount, 1)

        service.learnCorrection(original: "langauge", replacement: "language")
        XCTAssertEqual(service.correctionsCount, 2)
    }

    @MainActor
    func testDeferredCorrectionUsageCountsAreSavedOnlyWhenRequested() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "teh", replacement: "the")

        XCTAssertEqual(service.applyCorrections(to: "teh", deferUsageCountSave: true), "the")
        XCTAssertEqual(service.applyCorrections(to: "teh", deferUsageCountSave: true), "the")
        XCTAssertEqual(service.corrections.first?.usageCount, 2)
        XCTAssertEqual(DictionaryService(appSupportDirectory: appSupportDirectory).corrections.first?.usageCount, 0)

        service.saveDeferredUsageCounts()

        XCTAssertEqual(DictionaryService(appSupportDirectory: appSupportDirectory).corrections.first?.usageCount, 2)
    }

    @MainActor
    func testCorrectionTiesDoNotDependOnInsertionOrFetchOrder() throws {
        let literal = DictionaryEntry(type: .correction, original: "foo", replacement: "A")
        let regex = DictionaryEntry(type: .correction, original: "foo", replacement: "B", isRegex: true)
        let preceding = DictionaryEntry(type: .correction, original: "bar", replacement: "foo")
        for order in [[literal, regex, preceding], [literal, preceding, regex],
                      [regex, literal, preceding], [regex, preceding, literal],
                      [preceding, literal, regex], [preceding, regex, literal]] {
            XCTAssertEqual(DictionaryService.orderedForApplication(order).map(\.id),
                           [preceding.id, literal.id, regex.id])
            let directory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(directory) }
            let service = DictionaryService(appSupportDirectory: directory)
            for entry in order {
                XCTAssertTrue(service.addEntry(type: .correction, original: entry.original,
                                               replacement: entry.replacement, isRegex: entry.isRegex))
            }
            XCTAssertEqual(service.previewCorrections(to: "bar foo"), "A A")
            XCTAssertEqual(service.applyCorrections(to: "bar foo"), "A A")
            XCTAssertEqual(DictionaryService(appSupportDirectory: directory).applyCorrections(to: "bar foo"), "A A")
        }
    }

    @MainActor
    func testLongerCorrectionOriginalsApplyBeforeShorterPrefixes() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        // Alphabetical order would apply "clawed" first and leave "Claude code".
        service.addEntry(type: .correction, original: "clawed", replacement: "Claude")
        service.addEntry(type: .correction, original: "clawed code", replacement: "Claude Code")

        XCTAssertEqual(service.corrections.map(\.original), ["clawed", "clawed code"])
        XCTAssertEqual(service.correctionsForApplication.map(\.original), ["clawed code", "clawed"])
        XCTAssertEqual(
            service.applyCorrections(to: "Clawed code is not Clawed desktop"),
            "Claude Code is not Claude desktop"
        )
    }

    @MainActor
    func testCorrectionIsNotReappliedInsideItsOwnReplacement() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        // Boundary matching: the period after "GitHub" is a word boundary.
        service.addEntry(type: .correction, original: "GitHub", replacement: "GitHub.com")
        // Substring matching: the original has no word characters.
        service.addEntry(type: .correction, original: "--", replacement: "---")

        XCTAssertEqual(service.applyCorrections(to: "Visit GitHub"), "Visit GitHub.com")
        XCTAssertEqual(service.applyCorrections(to: "Visit GitHub.com"), "Visit GitHub.com")
        XCTAssertEqual(service.applyCorrections(to: "GitHub and GitHub.com"), "GitHub.com and GitHub.com")
        XCTAssertEqual(service.applyCorrections(to: "a -- b"), "a --- b")
        XCTAssertEqual(service.applyCorrections(to: "a --- b"), "a --- b")
        XCTAssertEqual(service.applyCorrections(to: service.applyCorrections(to: "a -- b and -- c")), "a --- b and --- c")
    }

    @MainActor
    func testCaseFoldedReplacementIsNotReexpandedAndFullCaseFoldCorrectionsStillApply() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        // `Strasse` matches the `Straße` inside its own replacement (ß folds to ss).
        service.addEntry(type: .correction, original: "Strasse", replacement: "Straße.")
        // Here the folded match spans the whole replacement, like a case-only correction.
        service.addEntry(type: .correction, original: "gasse", replacement: "Gaße")

        XCTAssertEqual(service.applyCorrections(to: "Die Strasse"), "Die Straße.")
        XCTAssertEqual(service.applyCorrections(to: "Die Straße."), "Die Straße.")
        XCTAssertEqual(service.applyCorrections(to: "die gasse"), "die Gaße")
        XCTAssertEqual(service.applyCorrections(to: service.applyCorrections(to: "die gasse")), "die Gaße")
    }

    @MainActor
    func testReplacementContextIsMatchedAcrossCaseFoldedLengthDifferences() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        // The replacement's prefix `ß` is spelled `ss` in the text: one Character versus two.
        service.addEntry(type: .correction, original: "--", replacement: "ß--.")

        XCTAssertEqual(service.applyCorrections(to: "a -- b"), "a ß--. b")
        XCTAssertEqual(service.applyCorrections(to: "a ß--. b"), "a ß--. b")
        XCTAssertEqual(service.applyCorrections(to: "a ss--. b"), "a ss--. b")
        XCTAssertEqual(service.applyCorrections(to: service.applyCorrections(to: "a -- b")), "a ß--. b")
    }

    @MainActor
    func testRunsThatAlreadyReadAsTheReplacementAreNotExpanded() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "--", replacement: "---")

        // Two corrected runs back to back: a match straddling their seam is still part of
        // an existing replacement, so a repeated pass leaves the six hyphens alone.
        XCTAssertEqual(service.applyCorrections(to: "a ------ b"), "a ------ b")
        XCTAssertEqual(service.applyCorrections(to: service.applyCorrections(to: "a ------ b")), "a ------ b")
        // Policy: text that already reads as the replacement is treated as corrected, even
        // when it was dictated that way (two raw originals back to back contain `---`).
        XCTAssertEqual(service.applyCorrections(to: "a ---- b"), "a ---- b")
    }

    @MainActor
    func testPreviewCorrectionsDoesNotCountUsage() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "clawed", replacement: "Claude")
        service.addEntry(type: .correction, original: "clawed code", replacement: "Claude Code")

        XCTAssertEqual(service.previewCorrections(to: "clawed code and clawed"), "Claude Code and Claude")
        XCTAssertEqual(service.corrections.map(\.usageCount), [0, 0])
    }

    @MainActor
    func testVocabularyForPromptMergesTermsAndCorrectionTargets() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "Wikipeadia")
        service.addEntry(type: .term, original: "Claude")
        service.addEntry(type: .correction, original: "dev and think", replacement: "DEVONthink")
        service.addEntry(type: .correction, original: "claw", replacement: "claude")
        service.addEntry(type: .correction, original: "um", replacement: "")
        service.addEntry(type: .correction, original: #"\s+new line\s+"#, replacement: #"\n"#, isRegex: true)
        service.addEntry(type: .term, original: "Disabled Term")
        let disabledTerm = try XCTUnwrap(service.terms.first { $0.original == "Disabled Term" })
        service.setEntryEnabled(disabledTerm, enabled: false)

        XCTAssertEqual(service.vocabularyForPrompt(), ["Claude", "DEVONthink", "Wikipeadia"])
        XCTAssertEqual(service.vocabularyForPrompt(limit: 2), ["Claude", "DEVONthink"])
    }

    @MainActor
    func testVocabularyForPromptFollowsEveryDictionaryChange() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "Claude")
        XCTAssertEqual(service.vocabularyForPrompt(), ["Claude"])
        XCTAssertEqual(service.vocabularyForPrompt(), ["Claude"])

        service.addEntry(type: .correction, original: "dev and think", replacement: "DEVONthink")
        XCTAssertEqual(service.vocabularyForPrompt(), ["Claude", "DEVONthink"])
        XCTAssertEqual(service.vocabularyForPrompt(limit: 1), ["Claude"])
        XCTAssertEqual(service.vocabularyForPrompt(), ["Claude", "DEVONthink"])

        let term = try XCTUnwrap(service.terms.first)
        XCTAssertTrue(service.updateEntry(term, original: "Wikipeadia", replacement: nil, caseSensitive: false))
        XCTAssertEqual(service.vocabularyForPrompt(), ["DEVONthink", "Wikipeadia"])

        let correction = try XCTUnwrap(service.corrections.first)
        service.setEntryEnabled(correction, enabled: false)
        XCTAssertEqual(service.vocabularyForPrompt(), ["Wikipeadia"])

        service.deleteEntry(try XCTUnwrap(service.terms.first))
        XCTAssertEqual(service.vocabularyForPrompt(), [])
    }

    @MainActor
    func testBatchCorrectionsUpdateRelatedTextsAndCountEachCorrectionOnce() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "teh", replacement: "the")

        XCTAssertEqual(
            service.applyCorrections(to: ["teh TypeWhisper", "teh first segment", "unchanged"]),
            ["the TypeWhisper", "the first segment", "unchanged"]
        )
        XCTAssertEqual(service.corrections.first?.usageCount, 1)

        XCTAssertEqual(
            service.applyCorrections(to: ["already correct", "still unchanged"]),
            ["already correct", "still unchanged"]
        )
        XCTAssertEqual(service.corrections.first?.usageCount, 1)
    }

    @MainActor
    func testBatchLearningSkipsDuplicatesAndUndoDeletesOnlyMatchingCreatedEntries() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "teh", replacement: "the")

        let learned = service.learnCorrections([
            CorrectionSuggestion(original: "teh", replacement: "the"),
            CorrectionSuggestion(original: "langauge", replacement: "language"),
            CorrectionSuggestion(original: "recieve", replacement: "receive"),
            CorrectionSuggestion(original: "recieve", replacement: "receipt")
        ])

        XCTAssertEqual(learned.count, 2)
        XCTAssertEqual(learned.map(\.original), ["langauge", "recieve"])
        XCTAssertEqual(service.correctionsCount, 3)
        XCTAssertEqual(
            service.corrections.filter { $0.source == .autoLearned }.map(\.original),
            ["langauge", "recieve"]
        )

        let protectedEntry = try XCTUnwrap(service.corrections.first { $0.original == "langauge" })
        service.updateEntry(
            protectedEntry,
            original: protectedEntry.original,
            replacement: "languages",
            caseSensitive: protectedEntry.caseSensitive
        )

        service.undoLearnedCorrections(learned)

        XCTAssertEqual(service.correctionsCount, 2)
        XCTAssertTrue(service.corrections.contains { $0.original == "teh" })
        XCTAssertTrue(service.corrections.contains { $0.original == "langauge" && $0.replacement == "languages" })
        XCTAssertFalse(service.corrections.contains { $0.original == "recieve" })
    }

    @MainActor
    func testEmptyCorrectionReplacementPersistsAndRemovesText() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "¿", replacement: "")

        XCTAssertEqual(service.correctionsCount, 1)
        XCTAssertEqual(service.corrections.first?.replacement, "")
        XCTAssertEqual(service.applyCorrections(to: "¿Como estas?"), "Como estas?")
        XCTAssertEqual(service.corrections.first?.usageCount, 1)

        let reloadedService = DictionaryService(appSupportDirectory: appSupportDirectory)
        XCTAssertEqual(reloadedService.correctionsCount, 1)
        XCTAssertEqual(reloadedService.corrections.first?.replacement, "")
        XCTAssertEqual(reloadedService.applyCorrections(to: "¿Como estas?"), "Como estas?")
        reloadedService.loadEntries()
        XCTAssertEqual(reloadedService.corrections.first?.usageCount, 2)
    }

    @MainActor
    func testBatchLearningAllowsEmptyReplacementCorrections() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)

        let learned = service.learnCorrections([
            CorrectionSuggestion(original: "filler", replacement: "")
        ])

        XCTAssertEqual(learned.count, 1)
        XCTAssertEqual(learned.first?.original, "filler")
        XCTAssertEqual(learned.first?.replacement, "")
        XCTAssertEqual(service.applyCorrections(to: "drop filler text"), "drop text")
    }

    @MainActor
    func testWhitespaceBearingLatinFillerCorrectionsStillApplyAtWordBoundaries() throws {
        let plainDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(plainDirectory) }

        let plainService = DictionaryService(appSupportDirectory: plainDirectory)
        plainService.addEntry(type: .correction, original: "um", replacement: "")

        XCTAssertEqual(plainService.applyCorrections(to: "Um I think this works"), "I think this works")
        XCTAssertEqual(plainService.applyCorrections(to: "I said um today"), "I said today")

        let whitespaceDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(whitespaceDirectory) }

        let service = DictionaryService(appSupportDirectory: whitespaceDirectory)
        service.addEntry(type: .correction, original: "um ", replacement: "")
        service.addEntry(type: .correction, original: " huh", replacement: "")

        XCTAssertEqual(service.applyCorrections(to: "Um I think this works"), "I think this works")
        XCTAssertEqual(service.applyCorrections(to: "I said um today"), "I said today")
        XCTAssertEqual(service.applyCorrections(to: "this was huh"), "this was")
    }

    @MainActor
    func testWhitespaceBearingFillerCorrectionsKeepOneSeparatorBetweenWords() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: " um ", replacement: "")

        XCTAssertEqual(service.applyCorrections(to: "I said um today"), "I said today")
        XCTAssertEqual(service.applyCorrections(to: "I said, um today"), "I said, today")
    }

    @MainActor
    func testLatinCorrectionsMatchWholeWordsOnly() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "rake", replacement: "RAKE")
        service.addEntry(type: .correction, original: "um", replacement: "")
        service.addEntry(type: .correction, original: "um ", replacement: "")

        XCTAssertEqual(service.applyCorrections(to: "rake"), "RAKE")
        XCTAssertEqual(service.applyCorrections(to: "Rake"), "RAKE")
        XCTAssertEqual(service.applyCorrections(to: "brake rakes"), "brake rakes")
        XCTAssertEqual(service.applyCorrections(to: "Use rake, rake/brake, and (rake)."), "Use RAKE, RAKE/brake, and (RAKE).")
        XCTAssertEqual(service.applyCorrections(to: "umbrella stand"), "umbrella stand")
        XCTAssertEqual(service.applyCorrections(to: "album art"), "album art")
    }

    @MainActor
    func testCorrectionsDoNotReplaceInsideLongerKatakanaWords() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "ライン", replacement: "LINE")
        service.addEntry(type: .correction, original: "リフ", replacement: "LIFF")

        XCTAssertEqual(service.applyCorrections(to: "具体的にはオンライン。"), "具体的にはオンライン。")
        XCTAssertEqual(service.applyCorrections(to: "リファレンス。"), "リファレンス。")
        XCTAssertEqual(service.applyCorrections(to: "ラインで送って。"), "LINEで送って。")
    }

    @MainActor
    func testCorrectionsStillApplyForKnownJapaneseNameAndBrandTerms() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "恋ちゃん", replacement: "こいちゃん")
        service.addEntry(type: .correction, original: "鯉フィット", replacement: "Koi-Fit")

        XCTAssertEqual(service.applyCorrections(to: "恋ちゃんです。"), "こいちゃんです。")
        XCTAssertEqual(service.applyCorrections(to: "今日は恋ちゃんです。"), "今日はこいちゃんです。")
        XCTAssertEqual(service.applyCorrections(to: "鯉フィットの件です。"), "Koi-Fitの件です。")
        XCTAssertEqual(service.applyCorrections(to: "今日は鯉フィットの件です。"), "今日はKoi-Fitの件です。")
        XCTAssertEqual(service.applyCorrections(to: "鯉フィットネスではありません。"), "鯉フィットネスではありません。")
    }

    @MainActor
    func testCorrectionsDoNotFoldJapaneseDakutenDifferences() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "ハン", replacement: "HAN")

        XCTAssertEqual(service.applyCorrections(to: "ハンで始まる。"), "HANで始まる。")
        XCTAssertEqual(service.applyCorrections(to: "バンで始まる。"), "バンで始まる。")
    }

    @MainActor
    func testMixedJapaneseCorrectionsDoNotReplaceInsideCompoundWords() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "日本", replacement: "Japan")
        service.addEntry(type: .correction, original: "東京", replacement: "Tokyo")

        XCTAssertEqual(service.applyCorrections(to: "日本です。"), "Japanです。")
        XCTAssertEqual(service.applyCorrections(to: "これは日本です。"), "これはJapanです。")
        XCTAssertEqual(service.applyCorrections(to: "東京へ行く。"), "Tokyoへ行く。")
        XCTAssertEqual(service.applyCorrections(to: "明日は東京へ行く。"), "明日はTokyoへ行く。")
        XCTAssertEqual(service.applyCorrections(to: "日本から出発します。"), "Japanから出発します。")
        XCTAssertEqual(service.applyCorrections(to: "日本まで送ってください。"), "Japanまで送ってください。")
        XCTAssertEqual(service.applyCorrections(to: "日本語です。"), "日本語です。")
        XCTAssertEqual(service.applyCorrections(to: "東京都です。"), "東京都です。")
    }

    @MainActor
    func testShortJapaneseCorrectionsDoNotReplaceInsideWordsContainingParticles() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "だ", replacement: "です")

        XCTAssertEqual(service.applyCorrections(to: "からだです。"), "からだです。")
    }

    @MainActor
    func testSingleCharacterCorrectionsDoNotUseMultiCharacterParticleSuffixesInsideWords() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "ち", replacement: "地")

        XCTAssertEqual(service.applyCorrections(to: "ちからです。"), "ちからです。")
    }

    @MainActor
    func testChineseCorrectionsMatchWholeWordsInsideSentences() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "章伟", replacement: "张伟")
        service.addEntry(type: .correction, original: "章偉", replacement: "張偉")

        XCTAssertEqual(service.applyCorrections(to: "今天找章伟确认一下需求"), "今天找张伟确认一下需求")
        XCTAssertEqual(service.applyCorrections(to: "今天找章偉確認一下需求"), "今天找張偉確認一下需求")
        XCTAssertEqual(service.applyCorrections(to: "请把这个发给章伟明天看"), "请把这个发给张伟明天看")
        XCTAssertEqual(service.applyCorrections(to: "PM章伟确认一下API设计"), "PM张伟确认一下API设计")
        XCTAssertEqual(service.applyCorrections(to: "，章伟，"), "，张伟，")

        // Segmentation keeps the longer name and the word `伟大` whole.
        XCTAssertEqual(service.applyCorrections(to: "我和章伟明开会"), "我和章伟明开会")
        XCTAssertEqual(service.applyCorrections(to: "老章伟大的地方"), "老章伟大的地方")
    }

    @MainActor
    func testSingleCharacterChineseCorrectionsKeepTheBoundaryRule() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        XCTAssertEqual(service.learnCorrections([CorrectionSuggestion(original: "在", replacement: "再")]).count, 1)

        XCTAssertEqual(service.applyCorrections(to: "我现在在家"), "我现在在家")
        XCTAssertEqual(service.applyCorrections(to: "在"), "再")
    }

    /// A Japanese dictation keeps kanji compounds whole also without kana. Without a language,
    /// or in Chinese, Han text without kana is read as Chinese, where `東京駅` segments as
    /// `東/京/駅`, so `東京` is replaced there.
    @MainActor
    func testJapaneseLanguageKeepsKanjiCompoundsWithoutKanaWhole() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "東京", replacement: "Tokyo")
        service.addEntry(type: .correction, original: "章伟", replacement: "张伟")

        XCTAssertEqual(service.applyCorrections(to: "東京駅", language: "ja"), "東京駅")
        XCTAssertEqual(service.applyCorrections(to: "東京駅", language: "ja-JP"), "東京駅")
        XCTAssertEqual(service.previewCorrections(to: "東京駅", language: "ja"), "東京駅")
        XCTAssertEqual(service.applyCorrections(to: "東京", language: "ja"), "Tokyo")

        // Chinese segmentation reads `東京都` as `東/京都`, also at the service's first
        // segmentation, so this compound stays whole in every language.
        XCTAssertEqual(service.applyCorrections(to: "東京都"), "東京都")
        XCTAssertEqual(service.applyCorrections(to: "東京都", language: "zh"), "東京都")
        XCTAssertEqual(service.applyCorrections(to: "東京都", language: "ja"), "東京都")

        XCTAssertEqual(service.applyCorrections(to: "東京駅", language: "zh"), "Tokyo駅")
        XCTAssertEqual(service.applyCorrections(to: "東京駅"), "Tokyo駅")
        XCTAssertEqual(service.applyCorrections(to: "今天找章伟确认一下需求", language: "zh"), "今天找张伟确认一下需求")
        XCTAssertEqual(service.applyCorrections(to: "今天找章伟确认一下需求", language: "zh-Hans"), "今天找张伟确认一下需求")
    }

    /// The final corrections read a translation by its target, which an LLM Translation
    /// workflow may hold as a language name.
    @MainActor
    func testTranslationWorkflowOutputLanguageIsALanguageCode() {
        func translation(into target: String) -> Workflow {
            Workflow(
                name: "Translate", template: .translation, trigger: .manual(),
                behavior: WorkflowBehavior(settings: ["targetLanguage": target])
            )
        }
        XCTAssertEqual(translation(into: "Japanese").outputLanguage, "ja")
        XCTAssertEqual(translation(into: "ja-JP").outputLanguage, "ja")
    }

    /// A transcript and its segments get the same spelling: kana in any of them keep the
    /// strict rule for all.
    @MainActor
    func testRelatedTextsShareOneKanaDecision() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "章伟", replacement: "张伟")

        XCTAssertEqual(
            service.applyCorrections(to: ["今天找章伟确认一下需求。こんにちは", "今天找章伟确认一下需求"]),
            ["今天找章伟确认一下需求。こんにちは", "今天找章伟确认一下需求"]
        )
        XCTAssertEqual(
            service.applyCorrections(to: ["今天找章伟确认一下需求。", "今天找章伟确认一下需求"]),
            ["今天找张伟确认一下需求。", "今天找张伟确认一下需求"]
        )
    }

    @MainActor
    func testPipelinePassesTheDictationLanguageToCorrections() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let previousPluginManager = PluginManager.shared
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        defer { PluginManager.shared = previousPluginManager }
        let defaultsName = "DictionaryServiceTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: defaultsName) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "東京", replacement: "Tokyo")
        let pipeline = PostProcessingPipeline(
            snippetService: SnippetService(),
            dictionaryService: service,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: PunctuationRulesLoader { _ in nil }),
            punctuationStrategyResolver: PunctuationStrategyResolver(
                profileStore: DictationPunctuationProfileStore(
                    defaults: UserDefaults(suiteName: defaultsName)!,
                    storageKey: defaultsName
                )
            )
        )

        let japanese = try await pipeline.process(
            text: "東京駅",
            context: PostProcessingContext(),
            dictationContext: DictationRuntimeContext(
                engineId: "whisper",
                modelId: "large-v3",
                configuredLanguage: nil,
                detectedLanguage: "ja"
            )
        )
        XCTAssertFalse(japanese.text.contains("Tokyo"), japanese.text)

        let unknown = try await pipeline.process(text: "東京駅", context: PostProcessingContext())
        XCTAssertTrue(unknown.text.contains("Tokyo駅"), unknown.text)

        // A Translation workflow into Japanese: the final pass reads its result as Japanese,
        // not as the spoken English.
        let english = DictationRuntimeContext(
            engineId: "whisper",
            modelId: "large-v3",
            configuredLanguage: nil,
            detectedLanguage: "en"
        )
        let translated = try await pipeline.process(
            text: "Tokyo Station",
            context: PostProcessingContext(),
            dictationContext: english,
            llmHandler: { _ in "東京駅" },
            llmOutputLanguage: "ja"
        )
        XCTAssertTrue(translated.text.contains("東京駅"), translated.text)

        let rewritten = try await pipeline.process(
            text: "Tokyo Station",
            context: PostProcessingContext(),
            dictationContext: english,
            llmHandler: { _ in "東京駅" }
        )
        XCTAssertTrue(rewritten.text.contains("Tokyo駅"), rewritten.text)
    }

    @MainActor
    func testAPITermHelpersDeleteSingleTermWithoutClearingOthers() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        try service.setAPITerms([" TypeWhisper ", "WhisperKit", "typewhisper"], replaceExisting: true)

        XCTAssertTrue(try service.deleteAPITerm("typewhisper"))
        XCTAssertEqual(service.enabledTerms(), ["WhisperKit"])
        XCTAssertFalse(try service.deleteAPITerm("Missing"))
    }

    @MainActor
    func testAPILiteralUnicodeCaseFoldingKeepsRegexPatternsSeparate() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = DictionaryService(appSupportDirectory: directory)
        try service.upsertAPICorrection(original: "Straße", replacement: "street", caseSensitive: false)
        let literalID = try XCTUnwrap(service.corrections.first).id
        try service.upsertAPICorrection(original: "Straße", replacement: "regex", caseSensitive: false, isRegex: true)
        try service.upsertAPICorrection(original: "STRASSE", replacement: "updated", caseSensitive: true)
        XCTAssertEqual(service.corrections.count, 2)
        XCTAssertEqual(service.corrections.first { !$0.isRegex }?.id, literalID)
        XCTAssertEqual(service.corrections.first { !$0.isRegex }?.replacement, "updated")
        XCTAssertTrue(try service.deleteAPICorrection(original: "straße"))
        XCTAssertEqual(service.corrections.count, 1)
        XCTAssertTrue(try XCTUnwrap(service.corrections.first).isRegex)
        XCTAssertFalse(try service.deleteAPICorrection(original: "STRASSE", isRegex: true))
        XCTAssertTrue(try service.deleteAPICorrection(original: "Straße", isRegex: true))
    }

    @MainActor
    func testAPICorrectionsFindDisabledEntriesWithoutChangingTermsOrOtherModes() throws {
        for isRegex in [false, true] {
            let directory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(directory) }
            let service = DictionaryService(appSupportDirectory: directory)
            service.addEntry(type: .term, original: "teh")
            try service.upsertAPICorrection(original: "teh", replacement: "the", caseSensitive: false, isRegex: isRegex)
            let entry = try XCTUnwrap(service.corrections.first)
            entry.usageCount = 7
            service.toggleEntry(entry)
            try service.upsertAPICorrection(original: "teh", replacement: "other mode", caseSensitive: false, isRegex: !isRegex)

            try service.upsertAPICorrection(original: "teh", replacement: "updated", caseSensitive: true, isRegex: isRegex)
            XCTAssertEqual(service.entries.count, 3)
            XCTAssertEqual(service.corrections.first { $0.isRegex == isRegex }?.id, entry.id)
            XCTAssertEqual(entry.usageCount, 7)
            XCTAssertEqual(entry.replacement, "updated")
            XCTAssertTrue(entry.isEnabled)

            service.toggleEntry(entry)
            XCTAssertTrue(try service.deleteAPICorrection(original: "teh", isRegex: isRegex))
            let reloaded = DictionaryService(appSupportDirectory: directory)
            XCTAssertEqual(reloaded.entries.count, 2)
            XCTAssertEqual(reloaded.terms.first?.original, "teh")
            XCTAssertEqual(reloaded.corrections.first?.replacement, "other mode")
        }
    }

    @MainActor
    func testAPICorrectionHelpersUpsertCaseInsensitiveAndPreserveUsageCount() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        try service.upsertAPICorrection(original: "teh", replacement: "the", caseSensitive: false)
        XCTAssertEqual(service.applyCorrections(to: "teh"), "the")
        XCTAssertEqual(service.corrections.first?.usageCount, 1)

        try service.upsertAPICorrection(original: "TEH", replacement: "The", caseSensitive: true)

        XCTAssertEqual(service.correctionsCount, 1)
        XCTAssertEqual(service.corrections.first?.original, "TEH")
        XCTAssertEqual(service.corrections.first?.replacement, "The")
        XCTAssertEqual(service.corrections.first?.caseSensitive, true)
        XCTAssertEqual(service.corrections.first?.source, .manual)
        XCTAssertEqual(service.corrections.first?.usageCount, 1)
        XCTAssertTrue(try service.deleteAPICorrection(original: "teh"))
        XCTAssertEqual(service.correctionsCount, 0)
        XCTAssertFalse(try service.deleteAPICorrection(original: "missing"))
    }

    @MainActor
    func testEnabledTermsAreNormalizedAndPromptRendererStaysBackwardCompatible() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: " Kubernetes ", ctcMinSimilarity: 0.65)
        service.addEntry(type: .term, original: "MLX")
        service.addEntry(type: .term, original: "mlx")
        service.addEntry(type: .term, original: "TypeWhisper")

        XCTAssertEqual(service.enabledTerms(), ["Kubernetes", "MLX", "TypeWhisper"])
        XCTAssertEqual(service.enabledTermHints(), [
            PluginDictionaryTermHint(text: "Kubernetes", ctcMinSimilarity: 0.65),
            PluginDictionaryTermHint(text: "MLX", ctcMinSimilarity: nil),
            PluginDictionaryTermHint(text: "TypeWhisper", ctcMinSimilarity: nil),
        ])
        XCTAssertEqual(
            service.getTermsForPrompt(providerId: nil),
            PluginDictionaryTerms.prompt(from: ["Kubernetes", "MLX", "TypeWhisper"])
        )
    }

    @MainActor
    func testAPITermEntriesPersistThresholdsAndPlainTermsPreserveExistingValues() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        try service.setAPITermEntries(
            [
                (term: " TypeWhisper ", ctcMinSimilarity: 0.65),
                (term: "Reson8", ctcMinSimilarity: nil),
            ],
            replaceExisting: true
        )

        XCTAssertEqual(service.enabledTermHints(), [
            PluginDictionaryTermHint(text: "Reson8", ctcMinSimilarity: nil),
            PluginDictionaryTermHint(text: "TypeWhisper", ctcMinSimilarity: 0.65),
        ])

        try service.setAPITerms(["typewhisper", "Caivex"], replaceExisting: false)

        XCTAssertEqual(service.enabledTermHints(), [
            PluginDictionaryTermHint(text: "Caivex", ctcMinSimilarity: nil),
            PluginDictionaryTermHint(text: "Reson8", ctcMinSimilarity: nil),
            PluginDictionaryTermHint(text: "typewhisper", ctcMinSimilarity: 0.65),
        ])

        try service.setAPITermEntries(
            [(term: "TypeWhisper", ctcMinSimilarity: nil)],
            replaceExisting: true
        )

        XCTAssertEqual(service.enabledTermHints(), [
            PluginDictionaryTermHint(text: "TypeWhisper", ctcMinSimilarity: nil),
        ])
    }

    @MainActor
    func testGetTermsForPromptUsesLoadedEngineBudget() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.setTerms(["Alpha", "BetaBeta", "Gamma", "alpha"], replaceExisting: true)

        let plugin = BudgetedDictionaryEnginePlugin()
        plugin.providerIdValue = "budgeted"
        plugin.budgetValue = DictionaryTermsBudget(maxTerms: 2, maxCharsPerTerm: 5)
        installPlugins([plugin], appSupportDirectory: appSupportDirectory)

        XCTAssertEqual(service.getTermsForPrompt(providerId: plugin.providerId), "Alpha, Gamma")
        XCTAssertEqual(service.getTermHints(providerId: plugin.providerId), [
            PluginDictionaryTermHint(text: "Alpha", ctcMinSimilarity: nil),
            PluginDictionaryTermHint(text: "Gamma", ctcMinSimilarity: nil),
        ])
    }

    /// Without a budget the host cuts the dictionary at 600 characters, about 40 terms here, while
    /// Parakeet's Vocabulary Boosting checks up to 256.
    @MainActor
    func testParakeetGetsAsManyTermsAsVocabularyBoostingChecks() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.setTerms((1...300).map { "Fachbegriff\($0)" }, replaceExisting: true)
        let plugin = ParakeetPlugin()
        plugin.restoresModelOnActivate = false
        installPlugins([plugin], appSupportDirectory: appSupportDirectory)

        XCTAssertEqual(service.getTermHints(providerId: plugin.providerId).count, 256)
    }

    @MainActor
    func testTermPromptAndHintsFollowDictionaryAndBudgetChanges() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.setTerms(["Alpha", "BetaBeta", "Gamma"], replaceExisting: true)

        let plugin = BudgetedDictionaryEnginePlugin()
        plugin.providerIdValue = "budgeted"
        plugin.budgetValue = DictionaryTermsBudget(maxTerms: 2)
        installPlugins([plugin], appSupportDirectory: appSupportDirectory)

        XCTAssertEqual(service.getTermsForPrompt(providerId: plugin.providerId), "Alpha, BetaBeta")
        XCTAssertEqual(service.getTermHints(providerId: plugin.providerId).map(\.text), ["Alpha", "BetaBeta"])

        plugin.budgetValue = DictionaryTermsBudget(maxCharsPerTerm: 5)
        XCTAssertEqual(service.getTermsForPrompt(providerId: plugin.providerId), "Alpha, Gamma")
        XCTAssertEqual(service.getTermHints(providerId: plugin.providerId).map(\.text), ["Alpha", "Gamma"])

        service.addEntry(type: .term, original: "Delta", ctcMinSimilarity: 0.7)
        XCTAssertEqual(service.getTermsForPrompt(providerId: plugin.providerId), "Alpha, Delta, Gamma")
        XCTAssertEqual(service.getTermsForPrompt(providerId: nil), "Alpha, BetaBeta, Delta, Gamma")
        XCTAssertEqual(service.getTermHints(providerId: plugin.providerId), [
            PluginDictionaryTermHint(text: "Alpha", ctcMinSimilarity: nil),
            PluginDictionaryTermHint(text: "Delta", ctcMinSimilarity: 0.7),
            PluginDictionaryTermHint(text: "Gamma", ctcMinSimilarity: nil),
        ])

        let delta = try XCTUnwrap(service.terms.first { $0.original == "Delta" })
        XCTAssertTrue(service.setCtcMinSimilarity(0.9, forTermEntryIDs: [delta.id]))
        XCTAssertEqual(
            service.getTermHints(providerId: nil).first { $0.text == "Delta" },
            PluginDictionaryTermHint(text: "Delta", ctcMinSimilarity: 0.9)
        )

        service.setEntryEnabled(delta, enabled: false)
        XCTAssertEqual(service.enabledTerms(), ["Alpha", "BetaBeta", "Gamma"])
        XCTAssertEqual(service.getTermsForPrompt(providerId: nil), "Alpha, BetaBeta, Gamma")
        XCTAssertEqual(service.getTermHints(providerId: plugin.providerId).map(\.text), ["Alpha", "Gamma"])
    }

    @MainActor
    func testGetTermsForPromptFallsBackToLegacyBudgetForUnknownOrUnbudgetedEngines() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.setTerms(makeLongTerms(count: 40, length: 24), replaceExisting: true)

        let plugin = LegacyDictionaryEnginePlugin()
        plugin.providerIdValue = "legacy"
        installPlugins([plugin], appSupportDirectory: appSupportDirectory)

        let expectedFallback = PluginDictionaryTerms.prompt(from: service.enabledTerms())
        XCTAssertEqual(service.getTermsForPrompt(providerId: nil), expectedFallback)
        XCTAssertEqual(service.getTermsForPrompt(providerId: plugin.providerId), expectedFallback)
        XCTAssertEqual(service.getTermsForPrompt(providerId: "missing"), expectedFallback)
        XCTAssertLessThanOrEqual(expectedFallback?.count ?? 0, 600)
    }

    @MainActor
    func testGetTermsForPromptReturnsNilForUnsupportedEngines() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.setTerms(["Alpha", "Beta"], replaceExisting: true)

        let plugin = UnsupportedDictionaryEnginePlugin()
        installPlugins([plugin], appSupportDirectory: appSupportDirectory)

        XCTAssertNil(service.getTermsForPrompt(providerId: plugin.providerId))
    }

    @MainActor
    func testGetTermsForPromptReturnsNilUntilPluginSettingEnablesTerms() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.setTerms(["Alpha", "Beta"], replaceExisting: true)

        let plugin = UnsupportedDictionaryEnginePlugin()
        plugin.supportValue = .requiresPluginSetting
        installPlugins([plugin], appSupportDirectory: appSupportDirectory)

        XCTAssertNil(service.getTermsForPrompt(providerId: plugin.providerId))

        plugin.supportValue = .supported
        XCTAssertEqual(service.getTermsForPrompt(providerId: plugin.providerId), "Alpha, Beta")
    }

    @MainActor
    func testGetTermsForPromptAllowsBudgetsAboveLegacy600Characters() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.setTerms(makeLongTerms(count: 40, length: 24), replaceExisting: true)

        let plugin = BudgetedDictionaryEnginePlugin()
        plugin.providerIdValue = "budgeted"
        plugin.budgetValue = DictionaryTermsBudget(maxTotalChars: 2_000)
        installPlugins([plugin], appSupportDirectory: appSupportDirectory)

        let prompt = try XCTUnwrap(service.getTermsForPrompt(providerId: plugin.providerId))
        XCTAssertGreaterThan(prompt.count, 600)
    }

    @MainActor
    func testGetTermsForPromptAppliesWordAndCharacterFilters() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.setTerms(
            ["Alpha", "one two three", "123456789012345678901", "Beta Beta", "Gamma"],
            replaceExisting: true
        )

        let plugin = BudgetedDictionaryEnginePlugin()
        plugin.providerIdValue = "budgeted"
        plugin.budgetValue = DictionaryTermsBudget(maxCharsPerTerm: 20, maxWordsPerTerm: 2)
        installPlugins([plugin], appSupportDirectory: appSupportDirectory)

        XCTAssertEqual(service.getTermsForPrompt(providerId: plugin.providerId), "Alpha, Beta Beta, Gamma")
    }

    @MainActor
    func testDictionaryEntryRowsSnapshotLargeFilteredListsWithStableIDs() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        let terms = (1...120).map {
            (
                type: DictionaryEntryType.term,
                original: String(format: "Term-%03d", $0),
                replacement: nil as String?,
                caseSensitive: true,
                ctcMinSimilarity: nil as Float?
            )
        }
        let corrections = (1...120).map {
            (
                type: DictionaryEntryType.correction,
                original: String(format: "Wrong-%03d", $0),
                replacement: String(format: "Correct-%03d", $0) as String?,
                caseSensitive: false,
                ctcMinSimilarity: nil as Float?
            )
        }
        service.addEntries(terms + corrections + [
            (
                type: DictionaryEntryType.correction,
                original: "empty-replacement",
                replacement: "" as String?,
                caseSensitive: true,
                ctcMinSimilarity: nil as Float?
            )
        ])

        let viewModel = DictionaryViewModel(dictionaryService: service)
        viewModel.filterTab = .corrections
        let correctionRows = viewModel.filteredEntryRows
        let correctionListRowIDs = viewModel.filteredListRows.map(\.id)

        XCTAssertEqual(correctionRows.count, 121)
        XCTAssertEqual(correctionListRowIDs.count, 121)
        XCTAssertTrue(correctionRows.allSatisfy { $0.type == .correction })
        XCTAssertEqual(correctionRows.first { $0.original == "empty-replacement" }?.replacementDisplayText, "\"\"")

        let correctionIDs = correctionRows.map(\.id)
        let searchedOriginalID = try XCTUnwrap(
            correctionRows.first { $0.original == "Wrong-042" }?.id
        )
        viewModel.searchQuery = "WRONG-042"
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.id), [searchedOriginalID])

        viewModel.searchQuery = "correct-042"
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.id), [searchedOriginalID])

        viewModel.searchQuery = ""
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.id), correctionIDs)
        XCTAssertEqual(viewModel.filteredListRows.map(\.id), correctionListRowIDs)

        viewModel.filterTab = .all
        let allCorrectionIDs = viewModel.filteredEntryRows
            .filter { $0.type == .correction }
            .map(\.id)
        XCTAssertEqual(allCorrectionIDs, correctionIDs)

        service.learnCorrection(original: "autolearned", replacement: "auto learned")
        let autoLearnedViewModel = DictionaryViewModel(dictionaryService: service)
        autoLearnedViewModel.filterTab = .autoLearned
        let autoLearnedRows = autoLearnedViewModel.filteredEntryRows
        XCTAssertEqual(autoLearnedRows.map(\.original), ["autolearned"])
        XCTAssertTrue(autoLearnedRows.allSatisfy { $0.source == .autoLearned })
    }

    @MainActor
    func testDictionaryCorrectionGroupsUseExactNonEmptyReplacementAndPreserveAliasState() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(
            type: .correction,
            original: "type wisper",
            replacement: "TypeWhisper",
            caseSensitive: true
        )
        service.addEntry(
            type: .correction,
            original: "type whisper",
            replacement: "TypeWhisper"
        )
        service.addEntry(
            type: .correction,
            original: "typewhisper lower",
            replacement: "typewhisper"
        )
        service.addEntry(
            type: .correction,
            original: "remove filler",
            replacement: ""
        )

        let disabledAlias = try XCTUnwrap(service.entries.first { $0.original == "type whisper" })
        service.setEntryEnabled(disabledAlias, enabled: false)

        let viewModel = DictionaryViewModel(dictionaryService: service)
        viewModel.filterTab = .corrections

        let listRows = viewModel.filteredListRows
        let groups = listRows.compactMap { listRow -> DictionaryCorrectionGroupRow? in
            guard case .correctionGroup(let group) = listRow else { return nil }
            return group
        }
        let standaloneRows = listRows.compactMap { listRow -> DictionaryEntryRow? in
            guard case .entry(let row) = listRow else { return nil }
            return row
        }

        XCTAssertEqual(groups.map(\.replacement), ["TypeWhisper", "typewhisper"])
        XCTAssertNotEqual(groups[0].id, groups[1].id)
        XCTAssertEqual(groups[0].aliases.map(\.original), ["type whisper", "type wisper"])
        XCTAssertEqual(groups[0].aliases.map(\.isEnabled), [false, true])
        XCTAssertEqual(groups[0].aliases.map(\.caseSensitive), [false, true])
        XCTAssertEqual(groups[1].aliases.map(\.original), ["typewhisper lower"])
        XCTAssertEqual(standaloneRows.map(\.original), ["remove filler"])
        XCTAssertEqual(standaloneRows.first?.replacementDisplayText, "\"\"")
    }

    @MainActor
    func testDictionaryCorrectionGroupSearchReturnsWholeGroupAndComposesWithFilters() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "TypeWhisper")
        service.addEntry(type: .correction, original: "type wisper", replacement: "TypeWhisper")
        service.addEntry(type: .correction, original: "type whisper", replacement: "TypeWhisper")
        service.learnCorrection(original: "taipwhisper", replacement: "TypeWhisper")

        let viewModel = DictionaryViewModel(dictionaryService: service)
        viewModel.filterTab = .all
        viewModel.searchQuery = "typewhisper"
        XCTAssertEqual(viewModel.filteredListRows.count, 2)
        XCTAssertTrue(viewModel.filteredListRows.contains {
            if case .entry(let row) = $0 { return row.type == .term }
            return false
        })

        viewModel.filterTab = .corrections

        viewModel.searchQuery = "TYPE WISPER"
        guard case .correctionGroup(let aliasMatchGroup) = try XCTUnwrap(viewModel.filteredListRows.first) else {
            return XCTFail("Expected a correction group for an alias match")
        }
        XCTAssertEqual(aliasMatchGroup.aliases.count, 3)

        viewModel.searchQuery = "typewhisper"
        guard case .correctionGroup(let replacementMatchGroup) = try XCTUnwrap(viewModel.filteredListRows.first) else {
            return XCTFail("Expected a correction group for a replacement match")
        }
        XCTAssertEqual(replacementMatchGroup.aliases.count, 3)

        viewModel.filterTab = .autoLearned
        guard case .correctionGroup(let autoLearnedGroup) = try XCTUnwrap(viewModel.filteredListRows.first) else {
            return XCTFail("Expected an auto-learned correction group")
        }
        XCTAssertEqual(autoLearnedGroup.aliases.map(\.original), ["taipwhisper"])
        XCTAssertTrue(autoLearnedGroup.aliases.allSatisfy { $0.source == .autoLearned })

        viewModel.filterTab = .terms
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["TypeWhisper"])
        XCTAssertTrue(viewModel.filteredListRows.allSatisfy {
            if case .entry = $0 { return true }
            return false
        })
    }

    @MainActor
    func testAddingCorrectionAliasCreatesFlatEntryWithLockedReplacement() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "type wisper", replacement: "TypeWhisper")
        let viewModel = DictionaryViewModel(dictionaryService: service)

        viewModel.startCreatingCorrectionAlias(replacement: "TypeWhisper")
        XCTAssertTrue(viewModel.isCreatingNew)
        XCTAssertTrue(viewModel.isEditing)
        XCTAssertEqual(viewModel.editType, .correction)
        XCTAssertEqual(viewModel.lockedCorrectionReplacement, "TypeWhisper")

        viewModel.editOriginal = "type whisper"
        viewModel.editReplacement = "Changed outside the group"
        viewModel.editCaseSensitive = true
        viewModel.saveEditing()

        let addedAlias = try XCTUnwrap(service.entries.first { $0.original == "type whisper" })
        XCTAssertEqual(addedAlias.replacement, "TypeWhisper")
        XCTAssertTrue(addedAlias.caseSensitive)
        XCTAssertEqual(addedAlias.source, .manual)
        XCTAssertNil(viewModel.lockedCorrectionReplacement)

        let reloadedViewModel = DictionaryViewModel(dictionaryService: service)
        reloadedViewModel.filterTab = .corrections
        guard case .correctionGroup(let group) = try XCTUnwrap(reloadedViewModel.filteredListRows.first) else {
            return XCTFail("Expected the added alias to remain a flat entry in one derived group")
        }
        XCTAssertEqual(group.aliases.map(\.original), ["type whisper", "type wisper"])
        XCTAssertEqual(service.entries.filter { $0.type == .correction }.count, 2)
    }

    @MainActor
    func testCorrectionGroupAliasActionsChangeOnlySelectedFlatEntry() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "type wisper", replacement: "TypeWhisper")
        service.addEntry(type: .correction, original: "type whisper", replacement: "TypeWhisper")
        let viewModel = DictionaryViewModel(dictionaryService: service)
        viewModel.filterTab = .corrections

        guard case .correctionGroup(let group) = try XCTUnwrap(viewModel.filteredListRows.first) else {
            return XCTFail("Expected a correction group")
        }
        let selectedAlias = try XCTUnwrap(group.aliases.first { $0.original == "type wisper" })
        let untouchedAlias = try XCTUnwrap(group.aliases.first { $0.original == "type whisper" })

        viewModel.setEntryEnabled(id: selectedAlias.id, enabled: false)
        XCTAssertFalse(try XCTUnwrap(service.entries.first { $0.id == selectedAlias.id }).isEnabled)
        XCTAssertTrue(try XCTUnwrap(service.entries.first { $0.id == untouchedAlias.id }).isEnabled)

        viewModel.startEditingEntry(id: selectedAlias.id)
        viewModel.editOriginal = "typewhispr"
        viewModel.saveEditing()
        XCTAssertEqual(service.entries.first { $0.id == selectedAlias.id }?.original, "typewhispr")
        XCTAssertEqual(service.entries.first { $0.id == untouchedAlias.id }?.original, "type whisper")

        let refreshedViewModel = DictionaryViewModel(dictionaryService: service)
        refreshedViewModel.deleteEntry(id: selectedAlias.id)
        XCTAssertFalse(service.entries.contains { $0.id == selectedAlias.id })
        XCTAssertTrue(service.entries.contains { $0.id == untouchedAlias.id })
    }

    @MainActor
    func testDictionarySearchMatchesOriginalAndReplacementAndComposesWithFilters() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "TypeWhisper")
        service.addEntry(type: .term, original: "Podcast")
        service.addEntry(type: .correction, original: "teh", replacement: "the")
        service.learnCorrection(original: "langauge", replacement: "language")

        let entriesBeforeSearch = service.entries.map {
            ($0.id, $0.type, $0.original, $0.replacement, $0.source)
        }
        let viewModel = DictionaryViewModel(dictionaryService: service)

        viewModel.searchQuery = "TYPEWHISPER"
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["TypeWhisper"])

        viewModel.filterTab = .corrections
        viewModel.searchQuery = "THE"
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["teh"])

        viewModel.filterTab = .autoLearned
        XCTAssertTrue(viewModel.filteredEntryRows.isEmpty)
        viewModel.searchQuery = "LANGUAGE"
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["langauge"])

        viewModel.filterTab = .terms
        XCTAssertTrue(viewModel.filteredEntryRows.isEmpty)
        viewModel.searchQuery = "   "
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["Podcast", "TypeWhisper"])
        XCTAssertFalse(viewModel.hasActiveSearch)

        viewModel.searchQuery = "podcast"
        XCTAssertTrue(viewModel.hasActiveSearch)
        viewModel.filterTab = .termPacks
        XCTAssertEqual(viewModel.searchQuery, "podcast")
        XCTAssertTrue(viewModel.filteredEntryRows.isEmpty)

        viewModel.filterTab = .all
        viewModel.searchQuery = ""
        XCTAssertEqual(viewModel.filteredEntryRows.count, entriesBeforeSearch.count)
        XCTAssertEqual(service.entries.map(\.id), entriesBeforeSearch.map { $0.0 })
        XCTAssertEqual(service.entries.map(\.type), entriesBeforeSearch.map { $0.1 })
        XCTAssertEqual(service.entries.map(\.original), entriesBeforeSearch.map { $0.2 })
        XCTAssertEqual(service.entries.map(\.replacement), entriesBeforeSearch.map { $0.3 })
        XCTAssertEqual(service.entries.map(\.source), entriesBeforeSearch.map { $0.4 })
    }

    @MainActor
    func testDictionaryListRowsRebuildOnlyWhenEntriesFilterOrSearchChange() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "Kubernetes")
        service.addEntry(type: .correction, original: "teh", replacement: "the")
        let viewModel = DictionaryViewModel(dictionaryService: service)
        let term = try XCTUnwrap(service.entries.first { $0.original == "Kubernetes" })
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["teh", "Kubernetes"])
        XCTAssertTrue(viewModel.filteredEntryRows.allSatisfy(\.isEnabled))

        // The service saves and reloads now; the view model receives the reloaded
        // entries on the next main-queue turn.
        let entriesDelivered = expectation(description: "Reloaded entries reach the view model")
        let subscription = viewModel.$entries.dropFirst().sink { _ in entriesDelivered.fulfill() }
        defer { subscription.cancel() }
        service.setEntryEnabled(term, enabled: false)

        // Typing in the editor sheet and searching reuse the built rows.
        viewModel.startCreating(type: .correction)
        viewModel.editOriginal = "k"
        viewModel.editReplacement = "K"
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.isEnabled), [true, true])
        viewModel.searchQuery = "KUBE"
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["Kubernetes"])
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.isEnabled), [true])

        // The reloaded entries rebuild the rows with the edited value; the search still applies.
        wait(for: [entriesDelivered], timeout: 2)
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["Kubernetes"])
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.isEnabled), [false])

        viewModel.filterTab = .corrections
        XCTAssertTrue(viewModel.filteredEntryRows.isEmpty)
        viewModel.searchQuery = ""
        XCTAssertEqual(viewModel.filteredEntryRows.map(\.original), ["teh"])
    }

    @MainActor
    func testDictionaryEntryIDActionsEditSetEnabledToggleAndDeleteMatchingEntry() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .correction, original: "teh", replacement: "the", caseSensitive: true)
        let viewModel = DictionaryViewModel(dictionaryService: service)
        let row = try XCTUnwrap(viewModel.filteredEntryRows.first)

        viewModel.setEntryEnabled(id: row.id, enabled: false)
        XCTAssertFalse(try XCTUnwrap(service.entries.first { $0.id == row.id }).isEnabled)
        viewModel.setEntryEnabled(id: row.id, enabled: false)
        XCTAssertFalse(try XCTUnwrap(service.entries.first { $0.id == row.id }).isEnabled)
        viewModel.setEntryEnabled(id: row.id, enabled: true)
        XCTAssertTrue(try XCTUnwrap(service.entries.first { $0.id == row.id }).isEnabled)
        viewModel.toggleEntry(id: row.id)
        XCTAssertFalse(try XCTUnwrap(service.entries.first { $0.id == row.id }).isEnabled)

        viewModel.startEditingEntry(id: row.id)
        XCTAssertTrue(viewModel.isEditing)
        XCTAssertFalse(viewModel.isCreatingNew)
        XCTAssertEqual(viewModel.editType, .correction)
        XCTAssertEqual(viewModel.editOriginal, "teh")
        XCTAssertEqual(viewModel.editReplacement, "the")
        XCTAssertTrue(viewModel.editCaseSensitive)

        viewModel.deleteEntry(id: row.id)
        XCTAssertFalse(service.entries.contains { $0.id == row.id })
    }

    @MainActor
    func testTermPackActivationPreservesManualEntriesAndDeactivationRemovesOnlyPackEntries() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "Rust")

        let viewModel = DictionaryViewModel(dictionaryService: service)
        let pack = TermPack(
            id: "community-rust",
            name: "Rust Terms",
            description: "Rust ecosystem terms",
            icon: "shippingbox",
            terms: ["Rust", "Tokio"],
            corrections: [],
            version: "1.0.0",
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )

        viewModel.activatePack(pack)

        XCTAssertEqual(service.entries.filter { $0.type == .term }.map(\.original).sorted(), ["Rust", "Tokio"])
        XCTAssertEqual(service.entries.first(where: { $0.original == "Rust" })?.caseSensitive, false)
        XCTAssertEqual(viewModel.activatedPackStates[pack.id]?.installedTerms, ["Tokio"])

        viewModel.deactivatePack(pack)

        XCTAssertEqual(service.entries.filter { $0.type == .term }.map(\.original), ["Rust"])
        XCTAssertFalse(viewModel.isPackActivated(pack))
    }

    @MainActor
    func testTermPackUpdateReplacesPreviousSnapshotEntries() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        let viewModel = DictionaryViewModel(dictionaryService: service)

        let v1 = TermPack(
            id: "community-rust",
            name: "Rust Terms",
            description: "Rust ecosystem terms",
            icon: "shippingbox",
            terms: ["Tokio"],
            corrections: [],
            version: "1.0.0",
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )
        let v2 = TermPack(
            id: "community-rust",
            name: "Rust Terms",
            description: "Rust ecosystem terms",
            icon: "shippingbox",
            terms: ["Cargo"],
            corrections: [],
            version: "1.1.0",
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )

        viewModel.activatePack(v1)
        viewModel.updatePack(v2)

        XCTAssertEqual(service.entries.filter { $0.type == .term }.map(\.original), ["Cargo"])
        XCTAssertEqual(viewModel.activatedPackStates[v2.id]?.installedTerms, ["Cargo"])
        XCTAssertEqual(viewModel.activatedPackStates[v2.id]?.installedVersion, "1.1.0")
    }

    @MainActor
    func testTermPackTermsStartAtPreciseBoostingWithoutChangingManualTerms() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "DictionaryPackPrecise-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "Rust")
        let viewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)

        viewModel.activatePack(makeTermPack(id: "community-rust", terms: ["Rust", "Tokio"]))

        XCTAssertNil(try XCTUnwrap(service.entries.first { $0.original == "Rust" }).ctcMinSimilarity)
        XCTAssertEqual(
            try XCTUnwrap(service.entries.first { $0.original == "Tokio" }).ctcMinSimilarity,
            Float(DictionaryViewModel.preciseCtcMinSimilarity)
        )
        XCTAssertEqual(
            viewModel.termBoostingLabel(for: service.entries.first { $0.original == "Tokio" }?.ctcMinSimilarity),
            DictionaryViewModel.TermBoostingMode.precise.displayName
        )
    }

    @MainActor
    func testTermPackCorrectionsDoNotClaimOrDeleteMatchingPersonalRegex() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let suiteName = "DictionaryPackRegex-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = DictionaryService(appSupportDirectory: directory)
        service.addEntry(type: .correction, original: "swift ui", replacement: "SwiftUI", caseSensitive: true, isRegex: true)
        let regex = try XCTUnwrap(service.corrections.first)
        let regexID = regex.id
        regex.usageCount = 5
        let viewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        let pack = makeTermPack(id: "regex-overlap", terms: [], corrections: [TermPackCorrection(original: "swift ui", replacement: "SwiftUI")])
        viewModel.activatePack(pack)
        XCTAssertEqual(service.corrections.count, 2)
        XCTAssertEqual(service.corrections.filter { !$0.isRegex }.count, 1)
        let updated = makeTermPack(id: pack.id, terms: [], corrections: [TermPackCorrection(
            original: "SWIFT UI", replacement: "SwiftUI", caseSensitive: false)], version: "1.1.0")
        viewModel.updatePack(updated)
        XCTAssertEqual(regex.original, "swift ui")
        XCTAssertTrue(regex.caseSensitive)
        viewModel.deactivatePack(updated)
        XCTAssertEqual(service.corrections.map(\.id), [regexID])
        XCTAssertTrue(try XCTUnwrap(service.corrections.first).isRegex)
        XCTAssertEqual(service.corrections.first?.usageCount, 5)
    }

    @MainActor
    func testTermPackEntryOverridesSurviveTogglesAndUpdates() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "DictionaryPackOverrides-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        let viewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        let apple = makeTermPack(
            id: "apple",
            terms: ["Combine", "Express", "Core Data"],
            corrections: [TermPackCorrection(original: "swift ui", replacement: "SwiftUI")]
        )
        let devOps = makeTermPack(id: "devops", terms: ["Ansible"])

        viewModel.activatePack(apple)
        viewModel.activatePack(devOps)

        func entry(_ original: String) -> DictionaryEntry? {
            service.entries.first { $0.original == original }
        }
        let combine = try XCTUnwrap(entry("Combine"))
        let combineID = combine.id
        service.updateEntry(combine, original: "Combine", replacement: nil, caseSensitive: true, ctcMinSimilarity: 0.95)
        service.setEntryEnabled(try XCTUnwrap(entry("Express")), enabled: false)
        let coreData = try XCTUnwrap(entry("Core Data"))
        service.updateEntry(coreData, original: "Core Data", replacement: nil, caseSensitive: true, ctcMinSimilarity: nil)
        service.setEntryEnabled(try XCTUnwrap(entry("swift ui")), enabled: false)
        let ansible = try XCTUnwrap(entry("Ansible"))
        service.setEntryEnabled(ansible, enabled: false)

        // Toggling another pack leaves the entries untouched.
        viewModel.togglePack(devOps)
        viewModel.togglePack(devOps)
        XCTAssertEqual(entry("Combine")?.id, combineID)
        XCTAssertEqual(entry("Combine")?.ctcMinSimilarity, 0.95)
        XCTAssertEqual(entry("Express")?.isEnabled, false)
        XCTAssertEqual(entry("Ansible")?.isEnabled, false)

        // Toggling the pack itself restores its overrides.
        viewModel.deactivatePack(apple)
        XCTAssertNil(entry("Combine"))
        viewModel.activatePack(apple)
        XCTAssertEqual(entry("Combine")?.ctcMinSimilarity, 0.95)
        XCTAssertEqual(entry("Express")?.isEnabled, false)
        XCTAssertEqual(entry("Express")?.ctcMinSimilarity, Float(DictionaryViewModel.preciseCtcMinSimilarity))
        XCTAssertEqual(entry("Core Data")?.isEnabled, true)
        XCTAssertNil(try XCTUnwrap(entry("Core Data")).ctcMinSimilarity)
        XCTAssertEqual(entry("swift ui")?.isEnabled, false)

        // An update keeps overrides of remaining terms, applies changed spelling and case
        // sensitivity, adds new terms at the pack default and forgets terms the pack dropped.
        let updatedApple = makeTermPack(
            id: "apple",
            terms: ["COMBINE", "Core Data", "SwiftData"],
            corrections: [TermPackCorrection(original: "Swift UI", replacement: "SwiftUI", caseSensitive: false)],
            version: "1.1.0"
        )
        let combineBeforeUpdateID = try XCTUnwrap(entry("Combine")).id
        let correctionBeforeUpdateID = try XCTUnwrap(entry("swift ui")).id
        viewModel.updatePack(updatedApple)
        XCTAssertEqual(entry("COMBINE")?.id, combineBeforeUpdateID)
        XCTAssertEqual(entry("COMBINE")?.ctcMinSimilarity, 0.95)
        XCTAssertNil(entry("Express"))
        XCTAssertEqual(entry("SwiftData")?.ctcMinSimilarity, Float(DictionaryViewModel.preciseCtcMinSimilarity))
        let updatedCorrection = try XCTUnwrap(entry("Swift UI"))
        XCTAssertEqual(updatedCorrection.id, correctionBeforeUpdateID)
        XCTAssertEqual(updatedCorrection.caseSensitive, false)
        XCTAssertEqual(updatedCorrection.isEnabled, false)

        // Overrides of a deactivated pack survive a relaunch.
        viewModel.deactivatePack(updatedApple)
        let relaunchedViewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        relaunchedViewModel.activatePack(updatedApple)
        XCTAssertEqual(entry("COMBINE")?.ctcMinSimilarity, 0.95)
        XCTAssertEqual(entry("Swift UI")?.isEnabled, false)

        // Resetting all packs forgets the overrides.
        relaunchedViewModel.requestReset(.deactivateAllTermPacks)
        relaunchedViewModel.confirmReset()
        relaunchedViewModel.activatePack(updatedApple)
        XCTAssertEqual(entry("COMBINE")?.ctcMinSimilarity, Float(DictionaryViewModel.preciseCtcMinSimilarity))
        XCTAssertEqual(entry("Swift UI")?.isEnabled, true)
    }

    @MainActor
    func testExistingAutoPackTermsMigrateToPreciseOnce() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "DictionaryPackMigration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntries([
            (type: .term, original: "Tokio", replacement: nil, caseSensitive: true),
            (type: .term, original: "Manual", replacement: nil, caseSensitive: false),
        ])
        let legacyState = ActivatedTermPackState(
            packID: "community-rust",
            source: "community",
            installedVersion: "1.0.0",
            installedTerms: ["Tokio"],
            installedCorrections: [],
            requiresCommercialLicense: nil
        )
        defaults.set(try JSONEncoder().encode([legacyState]), forKey: UserDefaultsKeys.activatedTermPackStates)

        _ = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        let precise = Float(DictionaryViewModel.preciseCtcMinSimilarity)
        XCTAssertEqual(service.entries.first { $0.original == "Tokio" }?.ctcMinSimilarity, precise)
        XCTAssertNil(try XCTUnwrap(service.entries.first { $0.original == "Manual" }).ctcMinSimilarity)

        // A later choice of Auto is respected.
        let tokio = try XCTUnwrap(service.entries.first { $0.original == "Tokio" })
        service.updateEntry(tokio, original: "Tokio", replacement: nil, caseSensitive: true, ctcMinSimilarity: nil)
        _ = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        XCTAssertNil(try XCTUnwrap(service.entries.first { $0.original == "Tokio" }).ctcMinSimilarity)
    }

    private func makeTermPack(
        id: String,
        terms: [String],
        corrections: [TermPackCorrection] = [],
        version: String = "1.0.0"
    ) -> TermPack {
        TermPack(
            id: id,
            name: id,
            description: "Test pack",
            icon: "shippingbox",
            terms: terms,
            corrections: corrections,
            version: version,
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )
    }

    @MainActor
    func testClearAutoLearnedResetRequiresConfirmationAndPreservesOtherEntries() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "ManualTerm")
        service.addEntry(type: .correction, original: "teh", replacement: "the")
        service.learnCorrection(original: "recieve", replacement: "receive")
        let viewModel = DictionaryViewModel(dictionaryService: service)

        let summary = viewModel.resetRequest(for: .clearAutoLearnedCorrections)
        XCTAssertEqual(summary.entryCount, 1)
        XCTAssertEqual(summary.autoLearnedCorrectionCount, 1)
        XCTAssertTrue(summary.canPerform)

        let originalIDs = service.entries.map(\.id)
        viewModel.requestReset(.clearAutoLearnedCorrections)
        XCTAssertNotNil(viewModel.pendingResetRequest)
        XCTAssertEqual(service.entries.map(\.id), originalIDs)

        viewModel.cancelReset()
        XCTAssertNil(viewModel.pendingResetRequest)
        XCTAssertEqual(service.entries.map(\.id), originalIDs)

        viewModel.requestReset(.clearAutoLearnedCorrections)
        viewModel.confirmReset()

        XCTAssertEqual(Set(service.entries.map(\.original)), ["ManualTerm", "teh"])
        XCTAssertFalse(service.entries.contains { $0.source == .autoLearned })
        XCTAssertNil(viewModel.pendingResetRequest)
        XCTAssertFalse(viewModel.resetRequest(for: .clearAutoLearnedCorrections).canPerform)
    }

    @MainActor
    func testResetCustomDictionaryPreservesActivePackEntriesSnapshotsAndExport() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "DictionaryResetCustom-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "ManualTerm")
        service.addEntry(type: .correction, original: "teh", replacement: "the")
        service.learnCorrection(original: "recieve", replacement: "receive")
        let viewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        let pack = TermPack(
            id: "reset-pack",
            name: "Reset Pack",
            description: "Reset test pack",
            icon: "shippingbox",
            terms: ["PackTerm"],
            corrections: [TermPackCorrection(original: "pakc", replacement: "pack")],
            version: "1.0.0",
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )
        viewModel.activatePack(pack)

        let summary = viewModel.resetRequest(for: .resetCustomDictionary)
        XCTAssertEqual(summary.termCount, 1)
        XCTAssertEqual(summary.manualCorrectionCount, 1)
        XCTAssertEqual(summary.autoLearnedCorrectionCount, 1)
        XCTAssertEqual(summary.activePackCount, 1)

        viewModel.requestReset(.resetCustomDictionary)
        viewModel.confirmReset()

        XCTAssertEqual(Set(service.entries.map(\.original)), ["PackTerm", "pakc"])
        XCTAssertNotNil(viewModel.activatedPackStates[pack.id])

        let persistedStatesData = try XCTUnwrap(
            defaults.data(forKey: UserDefaultsKeys.activatedTermPackStates)
        )
        let persistedStates = try JSONDecoder().decode([ActivatedTermPackState].self, from: persistedStatesData)
        XCTAssertEqual(persistedStates.map(\.packID), [pack.id])

        let exported = DictionaryExporter.exportJSON(service.entries)
        XCTAssertTrue(exported.contains("PackTerm"))
        XCTAssertTrue(exported.contains("pakc"))
        XCTAssertFalse(exported.contains("ManualTerm"))
        XCTAssertFalse(exported.contains("recieve"))

        let reloadedViewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        XCTAssertNotNil(reloadedViewModel.activatedPackStates[pack.id])
    }

    @MainActor
    func testDeactivateAllPacksRemovesOnlyTrackedEntriesAndPersistsEmptySnapshots() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "DictionaryDeactivatePacks-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        service.addEntry(type: .term, original: "ManualTerm")
        service.addEntry(type: .correction, original: "teh", replacement: "the")
        service.learnCorrection(original: "recieve", replacement: "receive")
        let viewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)
        let firstPack = TermPack(
            id: "first-reset-pack",
            name: "First Reset Pack",
            description: "First reset test pack",
            icon: "shippingbox",
            terms: ["ManualTerm", "FirstPackTerm"],
            corrections: [TermPackCorrection(original: "frist", replacement: "first")],
            version: "1.0.0",
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )
        let secondPack = TermPack(
            id: "second-reset-pack",
            name: "Second Reset Pack",
            description: "Second reset test pack",
            icon: "shippingbox",
            terms: ["SecondPackTerm"],
            corrections: [],
            version: "1.0.0",
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )
        viewModel.activatePack(firstPack)
        viewModel.activatePack(secondPack)

        let summary = viewModel.resetRequest(for: .deactivateAllTermPacks)
        XCTAssertEqual(summary.activePackCount, 2)
        XCTAssertEqual(summary.termCount, 2)
        XCTAssertEqual(summary.correctionCount, 1)

        viewModel.requestReset(.deactivateAllTermPacks)
        viewModel.confirmReset()

        XCTAssertEqual(Set(service.entries.map(\.original)), ["ManualTerm", "teh", "recieve"])
        XCTAssertTrue(viewModel.activatedPackStates.isEmpty)
        let persistedStatesData = try XCTUnwrap(
            defaults.data(forKey: UserDefaultsKeys.activatedTermPackStates)
        )
        XCTAssertTrue(try JSONDecoder().decode([ActivatedTermPackState].self, from: persistedStatesData).isEmpty)
        XCTAssertFalse(viewModel.resetRequest(for: .deactivateAllTermPacks).canPerform)
        XCTAssertTrue(DictionaryExporter.exportJSON(service.entries).contains("recieve"))
    }

    @MainActor
    func testResetActionsAreDisabledForEmptyCategoriesIncludingPackWithNoInstalledEntries() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        let viewModel = DictionaryViewModel(dictionaryService: service)

        XCTAssertFalse(viewModel.resetRequest(for: .clearAutoLearnedCorrections).canPerform)
        XCTAssertFalse(viewModel.resetRequest(for: .resetCustomDictionary).canPerform)
        XCTAssertFalse(viewModel.resetRequest(for: .deactivateAllTermPacks).canPerform)
        viewModel.requestReset(.clearAutoLearnedCorrections)
        XCTAssertNil(viewModel.pendingResetRequest)

        service.addEntry(type: .term, original: "ExistingTerm")
        let pack = TermPack(
            id: "duplicate-only-pack",
            name: "Duplicate Only",
            description: "Installs no entries",
            icon: "shippingbox",
            terms: ["ExistingTerm"],
            corrections: [],
            version: "1.0.0",
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil
        )
        viewModel.activatePack(pack)

        let packSummary = viewModel.resetRequest(for: .deactivateAllTermPacks)
        XCTAssertTrue(packSummary.canPerform)
        XCTAssertEqual(packSummary.activePackCount, 1)
        XCTAssertEqual(packSummary.entryCount, 0)

        viewModel.requestReset(.deactivateAllTermPacks)
        viewModel.confirmReset()
        XCTAssertEqual(service.entries.map(\.original), ["ExistingTerm"])
        XCTAssertTrue(viewModel.activatedPackStates.isEmpty)
    }

    @MainActor
    func testCommercialIndustryPacksAreHiddenWithoutCommercialLicense() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        let license = LicenseService(defaults: UserDefaults(suiteName: #function)!)
        let registry = TermPackRegistryService()
        registry.communityPacks = [
            makeCommercialIndustryPack(id: "real-estate", terms: ["Exposé"]),
            makeCommercialIndustryPack(id: "architecture", terms: ["HOAI"]),
            makeCommercialIndustryPack(id: "legal", terms: ["Mandat"])
        ]
        let viewModel = DictionaryViewModel(
            dictionaryService: service,
            licenseService: license,
            termPackRegistryService: registry
        )

        XCTAssertFalse(viewModel.visibleBuiltInPacks.contains { $0.id == "real-estate" })
        XCTAssertFalse(viewModel.visibleBuiltInPacks.contains { $0.id == "architecture" })
        XCTAssertFalse(viewModel.visibleBuiltInPacks.contains { $0.id == "legal" })
        XCTAssertFalse(viewModel.visibleCommunityPacks.contains { $0.id == "real-estate" })
        XCTAssertFalse(viewModel.visibleCommunityPacks.contains { $0.id == "architecture" })
        XCTAssertFalse(viewModel.visibleCommunityPacks.contains { $0.id == "legal" })
    }

    @MainActor
    func testCommercialIndustryPresetActivatesMatchingPackWhenLicensed() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        let defaults = UserDefaults(suiteName: #function)!
        let license = LicenseService(defaults: defaults)
        license.licenseStatus = .active
        license.licenseTier = .team
        let registry = TermPackRegistryService()
        let realEstatePack = makeCommercialIndustryPack(id: "real-estate", terms: ["Exposé", "Grundbuch"])
        registry.communityPacks = [realEstatePack]
        let viewModel = DictionaryViewModel(
            dictionaryService: service,
            licenseService: license,
            termPackRegistryService: registry
        )

        viewModel.applyIndustryPreset(.realEstate)

        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedIndustryPreset), IndustryPreset.realEstate.rawValue)
        XCTAssertTrue(viewModel.isPackActivated(realEstatePack))
        XCTAssertTrue(service.entries.contains { $0.original == "Exposé" })
    }

    @MainActor
    func testIndustryPresetStoresSelectionWithoutActivatingPackWhenUnlicensed() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        let license = LicenseService(defaults: UserDefaults(suiteName: #function)!)
        let registry = TermPackRegistryService()
        registry.communityPacks = [makeCommercialIndustryPack(id: "architecture", terms: ["HOAI"])]
        let viewModel = DictionaryViewModel(
            dictionaryService: service,
            licenseService: license,
            termPackRegistryService: registry
        )

        viewModel.applyIndustryPreset(.architecture)

        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedIndustryPreset), IndustryPreset.architecture.rawValue)
        XCTAssertFalse(viewModel.activatedPackStates.keys.contains("architecture"))
        XCTAssertFalse(service.entries.contains { $0.original == "HOAI" })
    }

    /// Access can come from the license or the account. When it ends, an active pack keeps its
    /// entries and can still be turned off, but gets no updates and cannot be turned on again.
    @MainActor
    func testIndustryPacksFollowThePremiumAccountAndKeepTheirEntriesWhenAccessEnds() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        let suite = "IndustryPackPremiumAccount-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            TestSupport.remove(appSupportDirectory)
        }
        let service = DictionaryService(appSupportDirectory: appSupportDirectory)
        let license = LicenseService(defaults: defaults, keychainServiceName: suite)
        let account = PremiumAccountService(
            defaults: defaults, keychainService: suite, isSignedInOverride: false, automaticallyRefresh: false
        )
        let registry = TermPackRegistryService()
        let pack = makeCommercialIndustryPack(id: "real-estate", terms: ["Grundbuch"])
        registry.communityPacks = [pack]
        func makeViewModel() -> DictionaryViewModel {
            DictionaryViewModel(
                dictionaryService: service,
                licenseService: license,
                premiumAccountService: account,
                termPackRegistryService: registry
            )
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        }
        let viewModel = makeViewModel()
        viewModel.applyIndustryPreset(.realEstate)
        XCTAssertFalse(viewModel.isPackActivated(pack), "Neither license nor account")

        // Signing in turns on the pack of the selected industry.
        account.prepareScreenshotFixture(hasPremiumAccess: true)
        try await waitUntil { viewModel.isPackActivated(pack) }
        XCTAssertTrue(viewModel.isPackActivated(pack))
        XCTAssertEqual(service.entries.map(\.original), ["Grundbuch"])
        let entry = try XCTUnwrap(service.entries.first)
        service.updateEntry(
            entry, original: entry.original, replacement: nil, caseSensitive: entry.caseSensitive, ctcMinSimilarity: 0.6
        )

        // A license alongside it changes nothing, and neither does losing only one of the two.
        license.licenseStatus = .active
        account.prepareScreenshotFixture(hasPremiumAccess: false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(viewModel.canUsePack(pack))
        XCTAssertTrue(viewModel.isPackActivated(pack))

        license.licenseStatus = .expired
        try await Task.sleep(for: .milliseconds(50))
        let relaunched = makeViewModel()
        for model in [viewModel, relaunched] {
            XCTAssertFalse(model.canUsePack(pack))
            XCTAssertTrue(model.isPackActivated(pack))
            XCTAssertTrue(model.visibleCommunityPacks.contains { $0.id == pack.id })
        }
        XCTAssertEqual(service.entries.map(\.id), [entry.id])
        XCTAssertEqual(service.entries.first?.ctcMinSimilarity, 0.6)

        let update = makeCommercialIndustryPack(id: "real-estate", terms: ["Grundbuch", "Exposé"], version: "2.0.0")
        XCTAssertFalse(relaunched.hasUpdate(for: update))
        relaunched.updatePack(update)
        XCTAssertEqual(service.entries.map(\.original), ["Grundbuch"])

        relaunched.togglePack(pack)
        XCTAssertFalse(relaunched.isPackActivated(pack))
        XCTAssertFalse(relaunched.visibleCommunityPacks.contains { $0.id == pack.id })
        relaunched.togglePack(pack)
        XCTAssertFalse(relaunched.isPackActivated(pack))
        XCTAssertNotNil(relaunched.error)
    }

    private func makeCommercialIndustryPack(id: String, terms: [String], version: String = "1.0.0") -> TermPack {
        TermPack(
            id: id,
            name: id,
            description: "Industry test pack",
            icon: "shippingbox",
            terms: terms,
            corrections: [],
            version: version,
            author: "Tests",
            localizedNames: nil,
            localizedDescriptions: nil,
            requiresCommercialLicense: true
        )
    }

    @MainActor
    private func installPlugins(_ plugins: [any TranscriptionEnginePlugin], appSupportDirectory: URL) {
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = plugins.enumerated().map { index, plugin in
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.tests.\(plugin.providerId).\(index)",
                    name: plugin.providerDisplayName,
                    version: "1.0.0",
                    principalClass: "DictionaryServiceTestsPlugin\(index)"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        }
    }

    private func makeLongTerms(count: Int, length: Int) -> [String] {
        (1...count).map { index in
            let prefix = "Term\(index)-"
            let paddingLength = max(0, length - prefix.count)
            return prefix + String(repeating: "x", count: paddingLength)
        }
    }
}

/// The persisted model before regex support, to exercise real lightweight migration.
private enum DictionarySchemaBeforeRegex {
    @Model
    final class DictionaryEntry {
        var id: UUID
        var entryType: String
        var original: String
        var replacement: String?
        var caseSensitive: Bool
        var isEnabled: Bool
        var ctcMinSimilarity: Float?
        var createdAt: Date
        var updatedAt: Date?
        var usageCount: Int
        var sourceRawValue: String?

        init(id: UUID) {
            let now = Date()
            self.id = id
            entryType = "correction"
            original = "teh"
            replacement = "the"
            caseSensitive = false
            isEnabled = true
            ctcMinSimilarity = nil
            createdAt = now
            updatedAt = now
            usageCount = 7
            sourceRawValue = "manual"
        }
    }
}

final class TermPackRegistryServiceTests: XCTestCase {
    @MainActor
    func testBackgroundCheckDoesNotRecordTimestampWhenFetchFails() async {
        let suiteName = "TermPackRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = TermPackRegistryService(
            userDefaults: defaults,
            fetchData: { _ in throw URLError(.notConnectedToInternet) }
        )

        service.checkForUpdatesInBackground()

        for _ in 0..<20 {
            if case .error = service.fetchState {
                break
            }
            await Task.yield()
        }

        XCTAssertEqual(defaults.double(forKey: UserDefaultsKeys.termPackRegistryLastUpdateCheck), 0)
    }

    @MainActor
    func testBackgroundCheckRecordsTimestampWhenFetchSucceeds() async throws {
        let suiteName = "TermPackRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let payload = """
        {
          "schemaVersion": 1,
          "packs": [
            {
              "id": "community-rust",
              "name": "Rust Terms",
              "description": "Rust ecosystem terms",
              "icon": "shippingbox",
              "version": "1.0.0",
              "author": "Tests",
              "requiresCommercialLicense": true,
              "terms": ["Tokio"]
            }
          ]
        }
        """.data(using: .utf8)!

        let service = TermPackRegistryService(
            userDefaults: defaults,
            fetchData: { _ in
                let response = HTTPURLResponse(
                    url: URL(string: "https://example.com/termpacks.json")!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (payload, response)
            }
        )

        service.checkForUpdatesInBackground()

        for _ in 0..<20 {
            if service.fetchState == .loaded {
                break
            }
            await Task.yield()
        }

        XCTAssertGreaterThan(defaults.double(forKey: UserDefaultsKeys.termPackRegistryLastUpdateCheck), 0)
        XCTAssertEqual(service.communityPacks.map(\.id), ["community-rust"])
        XCTAssertEqual(service.communityPacks.first?.requiresCommercialLicense, true)
    }
}
