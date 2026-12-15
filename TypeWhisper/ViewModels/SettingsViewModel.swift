import Foundation
import Combine
import TypeWhisperPluginSDK

enum LanguageSelectionNilBehavior: Sendable {
    case inheritGlobal
    case auto
}

enum LanguageSelectionMode: String, Sendable {
    case inheritGlobal = "inherit"
    case auto
    case exact
    case multiple
}

enum LanguageSelection: Hashable, Sendable {
    case inheritGlobal
    case auto
    case exact(String)
    case hints([String])

    init(storedValue rawValue: String?, nilBehavior: LanguageSelectionNilBehavior) {
        guard let rawValue else {
            self = nilBehavior == .inheritGlobal ? .inheritGlobal : .auto
            return
        }

        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            self = nilBehavior == .inheritGlobal ? .inheritGlobal : .auto
            return
        }

        if trimmed.caseInsensitiveCompare("auto") == .orderedSame {
            self = .auto
            return
        }

        if let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            let normalized = Self.normalizedCodes(decoded)
            switch normalized.count {
            case 0:
                self = nilBehavior == .inheritGlobal ? .inheritGlobal : .auto
            case 1:
                self = .exact(normalized[0])
            default:
                self = .hints(normalized)
            }
            return
        }

        self = .exact(trimmed)
    }

    var mode: LanguageSelectionMode {
        switch self {
        case .inheritGlobal:
            return .inheritGlobal
        case .auto:
            return .auto
        case .exact:
            return .exact
        case .hints:
            return .multiple
        }
    }

    var requestedLanguage: String? {
        switch self {
        case .exact(let code):
            return code
        case .inheritGlobal, .auto, .hints:
            return nil
        }
    }

    var selectedCodes: [String] {
        switch self {
        case .exact(let code):
            return [code]
        case .hints(let codes):
            return Self.normalizedCodes(codes)
        case .inheritGlobal, .auto:
            return []
        }
    }

    var isRestrictingDetection: Bool {
        switch self {
        case .exact, .hints:
            return true
        case .inheritGlobal, .auto:
            return false
        }
    }

    func storedValue(nilBehavior: LanguageSelectionNilBehavior) -> String? {
        switch self {
        case .inheritGlobal:
            return nilBehavior == .inheritGlobal ? nil : "auto"
        case .auto:
            return "auto"
        case .exact(let code):
            return code
        case .hints(let codes):
            let normalized = Self.normalizedCodes(codes)
            switch normalized.count {
            case 0:
                return nilBehavior == .inheritGlobal ? nil : "auto"
            case 1:
                return normalized[0]
            default:
                guard let data = try? JSONEncoder().encode(normalized),
                      let encoded = String(data: data, encoding: .utf8) else {
                    return normalized.joined(separator: ",")
                }
                return encoded
            }
        }
    }

    func withSelectedCodes(_ codes: [String], nilBehavior: LanguageSelectionNilBehavior) -> LanguageSelection {
        let normalized = Self.normalizedCodes(codes)
        switch normalized.count {
        case 0:
            return nilBehavior == .inheritGlobal ? .inheritGlobal : .auto
        case 1:
            return .exact(normalized[0])
        default:
            return .hints(normalized)
        }
    }

    func withSelectedCodeMoved(
        _ code: String,
        by offset: Int,
        nilBehavior: LanguageSelectionNilBehavior
    ) -> LanguageSelection {
        var codes = selectedCodes
        guard let currentIndex = codes.firstIndex(of: code) else { return self }
        let targetIndex = currentIndex + offset
        guard codes.indices.contains(targetIndex) else { return self }

        codes.swapAt(currentIndex, targetIndex)
        return withSelectedCodes(codes, nilBehavior: nilBehavior)
    }

    func withSelectedCodeMoved(
        _ code: String,
        droppedOn targetCode: String,
        nilBehavior: LanguageSelectionNilBehavior
    ) -> LanguageSelection {
        guard code != targetCode else { return self }
        var codes = selectedCodes
        guard let fromIndex = codes.firstIndex(of: code),
              let toIndex = codes.firstIndex(of: targetCode) else {
            return self
        }

        let movedCode = codes.remove(at: fromIndex)
        let insertionIndex = fromIndex < toIndex ? toIndex - 1 : toIndex
        guard insertionIndex >= codes.startIndex, insertionIndex <= codes.endIndex else {
            return self
        }

        codes.insert(movedCode, at: insertionIndex)
        return withSelectedCodes(codes, nilBehavior: nilBehavior)
    }

    func normalizedForSupportedLanguages(_ supportedLanguages: [String]) -> LanguageSelection {
        let supportedSet = Set(supportedLanguages)
        guard !supportedSet.isEmpty else {
            switch self {
            case .hints(let codes):
                return withSelectedCodes(codes, nilBehavior: .auto)
            default:
                return self
            }
        }

        switch self {
        case .exact(let code):
            return Self.supportedCode(for: code, in: supportedSet, ordered: supportedLanguages).map { .exact($0) } ?? .auto
        case .hints(let codes):
            let filtered = codes.compactMap { Self.supportedCode(for: $0, in: supportedSet, ordered: supportedLanguages) }
            return withSelectedCodes(filtered, nilBehavior: .auto)
        case .inheritGlobal, .auto:
            return self
        }
    }

    /// The code itself when the engine lists it, otherwise the engine's code for the same spoken
    /// language: a regional pick such as zh-TW from another engine becomes zh. zh-HK is
    /// Cantonese and becomes yue, never Mandarin. A bare language such as de becomes the
    /// first regional code the engine lists for it, such as de-DE, so it is not lost (#2012).
    private static func supportedCode(
        for code: String,
        in supportedSet: Set<String>,
        ordered supportedLanguages: [String]
    ) -> String? {
        if supportedSet.contains(code) {
            return code
        }
        // Components hold only what the code spells out; Locale.Language adds the likely script.
        let components = Locale.Language.Components(identifier: code)
        if components.script == nil, components.region == nil, components.languageCode != nil {
            let language = Locale.Language(identifier: code)
            // The same script, so zh (Simplified) never becomes zh-HK or zh-Hant-TW.
            if let regionalCode = supportedLanguages.first(where: {
                let supported = Locale.Language(identifier: $0)
                return supported.languageCode == language.languageCode && supported.script == language.script
            }) {
                return regionalCode
            }
        }
        guard let languageCode = Locale.Language(identifier: spokenLanguageIdentifier(for: code))
                .languageCode?.identifier,
              languageCode != code,
              supportedSet.contains(languageCode) else {
            return nil
        }
        return languageCode
    }

    private static func normalizedCodes(_ codes: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []

        for rawCode in codes {
            let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { continue }
            guard seen.insert(code).inserted else { continue }
            normalized.append(code)
        }

        return normalized
    }
}

