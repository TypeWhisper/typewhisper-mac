import Foundation
import SwiftUI
import TypeWhisperPluginSDK

@objc(FillerWordsPlugin)
final class FillerWordsPlugin: NSObject, PostProcessorPlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.filler-words"
    static let pluginName = "Filler Words"

    let processorName = "Filler Words"
    let priority = 250

    private var settingsStore: FillerWordsSettingsStore?

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        settingsStore = FillerWordsSettingsStore(host: host)
    }

    func deactivate() {
        settingsStore = nil
    }

    var settingsView: AnyView? {
        guard let settingsStore else { return nil }
        return AnyView(FillerWordsSettingsView(store: settingsStore))
    }

    @MainActor
    func process(text: String, context: PostProcessingContext) async throws -> String {
        let result = Self.removeFillerWords(
            from: text,
            words: settingsStore?.words ?? Self.defaultFillerWords,
            language: context.language
        )
        guard settingsStore?.collapseStutters ?? true else { return result }
        return Self.collapseStutters(in: result, language: context.language)
    }

    // The rules live in `FillerWordCleaner`, which the app builds too.
    static let defaultFillerWords = FillerWordCleaner.defaultFillerWords

    static func removeFillerWords(from text: String, language: String? = nil) -> String {
        FillerWordCleaner.removeFillerWords(from: text, language: language)
    }

    static func removeFillerWords(from text: String, words: [String], language: String? = nil) -> String {
        FillerWordCleaner.removeFillerWords(from: text, words: words, language: language)
    }

    static func recognizedLanguage(of text: String) -> String? {
        FillerWordCleaner.recognizedLanguage(of: text)
    }

    static func collapseStutters(in text: String, language: String? = nil) -> String {
        FillerWordCleaner.collapseStutters(in: text, language: language)
    }

    static func normalizedWords(from text: String) -> [String] {
        FillerWordCleaner.normalizedWords(from: text)
    }
}

private final class FillerWordsSettingsStore: ObservableObject, @unchecked Sendable {
    private static let wordsKey = "words"
    private static let collapseStuttersKey = "collapseStutters"
    private static let defaultsVersionKey = "wordsDefaultsVersion"
    private static let currentDefaultsVersion = 3
    private static let legacyDefaultFillerWords = [
        "ah",
        "ahh",
        "hm",
        "hmm",
        "uh",
        "uhh",
        "um",
        "umm"
    ]

    private let host: HostServices

    @Published var wordsText: String {
        didSet {
            host.setUserDefault(wordsText, forKey: Self.wordsKey)
        }
    }

    @Published var collapseStutters: Bool {
        didSet {
            host.setUserDefault(collapseStutters, forKey: Self.collapseStuttersKey)
        }
    }

    init(host: HostServices) {
        self.host = host
        collapseStutters = host.userDefault(forKey: Self.collapseStuttersKey) as? Bool ?? true

        if let storedWords = host.userDefault(forKey: Self.wordsKey) as? String {
            wordsText = Self.migratedWordsTextIfNeeded(storedWords, host: host)
        } else {
            wordsText = Self.defaultWordsText
            host.setUserDefault(wordsText, forKey: Self.wordsKey)
            host.setUserDefault(Self.currentDefaultsVersion, forKey: Self.defaultsVersionKey)
        }
    }

    var words: [String] {
        FillerWordsPlugin.normalizedWords(from: wordsText)
    }

    var wordCount: Int {
        words.count
    }

    func resetToDefaults() {
        wordsText = Self.defaultWordsText
    }

    private static var defaultWordsText: String {
        FillerWordsPlugin.defaultFillerWords.joined(separator: "\n")
    }

    private static var legacyDefaultWordsText: String {
        legacyDefaultFillerWords.joined(separator: "\n")
    }

    private static func migratedWordsTextIfNeeded(_ storedWords: String, host: HostServices) -> String {
        let storedVersion = host.userDefault(forKey: defaultsVersionKey) as? Int ?? 1
        guard storedVersion < currentDefaultsVersion else { return storedWords }

        let storedNormalized = Set(FillerWordsPlugin.normalizedWords(from: storedWords))
        let legacyNormalized = Set(FillerWordsPlugin.normalizedWords(from: legacyDefaultWordsText))
        guard storedNormalized.isSuperset(of: legacyNormalized) else {
            host.setUserDefault(currentDefaultsVersion, forKey: defaultsVersionKey)
            return storedWords
        }

        let migratedWords: String
        if storedNormalized == legacyNormalized {
            migratedWords = defaultWordsText
        } else {
            let missingDefaults = FillerWordsPlugin.defaultFillerWords.filter { word in
                !storedNormalized.contains(word.lowercased())
            }
            migratedWords = storedWords + "\n" + missingDefaults.joined(separator: "\n")
        }

        host.setUserDefault(migratedWords, forKey: wordsKey)
        host.setUserDefault(currentDefaultsVersion, forKey: defaultsVersionKey)
        return migratedWords
    }
}

private struct FillerWordsSettingsView: View {
    @ObservedObject var store: FillerWordsSettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Filler words")
                .font(.headline)

            Text("One word per line. Commas and semicolons are also accepted.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("“um”, “ah” and “eh” are only removed from English text because they are real words in other languages.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $store.wordsText)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 150)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(.separator, lineWidth: 1)
                )
                .accessibilityLabel(Text("Filler words"))

            HStack {
                Text("\(store.wordCount) words")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("Reset Defaults") {
                    store.resetToDefaults()
                }
            }

            Toggle("Collapse stuttered words", isOn: $store.collapseStutters)

            Text("Shortens a word repeated three or more times in a row, like “I I I”, to a single word.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(minWidth: 360, minHeight: 260)
    }
}
