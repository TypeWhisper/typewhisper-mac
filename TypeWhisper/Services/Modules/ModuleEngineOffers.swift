import Foundation

/// A module's transcription engine that runs on this Mac and only lacks
/// Premium, offered in Discover next to the catalog's plugins.
struct ModuleEngineOffer: Identifiable, Equatable {
    /// The engine's identifier, which is also the identifier of its page in the Integrations settings.
    let id: String
    let name: String
    /// The engine's own line, or the app's generic one.
    let summary: String
    /// Why the engine cannot be used now.
    let reason: String
}

/// An entry of the Discover list: a catalog plugin or a module engine.
enum DiscoverListEntry<Plugin>: Identifiable where Plugin: Identifiable, Plugin.ID == String {
    case plugin(Plugin)
    case moduleEngine(ModuleEngineOffer)

    var id: String {
        switch self {
        case .plugin(let plugin): "plugin:\(plugin.id)"
        case .moduleEngine(let offer): "module-engine:\(offer.id)"
        }
    }
}

enum ModuleEngineOffers {
    /// The engine's own summary, else a line that fits any module engine.
    static func summary(of snapshot: ModuleTranscriptionEngineAdapter.Snapshot) -> String {
        snapshot.summary.isEmpty ? genericSummary : snapshot.summary
    }

    static var genericSummary: String {
        localizedAppText(
            "Speech to text that runs on this Mac.",
            de: "Spracherkennung, die auf diesem Mac läuft.",
            ja: "このMacで動作する音声認識です。",
            zh: "在这台 Mac 上运行的语音转文字。",
            es: "Voz a texto que funciona en este Mac.",
            ru: "Распознавание речи, работающее на этом Mac."
        )
    }

    /// The module engines that only lack Premium. None while the managed settings hide optional prompts,
    /// as the Premium page then offers no purchase either, and none the managed settings refuse.
    @MainActor
    static func offers(
        in plugins: [LoadedPlugin],
        policyRefusals: [String: String],
        suppressesOptionalPrompts: Bool
    ) -> [ModuleEngineOffer] {
        guard !suppressesOptionalPrompts else { return [] }
        return plugins.compactMap { plugin in
            guard policyRefusals[plugin.id] == nil, let adapter = plugin.moduleEngineAdapter else { return nil }
            let snapshot = adapter.snapshot
            guard snapshot.availability.needsPremium, let reason = snapshot.availability.unavailableReason else {
                return nil
            }
            return ModuleEngineOffer(
                id: plugin.id,
                name: snapshot.displayName,
                summary: summary(of: snapshot),
                reason: reason
            )
        }
    }

    /// Whether the search text finds the offer: in its name, its summary or its category.
    static func matches(_ offer: ModuleEngineOffer, query: String, categoryTitles: [String]) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return offer.name.localizedCaseInsensitiveContains(query)
            || offer.summary.localizedCaseInsensitiveContains(query)
            || categoryTitles.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    /// Puts each offer right after the last plugin whose name starts with the same word, so an engine
    /// sits next to the plugins of its provider. An offer with no such plugin goes to the top.
    static func merge<Plugin>(
        _ offers: [ModuleEngineOffer],
        into plugins: [Plugin],
        name: (Plugin) -> String
    ) -> [DiscoverListEntry<Plugin>] {
        var entries = plugins.map { DiscoverListEntry<Plugin>.plugin($0) }
        var topCount = 0
        for offer in offers {
            let word = firstWord(of: offer.name)
            let lastMatch = word.isEmpty ? nil : entries.lastIndex { entry in
                guard case .plugin(let plugin) = entry else { return false }
                return firstWord(of: name(plugin)) == word
            }
            if let lastMatch {
                entries.insert(.moduleEngine(offer), at: lastMatch + 1)
            } else {
                entries.insert(.moduleEngine(offer), at: topCount)
                topCount += 1
            }
        }
        return entries
    }

    /// The first word of a name, ignoring case and punctuation: "Acme Speech (Local)" gives "acme".
    static func firstWord(of name: String) -> String {
        name.split { !$0.isLetter && !$0.isNumber }.first.map { $0.lowercased() } ?? ""
    }
}

extension LoadedPlugin {
    /// The adapter of a module's transcription engine, or nil for a plugin bundle.
    var moduleEngineAdapter: ModuleTranscriptionEngineAdapter? {
        origin == .module ? instance as? ModuleTranscriptionEngineAdapter : nil
    }
}