@MainActor
final class SettingsViewModel: ObservableObject {
    nonisolated(unsafe) static var _shared: SettingsViewModel?
    static var shared: SettingsViewModel {
        guard let instance = _shared else {
            fatalError("SettingsViewModel not initialized")
        }
        return instance
    }

    @Published var languageSelection: LanguageSelection {
        didSet {
            UserDefaults.standard.set(
                languageSelection.storedValue(nilBehavior: .auto),
                forKey: UserDefaultsKeys.selectedLanguage
            )
        }
    }
    @Published var selectedTask: TranscriptionTask {
        didSet {
            UserDefaults.standard.set(selectedTask.rawValue, forKey: UserDefaultsKeys.selectedTask)
        }
    }
    private let modelManager: ModelManagerService
    private var cancellables = Set<AnyCancellable>()

    init(modelManager: ModelManagerService) {
        self.modelManager = modelManager
        self.languageSelection = LanguageSelection(
            storedValue: UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedLanguage),
            nilBehavior: .auto
        )
        self.selectedTask = UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedTask)
            .flatMap { TranscriptionTask(rawValue: $0) } ?? .transcribe
    }

    var selectedLanguage: String? {
        languageSelection.requestedLanguage
    }

    var activeTranscriptionEngine: TranscriptionEnginePlugin? {
        guard let providerId = modelManager.selectedProviderId else { return nil }
        return PluginManager.shared.transcriptionEngine(for: providerId)
    }

    func observePluginManager() {
        PluginManager.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    var availableLanguages: [(code: String, name: String)] {
        var codes = Set<String>()
        for engine in PluginManager.shared.transcriptionEngines {
            for code in engine.supportedLanguages {
                codes.insert(code)
            }
        }
        if codes.isEmpty {
            codes = Set(defaultSpokenLanguageCodes)
        }
        return localizedAppLanguageOptions(for: Array(codes))
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { (code: $0.code, name: $0.name) }
    }

    var supportsTranslation: Bool {
        modelManager.supportsTranslation
    }
}
