import AppKit
import SwiftUI
import TypeWhisperPluginSDK

/// The logos of transcription engines at menu size, for the engine pickers.
///
/// A module's engine draws its own logo, which is rendered once per appearance.
/// A plugin's logo comes from its bundle or from the URL its catalog entry or
/// manifest names; remote logos load in the background and appear once they
/// are there. Anything else gets the plugin's symbol.
@MainActor
final class EngineIconStore: ObservableObject {
    static let shared = EngineIconStore()

    /// Menus show images at their own size, so every logo gets this size.
    static let menuIconSize = NSSize(width: 16, height: 16)

    private struct ModuleKey: Hashable {
        let providerId: String
        let isDark: Bool
    }

    @Published private var remoteImages: [URL: NSImage] = [:]
    private var moduleImages: [ModuleKey: NSImage] = [:]
    private var fileImages: [URL: NSImage] = [:]
    private var loadingURLs: Set<URL> = []
    private var failedURLs: Set<URL> = []

    private let pluginManager: () -> PluginManager?
    private let registry: () -> [RegistryPlugin]

    init(
        pluginManager: @escaping () -> PluginManager? = { PluginManager.shared },
        registry: @escaping () -> [RegistryPlugin] = { PluginRegistryService.shared?.registry ?? [] }
    ) {
        self.pluginManager = pluginManager
        self.registry = registry
    }

    /// The engine's logo at menu size.
    func icon(forProviderId providerId: String, isDark: Bool) -> NSImage {
        guard let plugin = pluginManager()?.loadedTranscriptionPlugin(for: providerId) else {
            return Self.symbol("waveform")
        }
        if let adapter = plugin.moduleEngineAdapter {
            return moduleIcon(adapter, isDark: isDark) ?? Self.symbol(plugin.manifest.iconSystemName ?? "waveform")
        }
        let registryPlugin = registry().first { $0.id == plugin.id }
        let lightURL = validatedHTTPSURL(registryPlugin?.iconURL) ?? validatedHTTPSURL(plugin.manifest.iconURL)
        let darkURL = validatedHTTPSURL(registryPlugin?.iconDarkURL) ?? validatedHTTPSURL(plugin.manifest.iconDarkURL)
        if let url = isDark ? darkURL ?? lightURL : lightURL, let image = remoteImage(url) {
            return image
        }
        if lightURL == nil, let url = plugin.iconResourceURL, let image = fileImage(url) {
            return image
        }
        return Self.symbol(registryPlugin?.iconSystemName ?? plugin.manifest.iconSystemName ?? "puzzlepiece.extension")
    }

    private func moduleIcon(_ adapter: ModuleTranscriptionEngineAdapter, isDark: Bool) -> NSImage? {
        let key = ModuleKey(providerId: adapter.providerId, isDark: isDark)
        if let cached = moduleImages[key] { return cached }
        guard let icon = adapter.makeIcon() else { return nil }
        let renderer = ImageRenderer(content: icon
            .frame(width: Self.menuIconSize.width, height: Self.menuIconSize.height)
            .environment(\.colorScheme, isDark ? .dark : .light))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return nil }
        image.size = Self.menuIconSize
        moduleImages[key] = image
        return image
    }

    private func fileImage(_ url: URL) -> NSImage? {
        if let cached = fileImages[url] { return cached }
        guard let image = NSImage(contentsOf: url).map(Self.sized) else { return nil }
        fileImages[url] = image
        return image
    }

    /// The image once it has loaded. Starts loading it otherwise, after the
    /// current view update, and returns nil until then.
    private func remoteImage(_ url: URL) -> NSImage? {
        if let image = remoteImages[url] { return image }
        guard !failedURLs.contains(url), loadingURLs.insert(url).inserted else { return nil }
        Task { [weak self] in
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            let data = try? await URLSession.shared.data(for: request).0
            guard let self else { return }
            loadingURLs.remove(url)
            if let image = data.flatMap(NSImage.init(data:)) {
                remoteImages[url] = Self.sized(image)
            } else {
                failedURLs.insert(url)
            }
        }
        return nil
    }

    /// A copy at menu size; vector images stay sharp.
    private static func sized(_ image: NSImage) -> NSImage {
        let copy = image.copy() as? NSImage ?? image
        copy.size = menuIconSize
        return copy
    }

    private static func symbol(_ name: String) -> NSImage {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
            ?? NSImage()
        image.isTemplate = true
        return image
    }
}

/// An engine's name with its logo, for the items of the engine pickers. A note
/// such as "(not ready)" follows the name in the same text, as menus show one
/// title per item.
struct EngineNameLabel: View {
    let providerId: String
    let name: String
    var note: String?

    @ObservedObject private var icons = EngineIconStore.shared
    @Environment(\.colorScheme) private var colorScheme

    init(engine: any TranscriptionEnginePlugin, note: String? = nil) {
        providerId = engine.providerId
        name = engine.providerDisplayName
        self.note = note
    }

    var body: some View {
        Label {
            if let note {
                Text(name) + Text(" (\(note))").foregroundStyle(.secondary)
            } else {
                Text(name)
            }
        } icon: {
            Image(nsImage: icons.icon(forProviderId: providerId, isDark: colorScheme == .dark))
        }
    }
}
