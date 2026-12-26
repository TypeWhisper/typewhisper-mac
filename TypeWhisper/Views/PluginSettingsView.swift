import AppKit
import Combine
import SwiftUI
import TypeWhisperModuleKit
import TypeWhisperPluginSDK

struct PluginScreenshotPagination {
    static let overlap: CGFloat = 48

    static func pageOffsets(
        contentHeight: CGFloat,
        viewportHeight: CGFloat
    ) -> [CGFloat] {
        guard contentHeight > viewportHeight + 1, viewportHeight > overlap + 1 else {
            return [0]
        }

        let maximumOffset = contentHeight - viewportHeight
        let stride = viewportHeight - overlap
        let additionalPageCount = Int(ceil(maximumOffset / stride))
        return (0...additionalPageCount).map { pageIndex in
            min(CGFloat(pageIndex) * stride, maximumOffset)
        }
    }
}

private struct PluginScreenshotScrollState: Codable {
    let windowNumber: Int
    let pageIndex: Int
    let pageCount: Int
    let contentHeight: Double
    let viewportHeight: Double
    let scrollOffset: Double
    let backingScaleFactor: Double
    let windowFrameHeight: Double
    let titlebarHeight: Double
    let scrollViewportMinY: Double
    let scrollViewportMaxY: Double
}

@MainActor
final class PluginSettingsScreenshotCaptureController {
    private let window: NSWindow
    private let readyFileURL: URL
    private let commandFileURL: URL
    private var scrollView: NSScrollView?
    private var pageOffsets: [CGFloat] = [0]
    private var contentHeight: CGFloat = 0
    private var viewportHeight: CGFloat = 0
    private var scrollViewportMinY: CGFloat = 0
    private var scrollViewportMaxY: CGFloat = 0
    private var lastCommand: String?
    private var commandMonitor: Task<Void, Never>?

    init(window: NSWindow, readyFileURL: URL, commandFileURL: URL) {
        self.window = window
        self.readyFileURL = readyFileURL
        self.commandFileURL = commandFileURL
    }

    deinit {
        commandMonitor?.cancel()
    }

    func start() {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        if let candidate = primaryScrollableView() {
            scrollView = candidate
            candidate.hasVerticalScroller = false
            contentHeight = documentHeight(of: candidate)
            let clipView = candidate.contentView
            viewportHeight = clipView.documentVisibleRect.height
            let viewportRect = clipView.convert(clipView.bounds, to: nil)
            scrollViewportMinY = viewportRect.minY
            scrollViewportMaxY = viewportRect.maxY
            pageOffsets = PluginScreenshotPagination.pageOffsets(
                contentHeight: contentHeight,
                viewportHeight: viewportHeight
            )
            scroll(toPage: 0)
        } else {
            contentHeight = window.contentLayoutRect.height
            viewportHeight = contentHeight
            scrollViewportMinY = 0
            scrollViewportMaxY = viewportHeight
        }

        writeReadyState(pageIndex: 0)
        guard pageOffsets.count > 1 else { return }

        commandMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                self.processCommandIfNeeded()
            }
        }
    }

    private func processCommandIfNeeded() {
        guard let value = try? String(contentsOf: commandFileURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              value != lastCommand,
              let pageIndex = Int(value),
              pageOffsets.indices.contains(pageIndex) else { return }

        lastCommand = value
        scroll(toPage: pageIndex)

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            self?.writeReadyState(pageIndex: pageIndex)
        }
    }

    private func scroll(toPage pageIndex: Int) {
        guard let scrollView, let documentView = scrollView.documentView else { return }
        let offset = pageOffsets[pageIndex]
        let maximumOffset = max(0, contentHeight - viewportHeight)
        let targetY = documentView.isFlipped ? offset : maximumOffset - offset
        scrollView.contentView.scroll(
            to: NSPoint(x: scrollView.contentView.bounds.minX, y: targetY)
        )
        scrollView.reflectScrolledClipView(scrollView.contentView)
        window.displayIfNeeded()
    }

    private func writeReadyState(pageIndex: Int) {
        let state = PluginScreenshotScrollState(
            windowNumber: window.windowNumber,
            pageIndex: pageIndex,
            pageCount: pageOffsets.count,
            contentHeight: contentHeight,
            viewportHeight: viewportHeight,
            scrollOffset: pageOffsets[pageIndex],
            backingScaleFactor: window.backingScaleFactor,
            windowFrameHeight: window.frame.height,
            titlebarHeight: window.frame.height - window.contentLayoutRect.height,
            scrollViewportMinY: scrollViewportMinY,
            scrollViewportMaxY: scrollViewportMaxY
        )

        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: readyFileURL, options: .atomic)
        } catch {
            fputs("Could not write plugin screenshot state: \(error)\n", stderr)
        }
    }

    private func primaryScrollableView() -> NSScrollView? {
        guard let contentView = window.contentView else { return nil }
        return scrollViews(in: contentView)
            .filter { scrollView in
                documentHeight(of: scrollView) > scrollView.contentView.documentVisibleRect.height + 1
            }
            .max { lhs, rhs in
                let lhsOverflow = documentHeight(of: lhs) - lhs.contentView.documentVisibleRect.height
                let rhsOverflow = documentHeight(of: rhs) - rhs.contentView.documentVisibleRect.height
                if lhsOverflow == rhsOverflow {
                    return lhs.contentView.bounds.width < rhs.contentView.bounds.width
                }
                return lhsOverflow < rhsOverflow
            }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        let current = (view as? NSScrollView).map { [$0] } ?? []
        return current + view.subviews.flatMap(scrollViews(in:))
    }

    private func documentHeight(of scrollView: NSScrollView) -> CGFloat {
        guard let documentView = scrollView.documentView else { return 0 }
        return max(documentView.bounds.height, documentView.frame.height)
    }
}

@MainActor
final class PluginSettingsWindowManager {
    static let shared = PluginSettingsWindowManager()

    private var windows: [String: NSWindow] = [:]
    private var delegates: [String: PluginSettingsWindowDelegate] = [:]

    func managedWindow(for pluginId: String) -> NSWindow? {
        windows[pluginId]
    }

    func closeWindow(for pluginId: String) {
        guard let window = windows.removeValue(forKey: pluginId) else { return }

        delegates.removeValue(forKey: pluginId)
        window.delegate = nil
        window.close()

        // A closed NSWindow with isReleasedWhenClosed=false retains its hosting view.
        // Tear down the plugin-owned SwiftUI graph before its runtime registration is removed.
        window.contentView = nil
    }

    func present(_ plugin: LoadedPlugin) {
        guard let settingsView = plugin.instance.settingsView else { return }
        let layout = plugin.instance as? any PluginSettingsWindowLayoutProviding
        let preferredSize = layout?.preferredSettingsWindowSize ?? CGSize(width: 560, height: 440)
        let minimumSize = layout?.minimumSettingsWindowSize ?? CGSize(width: 500, height: 400)
        let settingsViewManagesScrolling = layout?.settingsViewManagesScrolling ?? false

        if let window = windows[plugin.id] {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: preferredSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        let hostingView = NSHostingView(
            rootView: PluginSettingsWindowContent(
                settingsView: settingsView,
                settingsViewManagesScrolling: settingsViewManagesScrolling
            )
                .environment(\.pluginSettingsClose, { [weak window] in
                    window?.close()
                })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        )
        hostingView.sizingOptions = []
        window.title = plugin.manifest.name
        window.contentMinSize = minimumSize
        window.isReleasedWhenClosed = false
        window.contentView = hostingView

        let autosaveName = "plugin-settings.\(plugin.id)"
        if !window.setFrameUsingName(autosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(autosaveName)

        let delegate = PluginSettingsWindowDelegate(pluginId: plugin.id) { [weak self] pluginId in
            self?.windows[pluginId] = nil
            self?.delegates[pluginId] = nil
        }
        delegates[plugin.id] = delegate
        windows[plugin.id] = window
        window.delegate = delegate
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct PluginSettingsWindowContent: View {
    let settingsView: AnyView
    let settingsViewManagesScrolling: Bool

    var body: some View {
        if settingsViewManagesScrolling {
            settingsView
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity,
                    alignment: .topLeading
                )
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                settingsView
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private final class PluginSettingsWindowDelegate: NSObject, NSWindowDelegate {
    private let pluginId: String
    private let onClose: (String) -> Void

    init(pluginId: String, onClose: @escaping (String) -> Void) {
        self.pluginId = pluginId
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        onClose(pluginId)
    }
}

private enum DiscoverSort: String, CaseIterable {
    case popularity
    case name

    var title: String {
        switch self {
        case .popularity:
            return localizedAppText("Popularity", de: "Beliebtheit")
        case .name:
            return String(localized: "Name")
        }
    }
}

enum DiscoverHostingFilter: String, CaseIterable {
    case all
    case local
    case cloud

    var title: String {
        switch self {
        case .all:
            return localizedAppText("Local & Cloud", de: "Lokal & Cloud")
        case .local:
            return String(localized: "Local")
        case .cloud:
            return String(localized: "Cloud")
        }
    }

    var systemImage: String {
        switch self {
        case .all:
            return "line.3.horizontal.decrease.circle"
        case .local:
            return "desktopcomputer"
        case .cloud:
            return "cloud"
        }
    }

    func includes(_ hosting: PluginHosting) -> Bool {
        switch self {
        case .all:
            return true
        case .local:
            return hosting == .local
        case .cloud:
            return hosting == .cloud
        }
    }
}

/// The Discover filters that narrow the marketplace list before search and sorting.
struct DiscoverPluginFilter {
    var includeCommunityPlugins = true
    var hosting: DiscoverHostingFilter = .all
    var capabilities: Set<PluginCategory> = []

    /// Plugins left after the Community toggle and the hosting filter. The capability menu offers the
    /// categories of these plugins.
    func scoped(_ plugins: [RegistryPlugin]) -> [RegistryPlugin] {
        plugins.filter { plugin in
            (includeCommunityPlugins || plugin.source != .community)
                && hosting.includes(plugin.resolvedHosting)
        }
    }

    func apply(to plugins: [RegistryPlugin]) -> [RegistryPlugin] {
        scoped(plugins).filter { plugin in
            guard !capabilities.isEmpty else { return true }
            let pluginCategories = Set(Self.displayCategories(Self.categories(from: plugin.categories)))
            return !pluginCategories.isDisjoint(with: capabilities)
        }
    }

    static func categories(from identifiers: [String]) -> [PluginCategory] {
        identifiers.compactMap(PluginCategory.init(rawValue:)).deduplicated()
    }

    static func displayCategories(_ categories: [PluginCategory]) -> [PluginCategory] {
        let uniqueCategories = categories.deduplicated()
        let specificCategories = uniqueCategories.filter { $0 != .utility }
        return specificCategories.nonEmpty ?? [.utility]
    }
}

private enum IntegrationPluginSource: Equatable {
    case builtIn
    case official
    case community
    case manual

    var title: String {
        switch self {
        case .builtIn:
            return String(localized: "Built-in")
        case .official:
            return String(localized: "Marketplace")
        case .community:
            return String(localized: "Community")
        case .manual:
            return String(localized: "Manual")
        }
    }

    var systemImage: String {
        switch self {
        case .builtIn:
            return "checkmark.seal"
        case .official:
            return "sparkles"
        case .community:
            return "person.2"
        case .manual:
            return "folder.badge.plus"
        }
    }

    var tint: Color {
        switch self {
        case .builtIn:
            return .blue
        case .official:
            return .indigo
        case .community:
            return .purple
        case .manual:
            return .orange
        }
    }
}

struct PluginSettingsView: View {
    @ObservedObject private var pluginManager = PluginManager.shared
    @ObservedObject private var registryService = PluginRegistryService.shared
    @ObservedObject private var modelManager = ServiceContainer.shared.modelManagerService
    @ObservedObject private var managedPolicyService = ServiceContainer.shared.managedPolicyService
    /// Both redraw Discover when Premium access changes.
    @ObservedObject private var premiumAccountService = ServiceContainer.shared.premiumAccountService
    @ObservedObject private var licenseService = ServiceContainer.shared.licenseService
    /// Set when the view shows one installed plugin from the sidebar instead of the marketplace.
    private let focusedPluginId: String?
    @State private var showUninstallAlert = false
    @State private var pluginToUninstall: LoadedPlugin?
    @State private var pendingBoundaryUpgradePlugin: RegistryPlugin?
    @State private var pendingBoundaryUpgradeNotice: ExternalBundleNotice?
    @State private var incompatibleBundleToRemove: IncompatibleExternalBundle?
    @State private var installFromFileError: String?
    @State private var uninstallError: String?
    @State private var incompatibleBundleRemovalError: String?
    @State private var bulkUpdateFailures: [PluginRegistryService.BulkUpdateFailure] = []
    @State private var confirmsBulkUpdateRestart = false
    @State private var includeCommunityPlugins = true
    @State private var selectedCapabilityFilters: Set<PluginCategory> = []
    @State private var searchText = ""
    @State private var discoverSort: DiscoverSort = .popularity
    @State private var discoverHostingFilter: DiscoverHostingFilter = PluginSettingsView.initialDiscoverHostingFilter
    /// The module engine whose details Discover shows.
    @State private var shownModuleEngineOfferID: String?

    init(focusedPluginId: String? = nil) {
        self.focusedPluginId = focusedPluginId
    }

    private static var initialDiscoverHostingFilter: DiscoverHostingFilter {
        AppConstants.screenshotState == "integrations-local" ? .local : .all
    }

    var body: some View {
        Group {
            if let focusedPluginId {
                installedPluginPage(pluginId: focusedPluginId)
            } else {
                VStack(spacing: 0) {
                    integrationsHeader

                    Divider()

                    ScrollView {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionSpacing) {
                            incompatibleBundleRows
                            availableTab
                        }
                        .padding(SettingsLayoutMetrics.pagePadding)
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .sheet(isPresented: Binding(
            get: { shownModuleEngineOfferID != nil },
            set: { if !$0 { shownModuleEngineOfferID = nil } }
        )) {
            if let shownModuleEngineOfferID {
                ModuleEngineOfferDetailView(pluginId: shownModuleEngineOfferID)
            }
        }
        .alert(String(localized: "Uninstall Plugin"), isPresented: $showUninstallAlert, presenting: pluginToUninstall) { plugin in
            Button(String(localized: "Uninstall"), role: .destructive) {
                do {
                    try registryService.uninstallPlugin(plugin.id, deleteData: true)
                } catch {
                    uninstallError = error.localizedDescription
                }
                pluginToUninstall = nil
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                pluginToUninstall = nil
            }
        } message: { plugin in
            Text(String(localized: "Are you sure you want to uninstall \(plugin.manifest.name)? This will remove the plugin and its data."))
        }
        .alert(
            String(localized: "Replace Legacy Plugin Bundle"),
            isPresented: .init(
                get: { pendingBoundaryUpgradePlugin != nil },
                set: {
                    if !$0 {
                        pendingBoundaryUpgradePlugin = nil
                        pendingBoundaryUpgradeNotice = nil
                    }
                }
            ),
            presenting: pendingBoundaryUpgradePlugin
        ) { plugin in
            Button(String(localized: "Replace"), role: .destructive) {
                pendingBoundaryUpgradePlugin = nil
                pendingBoundaryUpgradeNotice = nil
                Task {
                    let installed = await registryService.downloadAndInstall(plugin)
                    if installed {
                        completeSuccessfulInstall(pluginId: plugin.id, registryPlugin: plugin)
                    }
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                pendingBoundaryUpgradePlugin = nil
                pendingBoundaryUpgradeNotice = nil
            }
        } message: { plugin in
            Text(boundaryUpgradeMessage(for: plugin, notice: pendingBoundaryUpgradeNotice))
        }
        .alert(
            String(localized: "Remove Incompatible Plugin Bundle"),
            isPresented: .init(
                get: { incompatibleBundleToRemove != nil },
                set: { if !$0 { incompatibleBundleToRemove = nil } }
            ),
            presenting: incompatibleBundleToRemove
        ) { bundle in
            Button(String(localized: "Remove"), role: .destructive) {
                incompatibleBundleToRemove = nil
                do {
                    try registryService.removeIncompatibleExternalBundle(bundle)
                } catch {
                    incompatibleBundleRemovalError = error.localizedDescription
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                incompatibleBundleToRemove = nil
            }
        } message: { bundle in
            Text(String(localized: "Remove \(bundle.pluginName)? This will delete the incompatible plugin bundle, its stored data, and its credentials."))
        }
        .alert(String(localized: "Install Failed"), isPresented: .init(
            get: { installFromFileError != nil },
            set: { if !$0 { installFromFileError = nil } }
        )) {
            Button(String(localized: "OK")) { installFromFileError = nil }
        } message: {
            if let error = installFromFileError {
                Text(error)
            }
        }
        .alert(String(localized: "Uninstall Failed"), isPresented: .init(
            get: { uninstallError != nil },
            set: { if !$0 { uninstallError = nil } }
        )) {
            Button(String(localized: "OK")) { uninstallError = nil }
        } message: {
            if let error = uninstallError {
                Text(error)
            }
        }
        .alert(String(localized: "Could Not Remove Plugin Bundle"), isPresented: .init(
            get: { incompatibleBundleRemovalError != nil },
            set: { if !$0 { incompatibleBundleRemovalError = nil } }
        )) {
            Button(String(localized: "OK")) { incompatibleBundleRemovalError = nil }
        } message: {
            if let error = incompatibleBundleRemovalError {
                Text(error)
            }
        }
        .alert(
            String(localized: "Some Plugins Could Not Be Updated"),
            isPresented: .init(
                get: { !bulkUpdateFailures.isEmpty },
                set: { if !$0 { bulkUpdateFailures = [] } }
            )
        ) {
            if pluginUpdatesAwaitRestart {
                Button(String(localized: "Restart Now")) { restartAfterBulkUpdateFailures() }
            }
            Button(String(localized: "OK"), role: .cancel) { bulkUpdateFailures = [] }
        } message: {
            Text(bulkUpdateFailureMessage)
        }
        .pluginUpdateRestartConfirmation(isPresented: $confirmsBulkUpdateRestart)
    }

    // MARK: - Header

    private var integrationsHeader: some View {
        SettingsPageHeader(
            localizedAppText("Discover plugins", de: "Plugins entdecken"),
            summary: integrationSummaryText
        ) {
            ViewThatFits(in: .horizontal) {
                integrationHeaderActions(showLabels: true)
                integrationHeaderActions(showLabels: false)
            }
        }
    }

    private func integrationHeaderActions(showLabels: Bool) -> some View {
        HStack(spacing: showLabels ? 12 : 8) {
            if registryService.availableUpdatesCount > 0 || registryService.isBulkUpdating {
                bulkUpdateControl
            }

            #if !APPSTORE
            Button {
                pluginManager.openPluginsFolder()
            } label: {
                if showLabels {
                    Label(String(localized: "Open Plugins Folder"), systemImage: "folder")
                } else {
                    Image(systemName: "folder")
                }
            }
            .help(String(localized: "Open Plugins Folder"))
            .accessibilityLabel(String(localized: "Open Plugins Folder"))

            Button {
                installFromFile()
            } label: {
                if showLabels {
                    Label(localizedAppText("Install Plugin", de: "Plugin installieren"), systemImage: "plus")
                } else {
                    Image(systemName: "plus")
                }
            }
            .help(String(localized: "Install from File..."))
            .accessibilityLabel(String(localized: "Install from File..."))
            .disabled(registryService.isBulkUpdating)
            #endif
        }
    }

    @ViewBuilder
    private var bulkUpdateControl: some View {
        if let progress = registryService.bulkUpdateProgress {
            HStack(spacing: 8) {
                ProgressView(value: Double(progress.completed), total: Double(progress.total))
                    .frame(width: 72)
                Text(String(localized: "Updating \(progress.completed) of \(progress.total)..."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine)
        } else {
            Button {
                startBulkUpdate()
            } label: {
                Label(String(localized: "Update All and Restart"), systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(.borderedProminent)
            .disabled(registryService.hasInstallInProgress)
        }
    }

    private var integrationSummaryText: String {
        let installed = pluginManager.loadedPlugins.count
        let updates = registryService.availableUpdatesCount
        let available = availablePlugins.count
        if updates > 0 {
            return localizedAppText(
                "\(installed) installed · \(updates) updates · \(available) available",
                de: "\(installed) installiert · \(updates) Updates · \(available) verfügbar",
                ja: "\(installed)件インストール済み · \(updates)件の更新 · \(available)件利用可能",
                es: "\(installed) instalados · \(updates) actualizaciones · \(available) disponibles",
                ru: "Установлено: \(installed) · Обновлений: \(updates) · Доступно: \(available)"
            )
        }
        return localizedAppText(
            "\(installed) installed · \(available) available",
            de: "\(installed) installiert · \(available) verfügbar",
            ja: "\(installed)件インストール済み · \(available)件利用可能",
            es: "\(installed) instalados · \(available) disponibles",
            ru: "Установлено: \(installed) · Доступно: \(available)"
        )
    }

    // MARK: - Installed Tab

    private func categoriesForPlugin(_ plugin: LoadedPlugin, registryPlugin: RegistryPlugin?) -> [PluginCategory] {
        let declaredCategories = categories(
            from: registryPlugin?.categories ?? plugin.manifest.resolvedCategoryIdentifiers
        )
        let inferredCategories = inferredCategories(for: plugin)

        return displayCategories(declaredCategories + inferredCategories)
    }

    private func categories(from identifiers: [String]) -> [PluginCategory] {
        DiscoverPluginFilter.categories(from: identifiers)
    }

    private func displayCategories(_ categories: [PluginCategory]) -> [PluginCategory] {
        DiscoverPluginFilter.displayCategories(categories)
    }

    private func inferredCategories(for plugin: LoadedPlugin) -> [PluginCategory] {
        var categories: [PluginCategory] = []
        if plugin.instance is any TranscriptionEnginePlugin { categories.append(.transcription) }
        if plugin.instance is any TTSProviderPlugin { categories.append(.tts) }
        if plugin.instance is any LLMProviderPlugin { categories.append(.llm) }
        if plugin.instance is any PostProcessorPlugin { categories.append(.postProcessor) }
        if plugin.instance is any FileJobAutomationPlugin { categories.append(.fileAutomation) }
        if plugin.instance is any ActionPlugin { categories.append(.action) }
        if plugin.instance is any MemoryStoragePlugin { categories.append(.memory) }
        return categories
    }

    private func resolvedHosting(for plugin: LoadedPlugin, registryPlugin: RegistryPlugin?) -> PluginHosting {
        if let hosting = registryPlugin?.hosting {
            return hosting
        }
        if let hosting = plugin.manifest.hosting {
            return hosting
        }
        let requiresAPIKey = registryPlugin?.requiresAPIKey == true || plugin.manifest.requiresAPIKey == true
        return PluginHosting.fallback(requiresAPIKey: requiresAPIKey)
    }

    private func integrationSource(for plugin: LoadedPlugin, registryPlugin: RegistryPlugin?) -> IntegrationPluginSource {
        if plugin.isBundled {
            return .builtIn
        }
        if registryPlugin?.source == .community {
            return .community
        }
        if registryPlugin != nil {
            return .official
        }
        return .manual
    }

    private func integrationSource(for plugin: RegistryPlugin) -> IntegrationPluginSource {
        plugin.source == .community ? .community : .official
    }

    private func resolvedPluginDetailURLString(for plugin: RegistryPlugin) -> String? {
        pluginDetailURLString(pluginId: plugin.id, registryDetailsURL: plugin.detailsURL)
    }

    private func installedPluginRow(_ plugin: LoadedPlugin) -> some View {
        let registryPlugin = registryService.registry.first(where: { $0.id == plugin.id })
        return InstalledPluginRow(
            plugin: plugin,
            installInfo: registryService.installInfo(for: plugin.id),
            installState: registryService.installStates[plugin.id],
            externalNotice: pluginManager.externalBundleNotice(
                for: plugin.id,
                registryPlugin: registryPlugin
            ),
            registryPlugin: registryPlugin,
            onReplace: {
                if let registryPlugin = registryService.registry.first(where: { $0.id == plugin.id }) {
                    startInstall(registryPlugin)
                }
            }
        )
        .disabled(registryService.isBulkUpdating)
    }

    @ViewBuilder
    private func installedPluginPage(pluginId: String) -> some View {
        if let plugin = pluginManager.loadedPlugins.first(where: { $0.id == pluginId }) {
            let layout = plugin.instance as? any PluginSettingsWindowLayoutProviding
            let settingsView = plugin.supportsSettingsWindow ? plugin.instance.settingsView : nil

            VStack(spacing: 0) {
                installedPluginHeader(plugin)

                Divider()

                if let moduleEngine = plugin.moduleEngineAdapter, let settingsView, plugin.isEnabled {
                    // The engine's own settings replace the app's model list and status row.
                    ScrollView {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionSpacing) {
                            ModuleEngineStatusView(adapter: moduleEngine)
                            installedPluginSettings(settingsView, for: plugin)
                        }
                        .padding(SettingsLayoutMetrics.pagePadding)
                    }
                } else if settingsView == nil || !plugin.isEnabled {
                    VStack(alignment: .leading, spacing: 0) {
                        if let moduleEngine = plugin.moduleEngineAdapter {
                            ModuleEngineStatusView(adapter: moduleEngine, showsSummary: false)
                                .padding(.bottom, SettingsLayoutMetrics.sectionSpacing)
                        }
                        installedPluginRow(plugin)
                        installedPluginPlaceholder(plugin)
                    }
                    .padding(SettingsLayoutMetrics.pagePadding)
                } else if let settingsView, layout?.settingsViewManagesScrolling == true {
                    VStack(alignment: .leading, spacing: 0) {
                        installedPluginRow(plugin)
                        installedPluginSettings(settingsView, for: plugin)
                            .frame(maxHeight: .infinity, alignment: .topLeading)
                    }
                    .padding(SettingsLayoutMetrics.pagePadding)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            installedPluginRow(plugin)
                            if let settingsView {
                                installedPluginSettings(settingsView, for: plugin)
                            }
                        }
                        .padding(SettingsLayoutMetrics.pagePadding)
                    }
                }
            }
            .task {
                await registryService.fetchRegistry()
            }
        } else {
            ContentUnavailableView(
                String(localized: "Integration Unavailable"),
                systemImage: "puzzlepiece.extension"
            )
        }
    }

    /// Logo, name and badges share one bar with the actions, so the settings start right below.
    private func installedPluginHeader(_ plugin: LoadedPlugin) -> some View {
        let registryPlugin = registryService.registry.first(where: { $0.id == plugin.id })
        let source = integrationSource(for: plugin, registryPlugin: registryPlugin)
        let hosting = resolvedHosting(for: plugin, registryPlugin: registryPlugin)
        let categories = categoriesForPlugin(plugin, registryPlugin: registryPlugin)

        return HStack(alignment: .center, spacing: 12) {
            IntegrationIcon(
                systemName: registryPlugin?.iconSystemName ?? plugin.manifest.iconSystemName ?? "puzzlepiece.extension",
                tint: source.tint,
                imageURL: validatedHTTPSURL(registryPlugin?.iconURL)
                    ?? validatedHTTPSURL(plugin.manifest.iconURL)
                    ?? plugin.iconResourceURL,
                darkImageURL: validatedHTTPSURL(registryPlugin?.iconDarkURL)
                    ?? validatedHTTPSURL(plugin.manifest.iconDarkURL),
                customIcon: plugin.moduleEngineAdapter?.makeIcon()
            )

            // When space runs out, the secondary actions lose their titles first. Then the category
            // badges give way, since the engine and workflow buttons name those roles themselves, then
            // version and author, and only then do these two buttons fall back to icons.
            ViewThatFits(in: .horizontal) {
                installedPluginHeaderBar(
                    plugin,
                    badges: PluginBadgeLine(source: source, hosting: hosting, categories: categories),
                    compactSecondary: false,
                    compactRoles: false
                )
                ForEach(Array(stride(from: categories.count, through: 0, by: -1)), id: \.self) { count in
                    installedPluginHeaderBar(
                        plugin,
                        badges: PluginBadgeLine(source: source, hosting: hosting, categories: Array(categories.prefix(count))),
                        compactSecondary: true,
                        compactRoles: false
                    )
                }
                installedPluginHeaderBar(
                    plugin,
                    showsSummary: false,
                    badges: PluginBadgeLine(source: source, hosting: hosting, categories: []),
                    compactSecondary: true,
                    compactRoles: false
                )
                installedPluginHeaderBar(
                    plugin,
                    // Category badges give way before the name or the actions get cut off.
                    badges: ViewThatFits(in: .horizontal) {
                        ForEach(Array(stride(from: categories.count, through: 0, by: -1)), id: \.self) { count in
                            PluginBadgeLine(
                                source: source,
                                hosting: hosting,
                                categories: Array(categories.prefix(count))
                            )
                        }
                    },
                    compactSecondary: true,
                    compactRoles: true
                )
            }
        }
        .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if #available(macOS 27, *) {
                Color.clear
            } else {
                Rectangle()
                    .fill(.bar)
            }
        }
    }

    /// Fills the page of a plugin that has no settings to show: a disabled plugin gets a
    /// prominent way to enable it, an enabled one says that there is nothing to configure.
    private func installedPluginPlaceholder(_ plugin: LoadedPlugin) -> some View {
        let registryPlugin = registryService.registry.first(where: { $0.id == plugin.id })
        let restartRequired = registryService.installStates[plugin.id]?.requiresRestart == true

        return VStack(spacing: 14) {
            Image(systemName: plugin.isEnabled ? "checkmark.circle" : "power.circle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(plugin.isEnabled
                ? localizedAppText("This plugin has no settings.", de: "Dieses Plugin hat keine Einstellungen.", ja: "このプラグインには設定がありません。")
                : localizedAppText("This plugin is disabled.", de: "Dieses Plugin ist deaktiviert.", ja: "このプラグインは無効です。"))
                .font(.title3.weight(.semibold))

            if let description = plugin.moduleEngineAdapter.map({ ModuleEngineOffers.summary(of: $0.snapshot) })
                ?? registryPlugin?.localizedDescription {
                Text(description)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            if !plugin.isEnabled {
                let policyRefusal = pluginManager.policyRefusals[plugin.id]
                Button {
                    PluginManager.shared.setPluginEnabled(plugin.id, enabled: true)
                } label: {
                    Text(localizedAppText("Enable", de: "Aktivieren", ja: "有効にする"))
                        .frame(minWidth: 140)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(restartRequired || registryService.isBulkUpdating || policyRefusal != nil)
                .managedLockAccessibilityHint(isLocked: policyRefusal != nil, reason: policyRefusal)
                .padding(.top, 4)

                if let policyRefusal {
                    ManagedByOrganizationLabel(text: policyRefusal)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                }

                if !plugin.isBundled {
                    Button(role: .destructive) {
                        pluginToUninstall = plugin
                        showUninstallAlert = true
                    } label: {
                        Label(String(localized: "Uninstall"), systemImage: "trash")
                            .frame(minWidth: 140)
                    }
                    .controlSize(.large)
                    .disabled(registryService.isBulkUpdating)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func installedPluginSummary(_ plugin: LoadedPlugin) -> String {
        let version = "v\(plugin.manifest.version)"
        guard let author = plugin.manifest.author, !author.isEmpty else { return version }
        return "\(version) · \(author)"
    }

    private func installedPluginSummaryAccessibilityLabel(_ plugin: LoadedPlugin) -> String {
        let version = pluginVersionAccessibilityLabel(plugin.manifest.version)
        guard let author = plugin.manifest.author, !author.isEmpty else { return version }
        return "\(version), \(pluginAuthorAccessibilityLabel(author))"
    }

    /// Name, badges and actions of the header in one of its widths.
    private func installedPluginHeaderBar(
        _ plugin: LoadedPlugin,
        showsSummary: Bool = true,
        badges: some View,
        compactSecondary: Bool,
        compactRoles: Bool
    ) -> some View {
        HStack(alignment: .center, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(plugin.manifest.name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    // A module's engine is part of the app; the app's version says nothing about it.
                    if showsSummary, plugin.origin != .module {
                        Text(installedPluginSummary(plugin))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .accessibilityLabel(installedPluginSummaryAccessibilityLabel(plugin))
                    }
                }

                badges
            }
            .layoutPriority(1)

            Spacer(minLength: 24)

            installedPluginActionRow(plugin, compactSecondary: compactSecondary, compactRoles: compactRoles)
                .controlSize(.small)
        }
    }

    private func installedPluginActionRow(
        _ plugin: LoadedPlugin,
        compactSecondary: Bool,
        compactRoles: Bool
    ) -> some View {
        let registryPlugin = registryService.registry.first(where: { $0.id == plugin.id })
        let restartRequired = registryService.installStates[plugin.id]?.requiresRestart == true
        let detailsURL = validatedExternalURL(pluginDetailURLString(
            pluginId: plugin.id,
            registryDetailsURL: registryPlugin?.detailsURL,
            manifestDetailsURL: plugin.manifest.detailsURL
        ))
        let homepageURL = validatedExternalURL(registryPlugin?.homepageURL ?? plugin.manifest.homepageURL)

        let detailsTitle = localizedAppText("Details", de: "Details")
        let homepageTitle = localizedAppText("Homepage", de: "Homepage")
        let uninstallTitle = String(localized: "Uninstall")

        return HStack(spacing: 8) {
            if installedPluginOffersUpdate(plugin, registryPlugin: registryPlugin) {
                Button {
                    if let registryPlugin { startInstall(registryPlugin) }
                } label: {
                    Label(String(localized: "Update"), systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(String(localized: "Update \(plugin.manifest.name)"))
            }

            if plugin.isEnabled {
                installedPluginEngineControl(plugin, compact: compactRoles)
                // Dictation and workflows each get their own button, so choosing one never changes the other.
                if let llmProvider = plugin.instance as? any LLMProviderPlugin {
                    InstalledPluginWorkflowLLMControl(provider: llmProvider, compact: compactRoles)
                }
            }

            if let detailsURL {
                Button {
                    NSWorkspace.shared.open(detailsURL)
                } label: {
                    installedPluginActionLabel(detailsTitle, systemImage: "arrow.up.right.square", compact: compactSecondary)
                }
                .help(detailsTitle)
            }

            if let homepageURL {
                Button {
                    NSWorkspace.shared.open(homepageURL)
                } label: {
                    installedPluginActionLabel(homepageTitle, systemImage: "globe", compact: compactSecondary)
                }
                .help(homepageTitle)
            }

            // A disabled plugin offers both in the middle of its page instead.
            if plugin.isEnabled, !plugin.isBundled {
                Button(role: .destructive) {
                    pluginToUninstall = plugin
                    showUninstallAlert = true
                } label: {
                    installedPluginActionLabel(uninstallTitle, systemImage: "trash", compact: compactSecondary)
                }
                .help(uninstallTitle)
            }

            if plugin.isEnabled {
                Button(localizedAppText("Disable", de: "Deaktivieren", ja: "無効にする")) {
                    PluginManager.shared.setPluginEnabled(plugin.id, enabled: false)
                }
                .disabled(restartRequired)
            }
        }
        .fixedSize()
        .disabled(registryService.isBulkUpdating)
    }

    /// True while an update waits and nothing else, such as a running install or
    /// the replacement of an incompatible bundle, takes its place.
    private func installedPluginOffersUpdate(_ plugin: LoadedPlugin, registryPlugin: RegistryPlugin?) -> Bool {
        let installInfo = registryService.installInfo(for: plugin.id)
        let installState = registryService.installStates[plugin.id]
        guard case .updateAvailable = installInfo, installState == nil else { return false }
        return !PluginRegistryService.canReplaceIncompatibleExternalBundle(
            registryPlugin: registryPlugin,
            installInfo: installInfo,
            installState: installState,
            externalNotice: pluginManager.externalBundleNotice(for: plugin.id, registryPlugin: registryPlugin)
        )
    }

    @ViewBuilder
    private func installedPluginActionLabel(_ title: String, systemImage: String, compact: Bool) -> some View {
        if compact {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: systemImage)
        }
    }

    /// Lets a transcription plugin become the dictation engine without a detour through
    /// the dictation settings, and shows when it already is.
    @ViewBuilder
    private func installedPluginEngineControl(_ plugin: LoadedPlugin, compact: Bool) -> some View {
        let providerIds = pluginManager.transcriptionProviderIds(exposedBy: plugin.instance)
        let activeTitle = localizedAppText("Active for speech to text", de: "Aktiv für Spracherkennung", ja: "音声認識で使用中")
        let useTitle = localizedAppText("Use for speech to text", de: "Für Spracherkennung verwenden", ja: "音声認識に使用")
        if let selectedProviderId = modelManager.selectedProviderId, providerIds.contains(selectedProviderId) {
            installedPluginActionLabel(activeTitle, systemImage: "checkmark.circle.fill", compact: compact)
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
                .help(activeTitle)
        } else if let engine = plugin.instance as? any TranscriptionEnginePlugin {
            Button {
                modelManager.selectProvider(engine.providerId)
            } label: {
                installedPluginActionLabel(useTitle, systemImage: "waveform", compact: compact)
            }
            .disabled(!modelManager.canPrepareForTranscription(engine))
            .help(localizedAppText(
                "Use this plugin for dictation. Your workflows keep their LLM. Set it up first if the button is disabled.",
                de: "Verwende dieses Plugin fürs Diktat. Deine Workflows behalten ihr LLM. Richte es zuerst ein, falls der Button deaktiviert ist.",
                ja: "このプラグインを音声入力に使用します。ワークフローのLLMは変わりません。ボタンが無効な場合は先に設定してください。"
            ))
        }
    }

    private func installedPluginSettings(_ settingsView: AnyView, for plugin: LoadedPlugin) -> some View {
        let registryPlugin = registryService.registry.first(where: { $0.id == plugin.id })
        let apiKeyPageURL = PluginAPIKeyPage.url(
            pluginId: plugin.id,
            requiresAPIKey: registryPlugin?.requiresAPIKey == true || plugin.manifest.requiresAPIKey == true,
            registryDetailsURL: registryPlugin?.detailsURL,
            manifestDetailsURL: plugin.manifest.detailsURL
        )

        return VStack(alignment: .leading, spacing: 0) {
            // The key field belongs to the plugin's own view and comes first there, so the top of
            // the card is as close as the app gets without depending on any plugin's layout.
            if let apiKeyPageURL {
                PluginAPIKeyPageRow(pluginId: plugin.id, pluginName: plugin.manifest.name, url: apiKeyPageURL)
                Divider()
            }

            settingsView
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background {
            integrationGroupedSurface(cornerRadius: 14)
        }
    }

    @ViewBuilder
    private var incompatibleBundleRows: some View {
        ForEach(pluginManager.incompatibleExternalBundles.values.sorted { $0.pluginName < $1.pluginName }, id: \.bundleURL) { bundle in
            IncompatibleBundleRow(
                bundle: bundle,
                onRemove: {
                    incompatibleBundleToRemove = bundle
                }
            )
            .background {
                integrationGroupedSurface(cornerRadius: 14)
            }
        }
    }

    // MARK: - Available Tab

    private var availablePlugins: [RegistryPlugin] {
        // Without Premium, Premium-only plugins are offered only where purchase prompts may show.
        let offersPremiumOnly = registryService.canDownloadPremiumPlugins
            || !ManagedPromptPolicy.suppressesOptionalPrompts(managedPolicyService.current)
        return registryService.registry.filter { registryPlugin in
            if registryPlugin.isPremiumOnly, !offersPremiumOnly { return false }
            let info = registryService.installInfo(for: registryPlugin.id)
            if case .notInstalled = info { return true }
            return false
        }
    }

    private var discoverFilter: DiscoverPluginFilter {
        DiscoverPluginFilter(
            includeCommunityPlugins: includeCommunityPlugins,
            hosting: discoverHostingFilter,
            capabilities: selectedCapabilityFilters
        )
    }

    private var discoverCapabilityOptions: [PluginCategory] {
        var presentCategories = Set(discoverFilter.scoped(availablePlugins).flatMap { plugin in
            displayCategories(categories(from: plugin.categories))
        })
        // The engine offers are transcription engines, also while the catalog is empty.
        if discoverHostingFilter.includes(.local), !moduleEngineOffers.isEmpty {
            presentCategories.insert(.transcription)
        }
        return PluginCategory.allCases.filter { presentCategories.contains($0) }
    }

    private var filteredAvailablePlugins: [RegistryPlugin] {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return discoverFilter.apply(to: availablePlugins)
            .filter { plugin in
                guard !trimmedQuery.isEmpty else { return true }
                return plugin.name.localizedCaseInsensitiveContains(trimmedQuery)
                    || plugin.localizedDescription.localizedCaseInsensitiveContains(trimmedQuery)
                    || plugin.author.localizedCaseInsensitiveContains(trimmedQuery)
                    || plugin.category.localizedCaseInsensitiveContains(trimmedQuery)
                    || categories(from: plugin.categories).contains { category in
                        category.badgeTitle.localizedCaseInsensitiveContains(trimmedQuery)
                            || category.displayName.localizedCaseInsensitiveContains(trimmedQuery)
                            || category.rawValue.localizedCaseInsensitiveContains(trimmedQuery)
                    }
            }
            .sorted { lhs, rhs in
                switch discoverSort {
                case .popularity:
                    let lhsDownloads = lhs.downloadCount ?? 0
                    let rhsDownloads = rhs.downloadCount ?? 0
                    if lhsDownloads != rhsDownloads { return lhsDownloads > rhsDownloads }
                    return lhs.name.localizedCompare(rhs.name) == .orderedAscending
                case .name:
                    return lhs.name.localizedCompare(rhs.name) == .orderedAscending
                }
            }
    }

    /// The module engines that only lack Premium, before the filters and the search.
    private var moduleEngineOffers: [ModuleEngineOffer] {
        ModuleEngineOffers.offers(
            in: pluginManager.loadedPlugins,
            policyRefusals: pluginManager.policyRefusals,
            suppressesOptionalPrompts: ManagedPromptPolicy.suppressesOptionalPrompts(managedPolicyService.current)
        )
    }

    /// The module engines that only lack Premium and pass the filters and the search.
    private var filteredModuleEngineOffers: [ModuleEngineOffer] {
        guard discoverHostingFilter.includes(.local),
              selectedCapabilityFilters.isEmpty || selectedCapabilityFilters.contains(.transcription) else {
            return []
        }
        let categoryTitles = [PluginCategory.transcription.badgeTitle, PluginCategory.transcription.displayName]
        return moduleEngineOffers
            .filter { ModuleEngineOffers.matches($0, query: searchText, categoryTitles: categoryTitles) }
    }

    private var availableTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            // The App Store edition offers only the plugins inside the app.
            #if !APPSTORE
            discoverHero
            #endif
            discoverFilterBar

            switch registryService.fetchState {
            case .idle, .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .accessibilityLabel(localizedAppText(
                        "Loading plugins",
                        de: "Plugins werden geladen",
                        ja: "プラグインを読み込み中",
                        zh: "正在加载插件"
                    ))
                // The engine offers come from the app, not from the catalog.
                if !filteredModuleEngineOffers.isEmpty {
                    discoverPluginList(plugins: [])
                }
            case .error(let message):
                VStack(spacing: 8) {
                    Text(String(localized: "Failed to load plugins."))
                        .foregroundStyle(.secondary)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Button(String(localized: "Retry")) {
                        Task { await registryService.fetchRegistry(force: true) }
                    }
                    .accessibilityLabel(localizedAppText(
                        "Retry loading plugins",
                        de: "Laden der Plugins erneut versuchen",
                        ja: "プラグインの読み込みを再試行",
                        zh: "重试加载插件"
                    ))
                }
                .frame(maxWidth: .infinity, minHeight: 160)
                if !filteredModuleEngineOffers.isEmpty {
                    discoverPluginList(plugins: [])
                }
            case .loaded:
                if filteredAvailablePlugins.isEmpty && filteredModuleEngineOffers.isEmpty {
                    IntegrationEmptyState(
                        title: String(localized: "No available plugins match this search or filter."),
                        systemImage: "line.3.horizontal.decrease.circle"
                    )
                    .background {
                        integrationGroupedSurface(cornerRadius: 16)
                    }
                } else {
                    discoverPluginList(plugins: filteredAvailablePlugins)
                }
            }
        }
        .task {
            await registryService.fetchRegistry()
        }
        .onChange(of: includeCommunityPlugins) { _, _ in
            normalizeCapabilityFilters()
        }
        .onChange(of: discoverHostingFilter) { _, _ in
            normalizeCapabilityFilters()
        }
    }

    private var discoverFilterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                discoverSearchField

                discoverCapabilityMenu
                discoverHostingMenu
                discoverSortMenu
                #if !APPSTORE
                discoverCommunityToggle
                #endif
            }

            VStack(alignment: .leading, spacing: 8) {
                discoverSearchField

                HStack(spacing: 12) {
                    discoverCapabilityMenu
                    discoverHostingMenu
                    discoverSortMenu
                    #if !APPSTORE
                    discoverCommunityToggle
                    #endif
                }
            }
        }
    }

    private var discoverHero: some View {
        Button {
            openExternalURL(localizedTypeWhisperAddonsURLString())
        } label: {
            discoverHeroContent
        }
        .buttonStyle(.plain)
        .help(localizedAppText("Open TypeWhisper add-ons website", de: "TypeWhisper-Add-ons-Webseite öffnen"))
        .accessibilityLabel(localizedAppText("Open TypeWhisper add-ons website", de: "TypeWhisper-Add-ons-Webseite öffnen"))
    }

    private var discoverHeroContent: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                discoverHeroImage(width: 44, height: 32)

                discoverHeroCompactCopy

                Spacer(minLength: 12)

                discoverHeroCompactLink
            }

            VStack(alignment: .leading, spacing: 8) {
                discoverHeroCompactCopy
                discoverHeroCompactLink
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(nsColor: .controlBackgroundColor),
                            Color.blue.opacity(0.06),
                            Color.purple.opacity(0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.blue.opacity(0.16), lineWidth: 1)
                )
        }
    }

    private var discoverHeroCompactCopy: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(localizedAppText("Browse plugin catalog", de: "Plugin-Katalog durchsuchen"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            Text(localizedAppText(
                "Browse add-ons on the TypeWhisper website and install them directly here.",
                de: "Durchsuche Add-ons auf der TypeWhisper-Webseite und installiere sie direkt hier."
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
    }

    private var discoverHeroCompactLink: some View {
        Label(localizedAppText("Open online catalog", de: "Online-Katalog öffnen"), systemImage: "arrow.up.right.square")
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private func discoverHeroCopy(
        title: String,
        subtitle: String,
        actionTitle: String,
        actionSystemImage: String,
        titleFont: Font = .title2.weight(.semibold),
        subtitleFont: Font = .callout,
        actionFont: Font = .callout.weight(.semibold)
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(titleFont)
                .foregroundStyle(.primary)

            Text(subtitle)
                .font(subtitleFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Label(actionTitle, systemImage: actionSystemImage)
                .labelStyle(.titleAndIcon)
                .font(actionFont)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor)
                }
                .foregroundStyle(.white)
        }
    }

    private func discoverHeroImage(width: CGFloat, height: CGFloat) -> some View {
        Image("IntegrationsHeroPuzzle")
            .resizable()
            .scaledToFit()
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }

    /// The filter menus use toggles and pickers, so the selection is a checked menu
    /// item that VoiceOver reads as such, not a checkmark image in place of the icon.
    private var discoverCapabilityMenu: some View {
        Menu {
            Toggle(
                localizedAppText("All functions", de: "Alle Funktionen"),
                systemImage: "line.3.horizontal.decrease.circle",
                isOn: allCapabilitiesSelected
            )

            if !discoverCapabilityOptions.isEmpty {
                Divider()

                ForEach(discoverCapabilityOptions, id: \.self) { category in
                    Toggle(
                        category.badgeTitle,
                        systemImage: category.iconSystemName,
                        isOn: capabilityFilterSelected(category)
                    )
                }
            }
        } label: {
            discoverMenuLabel(capabilityFilterTitle, systemImage: "line.3.horizontal.decrease.circle")
                .accessibilityLabel(Self.capabilityFilterAccessibilityLabel)
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .help(Self.capabilityFilterAccessibilityLabel)
        .accessibilityValue(capabilityFilterTitle)
    }

    /// The icon stays out of the accessibility tree, so VoiceOver reads only the menu's purpose and value.
    private func discoverMenuLabel(_ title: String, systemImage: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .accessibilityHidden(true)
        }
        .font(.caption.weight(.medium))
    }

    private static var capabilityFilterAccessibilityLabel: String {
        localizedAppText("Filter by function", de: "Nach Funktion filtern", ja: "機能で絞り込む", zh: "按功能筛选")
    }

    private static var hostingFilterAccessibilityLabel: String {
        localizedAppText(
            "Filter by local or cloud",
            de: "Nach lokal oder Cloud filtern",
            ja: "ローカルまたはクラウドで絞り込む",
            zh: "按本地或云端筛选"
        )
    }

    private static var sortAccessibilityLabel: String {
        localizedAppText("Sort by", de: "Sortieren nach", ja: "並べ替え", zh: "排序方式")
    }

    private static var communityToggleAccessibilityLabel: String {
        localizedAppText(
            "Show community plugins",
            de: "Community-Plugins anzeigen",
            ja: "コミュニティプラグインを表示",
            zh: "显示社区插件"
        )
    }

    private var discoverHostingMenu: some View {
        Menu {
            Picker(Self.hostingFilterAccessibilityLabel, selection: $discoverHostingFilter) {
                Label(DiscoverHostingFilter.all.title, systemImage: DiscoverHostingFilter.all.systemImage)
                    .tag(DiscoverHostingFilter.all)

                Divider()

                ForEach([DiscoverHostingFilter.local, .cloud], id: \.self) { hosting in
                    Label(hosting.title, systemImage: hosting.systemImage)
                        .tag(hosting)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            discoverMenuLabel(discoverHostingFilter.title, systemImage: discoverHostingFilter.systemImage)
                .accessibilityLabel(Self.hostingFilterAccessibilityLabel)
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .help(Self.hostingFilterAccessibilityLabel)
        .accessibilityValue(discoverHostingFilter.title)
    }

    private var discoverSortMenu: some View {
        Menu {
            Picker(Self.sortAccessibilityLabel, selection: $discoverSort) {
                ForEach(DiscoverSort.allCases, id: \.self) { sort in
                    Label(sort.title, systemImage: "arrow.up.arrow.down")
                        .tag(sort)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            discoverMenuLabel(discoverSort.title, systemImage: "arrow.up.arrow.down")
                .accessibilityLabel(Self.sortAccessibilityLabel)
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .help(Self.sortAccessibilityLabel)
        .accessibilityValue(discoverSort.title)
    }

    private var discoverCommunityToggle: some View {
        Toggle(isOn: $includeCommunityPlugins) {
            Label(String(localized: "Community"), systemImage: "person.2")
                .font(.caption.weight(.medium))
        }
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .fixedSize()
        .help(Self.communityToggleAccessibilityLabel)
        .accessibilityLabel(Self.communityToggleAccessibilityLabel)
    }

    private var capabilityFilterTitle: String {
        if selectedCapabilityFilters.isEmpty {
            return localizedAppText("All functions", de: "Alle Funktionen")
        }

        let selected = PluginCategory.allCases.filter { selectedCapabilityFilters.contains($0) }
        if selected.count == 1, let category = selected.first {
            return category.badgeTitle
        }

        return localizedAppText(
            "\(selected.count) functions",
            de: "\(selected.count) Funktionen",
            ja: "\(selected.count)件の機能",
            es: "\(selected.count) funciones",
            ru: "Функций: \(selected.count)"
        )
    }

    /// Checked while no function is selected. Choosing it clears the selection;
    /// unchecking it directly does nothing, as the empty selection is "all".
    private var allCapabilitiesSelected: Binding<Bool> {
        Binding(
            get: { selectedCapabilityFilters.isEmpty },
            set: { isOn in
                if isOn {
                    selectedCapabilityFilters.removeAll()
                }
            }
        )
    }

    private func capabilityFilterSelected(_ category: PluginCategory) -> Binding<Bool> {
        Binding(
            get: { selectedCapabilityFilters.contains(category) },
            set: { isOn in
                if isOn {
                    selectedCapabilityFilters.insert(category)
                } else {
                    selectedCapabilityFilters.remove(category)
                }
            }
        )
    }

    private func normalizeCapabilityFilters() {
        let availableCategories = Set(discoverCapabilityOptions)
        selectedCapabilityFilters = selectedCapabilityFilters.intersection(availableCategories)
    }

    private var discoverSearchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(
                localizedAppText(
                    "Search plugins, providers, or features",
                    de: "Plugins, Anbieter oder Funktionen suchen"
                ),
                text: $searchText
            )
                .textFieldStyle(.plain)
                .accessibilityLabel(localizedAppText(
                    "Search plugins",
                    de: "Plugins durchsuchen",
                    ja: "プラグインを検索",
                    zh: "搜索插件"
                ))
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Clear search"))
                .accessibilityLabel(String(localized: "Clear search"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        }
    }

    /// The catalog's `plugins` with the engine offers among them.
    private func discoverPluginList(plugins: [RegistryPlugin]) -> some View {
        LazyVStack(spacing: 12) {
            ForEach(ModuleEngineOffers.merge(filteredModuleEngineOffers, into: plugins, name: \.name)) { entry in
                switch entry {
                case .plugin(let plugin):
                    availablePluginRow(plugin)
                case .moduleEngine(let offer):
                    ModuleEngineOfferRow(
                        offer: offer,
                        icon: pluginManager.loadedPlugins.first { $0.id == offer.id }?.moduleEngineAdapter?.makeIcon(),
                        onOpenDetails: { shownModuleEngineOfferID = offer.id }
                    )
                    .background {
                        integrationGroupedSurface(cornerRadius: 14)
                    }
                }
            }
        }
    }

    private func availablePluginRow(_ plugin: RegistryPlugin) -> some View {
        let detailsURLString = resolvedPluginDetailURLString(for: plugin)
        return AvailablePluginRow(
            plugin: plugin,
            categories: displayCategories(categories(from: plugin.categories)),
            source: integrationSource(for: plugin),
            installState: registryService.installStates[plugin.id],
            detailsURLString: detailsURLString,
            policyRefusal: PluginRegistryService.installRefusal(for: plugin, policy: pluginManager.providerPolicy),
            premiumAccess: plugin.isPremiumOnly
                ? (registryService.canDownloadPremiumPlugins ? .granted : .missing)
                : nil,
            onInstall: {
                startInstall(plugin)
            },
            onShowPremium: {
                SettingsNavigationCoordinator.shared.navigate(to: .premium)
            },
            onOpenDetails: {
                openExternalURL(detailsURLString)
            }
        )
        .disabled(registryService.isBulkUpdating)
        .background {
            integrationGroupedSurface(cornerRadius: 14)
        }
    }

    // MARK: - Install from File

    private func installFromFile() {
        guard !registryService.isBulkUpdating else { return }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.bundle, .zip]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "Select a plugin bundle or ZIP file to install.")

        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            do {
                let manifest = try await registryService.installFromFile(url)
                completeSuccessfulInstall(pluginId: manifest.id, registryPlugin: nil)
            } catch {
                installFromFileError = error.localizedDescription
            }
        }
    }

    private func startInstall(_ plugin: RegistryPlugin) {
        guard !registryService.isBulkUpdating else { return }

        if let notice = pluginManager.externalBundleNotice(for: plugin.id, registryPlugin: plugin),
           notice.requiresConfirmation {
            pendingBoundaryUpgradePlugin = plugin
            pendingBoundaryUpgradeNotice = notice
            return
        }

        Task {
            let installed = await registryService.downloadAndInstall(plugin)
            if installed {
                completeSuccessfulInstall(pluginId: plugin.id, registryPlugin: plugin)
            }
        }
    }

    private func startBulkUpdate() {
        guard !registryService.isBulkUpdating, !registryService.hasInstallInProgress else { return }

        Task {
            let result = await registryService.updateAllAvailablePlugins()
            if result.shouldRelaunch {
                // A recording may have started while the updates downloaded.
                confirmsBulkUpdateRestart = !PluginUpdateRestart.restartIfIdle()
            } else if !result.failures.isEmpty {
                bulkUpdateFailures = result.failures
            }
        }
    }

    private var bulkUpdateFailureMessage: String {
        let pluginNames = bulkUpdateFailures.map(\.pluginName).joined(separator: ", ")
        // Update All restarts only when every update succeeded, so the others still wait.
        let waitingNames = pluginNamesAwaitingRestart
        if !waitingNames.isEmpty {
            let waitingList = waitingNames.joined(separator: ", ")
            return String(
                localized: "These plugins could not be updated: \(pluginNames). Restart TypeWhisper to finish updating \(waitingList)."
            )
        }
        return String(
            localized: "These plugins could not be updated: \(pluginNames). Successful updates remain installed. TypeWhisper was not restarted."
        )
    }

    private var pluginUpdatesAwaitRestart: Bool {
        registryService.installStates.values.contains(where: \.requiresRestart)
    }

    private var pluginNamesAwaitingRestart: [String] {
        registryService.installStates
            .filter { $0.value.requiresRestart }
            .map { pluginId, _ in
                registryService.registry.first { $0.id == pluginId }?.name
                    ?? pluginManager.loadedPlugins.first { $0.id == pluginId }?.manifest.name
                    ?? pluginId
            }
            .sorted { $0.localizedCompare($1) == .orderedAscending }
    }

    private func restartAfterBulkUpdateFailures() {
        bulkUpdateFailures = []
        guard !PluginUpdateRestart.restartIfIdle() else { return }
        // The confirmation can only show once the failure alert has closed.
        Task { @MainActor in confirmsBulkUpdateRestart = true }
    }

    @MainActor
    private func completeSuccessfulInstall(pluginId: String, registryPlugin: RegistryPlugin?) {
        if registryService.installStates[pluginId]?.requiresRestart == true {
            // Restart Now waits on the plugin's page, which an install from a file starts away from.
            if focusedPluginId != pluginId {
                SettingsNavigationCoordinator.shared.navigate(to: .installedPlugin(pluginId: pluginId))
            }
            return
        }
        enableInstalledPluginIfNeeded(pluginId)

        guard let installedPlugin = pluginManager.loadedPlugins.first(where: { $0.id == pluginId }) else { return }

        // The install button disappears with the page change, so VoiceOver users hear the outcome instead.
        let name = installedPlugin.manifest.name
        ServiceContainer.shared.accessibilityAnnouncementService.announce(localizedAppText(
            "\(name) installed",
            de: "\(name) installiert",
            ja: "\(name)をインストールしました",
            zh: "已安装\(name)",
            es: "\(name) instalado",
            ru: "Установлено: \(name)"
        ))
        SettingsNavigationCoordinator.shared.navigate(to: .installedPlugin(pluginId: pluginId))
    }

    @MainActor
    private func enableInstalledPluginIfNeeded(_ pluginId: String) {
        guard let installedPlugin = pluginManager.loadedPlugins.first(where: { $0.id == pluginId }),
              !installedPlugin.isEnabled || !installedPlugin.isRuntimeLoaded else {
            return
        }

        PluginManager.shared.setPluginEnabled(pluginId, enabled: true)
    }

    private func openExternalURL(_ urlString: String?) {
        guard let url = validatedExternalURL(urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    private func boundaryUpgradeMessage(for plugin: RegistryPlugin, notice: ExternalBundleNotice?) -> String {
        switch notice {
        case .boundaryUpgradeRequired(let installedVersion, let availableVersion):
            return String(
                localized: "Installing \(plugin.name) \(availableVersion) will replace an older external plugin bundle (\(installedVersion)) that was kept for another TypeWhisper runtime. Older app versions may stop using that bundle after this replacement."
            )
        default:
            return String(
                localized: "Installing this plugin will replace an older external bundle that was kept for another TypeWhisper runtime. Older app versions may stop using that bundle after this replacement."
            )
        }
    }
}

// MARK: - Shared Components

private let typeWhisperAddonSlugsByPluginID: [String: String] = [
    "com.typewhisper.assemblyai": "assemblyai",
    "com.typewhisper.cartesia": "cartesia",
    "com.typewhisper.cerebras": "cerebras",
    "com.typewhisper.claude": "claude",
    "com.typewhisper.cloudflare-asr": "cloudflare-asr",
    "com.typewhisper.cohere": "cohere",
    "com.typewhisper.deepgram": "deepgram",
    "com.typewhisper.elevenlabs": "elevenlabs",
    "com.typewhisper.memory.file": "file-memory",
    "com.typewhisper.filler-words": "filler-words",
    "com.typewhisper.fireworks": "fireworks",
    "com.typewhisper.gemini": "gemini",
    "com.typewhisper.gigaam": "gigaam",
    "com.typewhisper.gemma4": "local-llm-mlx",
    "com.typewhisper.gladia": "gladia",
    "com.typewhisper.google-cloud-stt": "google-cloud-stt",
    "com.typewhisper.granite": "granite",
    "com.typewhisper.groq": "groq",
    "com.typewhisper.linear": "linear",
    "com.typewhisper.livetranscript": "live-transcript",
    "com.typewhisper.local-llm-llamacpp": "local-llm-llamacpp",
    "com.typewhisper.local-llm-mlx": "local-llm-mlx",
    "com.typewhisper.meta": "meta",
    "com.typewhisper.microsoft-ai": "microsoft-ai",
    "com.typewhisper.obsidian": "obsidian",
    "com.typewhisper.openai-compatible": "openai-compatible",
    "com.typewhisper.openai": "openai",
    "com.typewhisper.memory.openai-vector": "openai-vector-memory",
    "com.typewhisper.openrouter": "openrouter",
    "com.typewhisper.parakeet": "parakeet",
    "com.typewhisper.qwen3": "qwen3-asr",
    "com.typewhisper.reson8": "reson8",
    "com.typewhisper.script": "script-runner",
    "com.typewhisper.smallest-pulse": "smallest-pulse",
    "com.typewhisper.soniox": "soniox",
    "com.typewhisper.sov-transcribe": "sov-transcribe",
    "com.typewhisper.speechanalyzer": "apple-speech",
    "com.typewhisper.speechmatics": "speechmatics",
    "com.typewhisper.tts.supertonic": "supertonic",
    "com.typewhisper.vercel-ai-gateway": "vercel-ai-gateway",
    "com.typewhisper.voxtral": "voxtral",
    "com.typewhisper.webhook": "webhook",
    "com.typewhisper.whisperkit": "whisperkit",
    "com.typewhisper.xai": "xai-grok"
]

private let supportedTypeWhisperWebsiteLocalePathComponents: Set<String> = ["de", "en"]

private func localizedTypeWhisperAddonsURLString() -> String {
    "https://www.typewhisper.com/\(typeWhisperWebsiteLocalePathComponent())/addons/"
}

private func localizedTypeWhisperAddonURLString(slug: String) -> String {
    "https://www.typewhisper.com/\(typeWhisperWebsiteLocalePathComponent())/addons/\(slug)/"
}

private func typeWhisperWebsiteLocalePathComponent() -> String {
    let languageCode = preferredAppLanguageCode()
        .split(separator: "-")
        .first
        .map(String.init) ?? "en"
    return supportedTypeWhisperWebsiteLocalePathComponents.contains(languageCode) ? languageCode : "en"
}

private func localizedTypeWhisperAddonURLString(from urlString: String?) -> String? {
    typeWhisperAddonSlug(from: urlString).map(localizedTypeWhisperAddonURLString(slug:))
}

private func typeWhisperAddonSlug(from urlString: String?) -> String? {
    guard let url = validatedExternalURL(urlString),
          let host = url.host()?.lowercased(),
          host == "typewhisper.com" || host == "www.typewhisper.com" else {
        return nil
    }

    let components = url.pathComponents.filter { $0 != "/" }
    if components.count >= 2, components[0] == "addons" {
        return components[1]
    }
    if components.count >= 3,
       supportedTypeWhisperWebsiteLocalePathComponents.contains(components[0]),
       components[1] == "addons" {
        return components[2]
    }

    return nil
}

private func pluginDetailURLString(
    pluginId: String,
    registryDetailsURL: String?,
    manifestDetailsURL: String? = nil
) -> String? {
    if let slug = typeWhisperAddonSlugsByPluginID[pluginId] {
        return localizedTypeWhisperAddonURLString(slug: slug)
    }

    if let localizedRegistryDetailsURL = localizedTypeWhisperAddonURLString(from: registryDetailsURL) {
        return localizedRegistryDetailsURL
    }

    if validatedExternalURL(registryDetailsURL) != nil {
        return registryDetailsURL
    }

    if let localizedManifestDetailsURL = localizedTypeWhisperAddonURLString(from: manifestDetailsURL) {
        return localizedManifestDetailsURL
    }

    if validatedExternalURL(manifestDetailsURL) != nil {
        return manifestDetailsURL
    }

    return nil
}

/// The page on which a provider issues API keys. app.typewhisper.com forwards to it by add-on slug,
/// so a page that moves needs neither an app nor a plugin update.
enum PluginAPIKeyPage {
    /// They take a key from OpenAI, but their manifests do not say so: ChatGPT sign-in also works
    /// for one of them, and the other never declared it.
    private static let pluginIDsWithUndeclaredKey: Set<String> = [
        "com.typewhisper.memory.openai-vector",
        "com.typewhisper.openai"
    ]

    /// Their own settings already have this link right below the key field.
    static let pluginIDsWithOwnLink: Set<String> = [
        "com.typewhisper.cerebras",
        "com.typewhisper.openrouter",
        "com.typewhisper.vercel-ai-gateway"
    ]

    /// Nil for plugins without a key, without a TypeWhisper add-on page, or with a link of their own.
    static func url(
        pluginId: String,
        requiresAPIKey: Bool,
        registryDetailsURL: String?,
        manifestDetailsURL: String?
    ) -> URL? {
        guard requiresAPIKey || pluginIDsWithUndeclaredKey.contains(pluginId),
              !pluginIDsWithOwnLink.contains(pluginId),
              let slug = typeWhisperAddonSlugsByPluginID[pluginId]
                ?? typeWhisperAddonSlug(from: registryDetailsURL)
                ?? typeWhisperAddonSlug(from: manifestDetailsURL),
              slug.wholeMatch(of: /[a-z0-9-]+/) != nil else {
            return nil
        }
        return URL(string: "https://app.typewhisper.com/go/api-key/\(slug)")
    }
}

private struct PluginAPIKeyPageRow: View {
    let pluginId: String
    let pluginName: String
    let url: URL

    var body: some View {
        HStack(spacing: 12) {
            Text(localizedAppText(
                "Create or replace your key on the provider's website.",
                de: "Erstelle oder ersetze deinen Schlüssel auf der Website des Anbieters.",
                ja: "キーの作成や交換は、プロバイダーのウェブサイトで行います。",
                zh: "在服务商网站上创建或更换密钥。",
                es: "Crea o reemplaza tu clave en el sitio web del proveedor.",
                ru: "Создайте или замените ключ на сайте поставщика."
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            Link(destination: url) {
                Label(title, systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel("\(title), \(pluginName)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var title: String {
        // Google Cloud takes the JSON key of a service account and rejects plain API keys.
        if pluginId == "com.typewhisper.google-cloud-stt" {
            return localizedAppText(
                "Get Service Account Key",
                de: "Dienstkontoschlüssel erstellen",
                ja: "サービスアカウントキーを取得",
                zh: "获取服务账号密钥",
                es: "Obtener clave de cuenta de servicio",
                ru: "Получить ключ сервисного аккаунта"
            )
        }
        return localizedAppText(
            "Get API Key",
            de: "API-Schlüssel erstellen",
            ja: "APIキーを取得",
            zh: "获取 API 密钥",
            es: "Obtener clave de API",
            ru: "Получить ключ API"
        )
    }
}

private func integrationGroupedSurface(cornerRadius: CGFloat) -> some View {
    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(Color.black.opacity(0.05), lineWidth: 1)
        )
}

func validatedExternalURL(_ urlString: String?) -> URL? {
    guard let value = urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
          !value.isEmpty,
          let components = URLComponents(string: value),
          let scheme = components.scheme?.lowercased(),
          (scheme == "https" || scheme == "http"),
          components.host != nil,
          let url = components.url else {
        return nil
    }
    return url
}

func validatedHTTPSURL(_ urlString: String?) -> URL? {
    guard let url = validatedExternalURL(urlString),
          url.scheme?.lowercased() == "https" else {
        return nil
    }
    return url
}

private extension Array where Element: Hashable {
    func deduplicated() -> [Element] {
        var seen: Set<Element> = []
        return filter { seen.insert($0).inserted }
    }

    var nonEmpty: [Element]? {
        isEmpty ? nil : self
    }
}

/// "Version 1.2.0" instead of "v1.2.0", which VoiceOver reads letter by letter.
private func pluginVersionAccessibilityLabel(_ version: String) -> String {
    localizedAppText(
        "Version \(version)",
        de: "Version \(version)",
        ja: "バージョン \(version)",
        zh: "版本 \(version)",
        es: "Versión \(version)",
        ru: "Версия \(version)"
    )
}

private func pluginAuthorAccessibilityLabel(_ author: String) -> String {
    localizedAppText(
        "by \(author)",
        de: "von \(author)",
        ja: "作成者: \(author)",
        zh: "作者：\(author)",
        es: "de \(author)",
        ru: "Автор: \(author)"
    )
}

/// Puts a plugin's language model first in the global LLM fallbacks without a detour through the
/// workflow settings, and shows when workflows already use it first. The dictation engine stays.
private struct InstalledPluginWorkflowLLMControl: View {
    let provider: any LLMProviderPlugin
    let compact: Bool

    @ObservedObject private var promptProcessingService = ServiceContainer.shared.promptProcessingService
    @ObservedObject private var pluginManager = PluginManager.shared
    /// Plugins save their model choice without telling the host, so the control watches the
    /// defaults they write and redraws when the selected model or its readiness changes.
    @State private var observedModelSelection = ""

    private static let defaultsChanges = NotificationCenter.default
        .publisher(for: UserDefaults.didChangeNotification)
        .receive(on: DispatchQueue.main)

    var body: some View {
        // Reading the watched value ties a model change to a redraw.
        let _ = observedModelSelection
        let activeTitle = localizedAppText("Active for workflows", de: "Aktiv für Workflows", ja: "ワークフローで使用中")
        let useTitle = localizedAppText("Use for workflows", de: "Für Workflows verwenden", ja: "ワークフローに使用")
        let isLocked = promptProcessingService.isFallbackListLocked
        let lockReason = pluginManager.enforcedLlmResolution?.unavailableReason ?? ManagedByOrganizationLabel.defaultText

        Group {
            if promptProcessingService.isFirstLLMFallback(provider) {
                label(activeTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                    .help(isLocked ? lockReason : localizedAppText(
                        "Workflows without their own provider use the LLM model selected here first.",
                        de: "Workflows ohne eigenen Provider verwenden zuerst das hier gewählte LLM-Modell.",
                        ja: "独自のプロバイダを指定していないワークフローは、ここで選択したLLMモデルを最初に使用します。"
                    ))
            } else {
                Button {
                    promptProcessingService.makeFirstLLMFallback(for: provider)
                } label: {
                    label(useTitle)
                }
                .disabled(!promptProcessingService.canMakeFirstLLMFallback(provider))
                .help(isLocked ? lockReason : localizedAppText(
                    "Put this plugin with the LLM model selected here first in the global LLM fallbacks. Your dictation engine stays the same. Set it up first if the button is disabled.",
                    de: "Setzt dieses Plugin mit dem hier gewählten LLM-Modell an die erste Stelle der globalen LLM-Fallbacks. Deine Diktat-Engine bleibt gleich. Richte es zuerst ein, falls der Button deaktiviert ist.",
                    ja: "このプラグインとここで選択したLLMモデルを、グローバルLLMフォールバックの先頭に設定します。音声入力のエンジンは変わりません。ボタンが無効な場合は先に設定してください。"
                ))
                .managedLockAccessibilityHint(isLocked: isLocked, reason: lockReason)
            }
        }
        .onReceive(Self.defaultsChanges) { _ in
            let current = [
                promptProcessingService.modelSelectedInPlugin(provider) ?? "",
                String(promptProcessingService.canMakeFirstLLMFallback(provider)),
                String(promptProcessingService.isFirstLLMFallback(provider)),
            ].joined(separator: "\u{1F}")
            if current != observedModelSelection {
                observedModelSelection = current
            }
        }
    }

    @ViewBuilder
    private func label(_ title: String) -> some View {
        if compact {
            Label(title, systemImage: "point.3.connected.trianglepath.dotted")
                .labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: "point.3.connected.trianglepath.dotted")
        }
    }
}

private struct IntegrationEmptyState: View {
    let title: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
    }
}

private extension IntegrationPluginSource {
    /// Spells out what the short badge title means, e.g. "Manual" becomes "Manually installed plugin".
    var accessibilityTitle: String {
        switch self {
        case .builtIn:
            return localizedAppText("Built-in plugin", de: "Integriertes Plugin", ja: "内蔵プラグイン", zh: "内置插件")
        case .official:
            return localizedAppText("Marketplace plugin", de: "Marketplace-Plugin", ja: "マーケットプレイスのプラグイン", zh: "市场插件")
        case .community:
            return localizedAppText("Community plugin", de: "Community-Plugin", ja: "コミュニティプラグイン", zh: "社区插件")
        case .manual:
            return localizedAppText(
                "Manually installed plugin",
                de: "Manuell installiertes Plugin",
                ja: "手動でインストールしたプラグイン",
                zh: "手动安装的插件"
            )
        }
    }
}

private extension PluginHosting {
    var accessibilityTitle: String {
        if self == .cloud {
            return localizedAppText("Uses a cloud service", de: "Nutzt einen Cloud-Dienst", ja: "クラウドサービスを使用", zh: "使用云服务")
        }
        return localizedAppText("Runs locally", de: "Läuft lokal", ja: "ローカルで動作", zh: "在本地运行")
    }
}

private struct SourceBadge: View {
    let source: IntegrationPluginSource

    var body: some View {
        Label(source.title, systemImage: source.systemImage)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6).fill(source.tint.opacity(0.14)))
            .foregroundStyle(source.tint)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(source.accessibilityTitle)
    }
}

private struct HostingBadge: View {
    let hosting: PluginHosting

    var body: some View {
        if hosting == .cloud {
            Text(String(localized: "Cloud"))
                .font(.caption2)
                .fontWeight(.medium)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(.cyan.opacity(0.15))
                .foregroundStyle(.cyan)
                .clipShape(Capsule())
                .accessibilityLabel(hosting.accessibilityTitle)
        } else {
            Text(String(localized: "Local"))
                .font(.caption2)
                .fontWeight(.medium)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(.green.opacity(0.15))
                .foregroundStyle(.green)
                .clipShape(Capsule())
                .accessibilityLabel(hosting.accessibilityTitle)
        }
    }
}

private extension PluginCategory {
    var badgeTitle: String {
        switch self {
        case .transcription: String(localized: "Transcription")
        case .tts: String(localized: "TTS")
        case .llm: String(localized: "LLM")
        case .postProcessor: String(localized: "Post-processing")
        case .fileAutomation: String(localized: "File automation")
        case .action: String(localized: "Actions")
        case .memory: String(localized: "Memory")
        case .utility: String(localized: "Utility")
        }
    }
}

private struct PluginCategoryBadge: View {
    let category: PluginCategory

    var body: some View {
        Label(category.badgeTitle, systemImage: category.iconSystemName)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6).fill(.secondary.opacity(0.12)))
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(category.badgeTitle)
    }
}

/// Read by VoiceOver as one element, e.g. "Marketplace plugin, Runs locally, Transcription".
private struct PluginBadgeLine: View {
    let source: IntegrationPluginSource
    let hosting: PluginHosting
    let categories: [PluginCategory]

    var body: some View {
        HStack(spacing: 6) {
            SourceBadge(source: source)
            HostingBadge(hosting: hosting)
            ForEach(categories, id: \.self) { category in
                PluginCategoryBadge(category: category)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
    }
}

private struct IntegrationIcon: View {
    let systemName: String
    let tint: Color
    var imageURL: URL?
    var darkImageURL: URL?
    /// A logo the app draws itself, such as a module engine's, shown instead of the URLs.
    var customIcon: AnyView?
    @Environment(\.colorScheme) private var colorScheme
    @State private var loadedImage: NSImage?

    private var resolvedImageURL: URL? {
        if colorScheme == .dark {
            darkImageURL ?? imageURL
        } else {
            imageURL
        }
    }

    var body: some View {
        Group {
            if let customIcon {
                customIcon
                    .frame(width: 26, height: 26)
            } else if let image = loadedImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 26, height: 26)
            } else {
                Image(systemName: systemName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 44, height: 44)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tint.opacity(0.12))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(tint.opacity(0.14), lineWidth: 1)
        }
        // The plugin name always sits next to the logo.
        .accessibilityHidden(true)
        .task(id: resolvedImageURL) {
            guard let resolvedImageURL else {
                loadedImage = nil
                return
            }

            loadedImage = nil
            var request = URLRequest(url: resolvedImageURL)
            request.timeoutInterval = 15
            let imageData = try? await URLSession.shared.data(for: request).0

            guard !Task.isCancelled else { return }
            loadedImage = imageData.flatMap(NSImage.init(data:))
        }
    }
}

extension LoadedPlugin {
    var iconResourceURL: URL? {
        guard let resourceName = manifest.iconResourceName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !resourceName.isEmpty else {
            return nil
        }

        let resourcesURL = (bundle.resourceURL ?? sourceURL.appendingPathComponent("Contents/Resources"))
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let url = resourcesURL
            .appendingPathComponent(resourceName)
            .resolvingSymlinksInPath()
            .standardizedFileURL

        guard url.pathComponents.starts(with: resourcesURL.pathComponents),
              url.pathComponents.count > resourcesURL.pathComponents.count else {
            return nil
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }

        return url
    }
}

/// Update, install, activity and downloaded-model status of an installed plugin.
/// Takes no space while there is nothing to report.
private struct InstalledPluginRow: View {
    let plugin: LoadedPlugin
    let installInfo: PluginInstallInfo
    let installState: PluginRegistryService.InstallState?
    let externalNotice: ExternalBundleNotice?
    let registryPlugin: RegistryPlugin?
    let onReplace: () -> Void
    @State private var pluginActivity: PluginSettingsActivity?
    @State private var modelsExpanded = false
    @State private var modelPendingDeletion: PluginModelInfo?
    @State private var deletingModelId: String?
    @State private var modelDeleteError: String?

    private let activityTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        let models = downloadedModels

        VStack(spacing: 0) {
            if hasStatus(models: models) {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    if !models.isEmpty {
                        Button {
                            modelsExpanded.toggle()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: modelsExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .frame(width: 10)
                                Label(downloadedModelCountTitle(models.count), systemImage: "externaldrive")
                                    .labelStyle(.titleAndIcon)
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(downloadedModelCountTitle(models.count))
                        .accessibilityValue(modelsExpanded
                            ? localizedAppText("Expanded", de: "Ausgeklappt", ja: "展開", zh: "已展开")
                            : localizedAppText("Collapsed", de: "Eingeklappt", ja: "折りたたみ", zh: "已折叠"))
                    }

                    if let externalNotice {
                        Text(externalNotice.detailText)
                            .font(.caption2)
                            .foregroundStyle(externalNotice.badgeColor)
                            .lineLimit(1)
                    }

                    pluginActions
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

            if modelsExpanded && !models.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
                        DownloadedPluginModelRow(
                            model: model,
                            isDeleting: deletingModelId == model.id,
                            onDelete: {
                                modelPendingDeletion = model
                            }
                        )
                        .disabled(deletingModelId != nil)

                        if index < models.count - 1 {
                            Divider()
                                .padding(.leading, 57)
                        }
                    }
                }
                .padding(.bottom, 8)
            }
            }
            .background {
                integrationGroupedSurface(cornerRadius: 14)
            }
            .padding(.bottom, SettingsLayoutMetrics.sectionSpacing)
            }
        }
        .onAppear {
            refreshPluginActivity()
        }
        .onReceive(activityTimer) { _ in
            refreshPluginActivity()
        }
        .alert(
            String(localized: "Remove Downloaded Model"),
            isPresented: Binding(
                get: { modelPendingDeletion != nil },
                set: { if !$0 { modelPendingDeletion = nil } }
            ),
            presenting: modelPendingDeletion
        ) { model in
            Button(String(localized: "Remove"), role: .destructive) {
                deleteDownloadedModel(model)
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                modelPendingDeletion = nil
            }
        } message: { model in
            Text(deleteConfirmationMessage(for: model, downloadedCount: models.count))
        }
        .alert(
            String(localized: "Could Not Remove Model"),
            isPresented: Binding(
                get: { modelDeleteError != nil },
                set: { if !$0 { modelDeleteError = nil } }
            )
        ) {
            Button(String(localized: "OK")) { modelDeleteError = nil }
        } message: {
            if let modelDeleteError {
                Text(modelDeleteError)
            }
        }
    }

    private var downloadedModels: [PluginModelInfo] {
        guard plugin.isRuntimeLoaded,
              let modelManager = plugin.instance as? any PluginDownloadedModelManaging else {
            return []
        }
        return modelManager.downloadedModels
            .sorted { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }
    }

    @ViewBuilder
    private var pluginActions: some View {
        if let state = installState {
            PluginInstallStateView(state: state, name: plugin.manifest.name)
        } else if canReplaceIncompatibleExternalBundle {
            Button {
                onReplace()
            } label: {
                Label(String(localized: "Replace with Marketplace Version"), systemImage: "arrow.down.app")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Replace \(plugin.manifest.name) with the Marketplace version"))
        } else {
            // An available update is offered in the page header.
            if let pluginActivity {
                PluginSettingsActivityView(activity: pluginActivity)
            }
        }
    }

    private var canReplaceIncompatibleExternalBundle: Bool {
        PluginRegistryService.canReplaceIncompatibleExternalBundle(
            registryPlugin: registryPlugin,
            installInfo: installInfo,
            installState: installState,
            externalNotice: externalNotice
        )
    }

    private func hasStatus(models: [PluginModelInfo]) -> Bool {
        if !models.isEmpty || externalNotice != nil || installState != nil || pluginActivity != nil {
            return true
        }
        return canReplaceIncompatibleExternalBundle
    }

    private func downloadedModelCountTitle(_ count: Int) -> String {
        if count == 1 {
            return String(localized: "1 downloaded model")
        }
        return String(localized: "\(count) downloaded models")
    }

    private func deleteConfirmationMessage(for model: PluginModelInfo, downloadedCount: Int) -> String {
        if downloadedCount <= 1, PluginManager.shared.disablesWithoutDownloadedModels(plugin) {
            return String(localized: "Remove \(model.displayName)? This will delete the downloaded model files and disable \(plugin.manifest.name).")
        }
        return String(localized: "Remove \(model.displayName)? This will delete the downloaded model files. \(plugin.manifest.name) will stay installed and enabled.")
    }

    private func deleteDownloadedModel(_ model: PluginModelInfo) {
        modelPendingDeletion = nil
        deletingModelId = model.id

        Task { @MainActor in
            do {
                try await PluginManager.shared.deleteDownloadedModel(pluginId: plugin.id, modelId: model.id)
            } catch {
                modelDeleteError = error.localizedDescription
            }
            deletingModelId = nil
        }
    }

    private func refreshPluginActivity() {
        guard plugin.isRuntimeLoaded else {
            pluginActivity = nil
            return
        }
        pluginActivity = (plugin.instance as? any PluginSettingsActivityReporting)?.currentSettingsActivity
    }
}

private struct DownloadedPluginModelRow: View {
    let model: PluginModelInfo
    let isDeleting: Bool
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: model.loaded == true ? "checkmark.circle.fill" : "externaldrive")
                .foregroundStyle(model.loaded == true ? .green : .secondary)
                .frame(width: 18)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.displayName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)

                    if model.loaded == true {
                        Text(String(localized: "Loaded"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }

                if !model.sizeDescription.isEmpty || model.languageCount > 0 {
                    Text(modelDetailText)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isStaticText)

            Spacer(minLength: 12)

            if isDeleting {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(localizedAppText(
                        "Removing \(model.displayName)",
                        de: "\(model.displayName) wird entfernt",
                        ja: "\(model.displayName)を削除中",
                        zh: "正在移除\(model.displayName)",
                        es: "Quitando \(model.displayName)",
                        ru: "Удаление «\(model.displayName)»"
                    ))
            } else {
                Button {
                    onDelete()
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Remove downloaded model"))
                .accessibilityLabel(String(localized: "Remove \(model.displayName)"))
            }
        }
        .padding(.leading, 29)
        .padding(.trailing, 14)
        .padding(.vertical, 7)
    }

    private var modelDetailText: String {
        var parts: [String] = []
        if !model.sizeDescription.isEmpty {
            parts.append(model.sizeDescription)
        }
        if model.languageCount > 0 {
            parts.append(String(localized: "\(model.languageCount) languages"))
        }
        return parts.joined(separator: " - ")
    }
}

// MARK: - Module engines

/// The line under a module engine's name: what it does, and why it cannot be used right now.
private struct ModuleEngineStatusView: View {
    let summary: String
    let availability: ModuleTranscriptionAvailability
    /// Why the last preparation the app asked for failed.
    let preparationError: String?
    var showsSummary = true
    @ObservedObject private var managedPolicyService = ServiceContainer.shared.managedPolicyService

    init(adapter: ModuleTranscriptionEngineAdapter, showsSummary: Bool = true) {
        let snapshot = adapter.snapshot
        summary = ModuleEngineOffers.summary(of: snapshot)
        availability = snapshot.availability
        let activity = adapter.currentSettingsActivity
        preparationError = activity?.isError == true ? activity?.message : nil
        self.showsSummary = showsSummary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsSummary {
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let reason = availability.unavailableReason {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Label(reason, systemImage: availability.needsPremium ? "lock.fill" : "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if availability.needsPremium, !ManagedPromptPolicy.suppressesOptionalPrompts(managedPolicyService.current) {
                        Button(ModuleEngineOfferText.showPremium) {
                            SettingsNavigationCoordinator.shared.navigate(to: .premium)
                        }
                        .controlSize(.small)
                    }
                }
            } else if let preparationError {
                Label(preparationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(String(localized: "Error: \(preparationError)"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The texts of a module engine that only lacks Premium.
enum ModuleEngineOfferText {
    static var premiumBadge: String {
        localizedAppText("Premium", de: "Premium", ja: "Premium", zh: "Premium", es: "Premium")
    }

    static var access: String {
        localizedAppText(
            "Part of TypeWhisper Premium. It runs on this Mac, so audio stays on the Mac.",
            de: "Teil von TypeWhisper Premium. Läuft auf diesem Mac, das Audio bleibt also auf dem Mac.",
            ja: "TypeWhisper Premiumに含まれます。このMacで動作するため、音声はMacの外に出ません。",
            zh: "TypeWhisper Premium 的一部分。它在这台 Mac 上运行，因此音频不会离开 Mac。",
            es: "Forma parte de TypeWhisper Premium. Funciona en este Mac, así que el audio no sale del Mac.",
            ru: "Входит в TypeWhisper Premium. Аудио обрабатывается на этом Mac и не отправляется за его пределы."
        )
    }

    static var compatibility: String {
        localizedAppText(
            "Included with TypeWhisper Premium.",
            de: "In TypeWhisper Premium enthalten.",
            ja: "TypeWhisper Premiumに含まれています。",
            zh: "包含在 TypeWhisper Premium 中。",
            es: "Incluido en TypeWhisper Premium.",
            ru: "Входит в TypeWhisper Premium."
        )
    }

    static var showPremium: String {
        localizedAppText("Show Premium", de: "Premium anzeigen", ja: "Premiumを表示", zh: "查看 Premium", es: "Ver Premium", ru: "Показать Premium")
    }

    static var openSettings: String {
        localizedAppText("Open Settings", de: "Einstellungen öffnen", ja: "設定を開く", zh: "打开设置", es: "Abrir ajustes")
    }

    static var close: String {
        localizedAppText("Close", de: "Schließen", ja: "閉じる", zh: "关闭", es: "Cerrar")
    }

    static func detailsAccessibilityLabel(_ name: String) -> String {
        localizedAppText(
            "Open details for \(name)",
            de: "Details für \(name) öffnen",
            ja: "\(name)の詳細を開く",
            zh: "打开“\(name)”的详细信息",
            es: "Abrir los detalles de \(name)",
            ru: "Открыть подробности о «\(name)»"
        )
    }
}

private struct PremiumStatusBadge: View {
    var body: some View {
        Label(ModuleEngineOfferText.premiumBadge, systemImage: "sparkles")
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.purple.opacity(0.14)))
            .foregroundStyle(.purple)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(ModuleEngineOfferText.premiumBadge)
    }
}

/// Premium, Local and Transcription, read as one element.
private struct ModuleEngineOfferBadgeLine: View {
    var body: some View {
        HStack(spacing: 6) {
            PremiumStatusBadge()
            HostingBadge(hosting: .local)
            PluginCategoryBadge(category: .transcription)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
    }
}

/// A module engine in the Discover list that runs on this Mac and only lacks Premium.
private struct ModuleEngineOfferRow: View {
    let offer: ModuleEngineOffer
    let icon: AnyView?
    let onOpenDetails: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IntegrationIcon(systemName: "waveform", tint: .purple, customIcon: icon)

            VStack(alignment: .leading, spacing: 5) {
                Text(offer.name)
                    .font(.headline)
                    .lineLimit(1)

                ModuleEngineOfferBadgeLine()

                Text(offer.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isStaticText)

            Spacer(minLength: 12)

            Button {
                onOpenDetails()
            } label: {
                Label(localizedAppText("Details", de: "Details"), systemImage: "info.circle")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(ModuleEngineOfferText.detailsAccessibilityLabel(offer.name))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpenDetails)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(offer.name)
    }
}

/// The details of a module engine offered in Discover. While only Premium is missing it leads to the
/// Premium page; once the engine can be used it leads to the engine's own page.
private struct ModuleEngineOfferDetailView: View {
    let pluginId: String
    @ObservedObject private var pluginManager = PluginManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let plugin = pluginManager.loadedPlugins.first(where: { $0.id == pluginId }),
           let adapter = plugin.moduleEngineAdapter {
            let snapshot = adapter.snapshot
            content(snapshot: snapshot, icon: adapter.makeIcon())
        } else {
            ContentUnavailableView(String(localized: "Integration Unavailable"), systemImage: "puzzlepiece.extension")
                .frame(width: 480, height: 240)
        }
    }

    private func content(snapshot: ModuleTranscriptionEngineAdapter.Snapshot, icon: AnyView?) -> some View {
        let needsPremium = snapshot.availability.needsPremium
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 12) {
                IntegrationIcon(systemName: "waveform", tint: .purple, customIcon: icon)
                VStack(alignment: .leading, spacing: 5) {
                    Text(snapshot.displayName)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    ModuleEngineOfferBadgeLine()
                }
            }

            Text(ModuleEngineOffers.summary(of: snapshot))
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                Label(ModuleEngineOfferText.access, systemImage: "lock.shield")
                Label(ModuleEngineOfferText.compatibility, systemImage: "checkmark.seal")
                if needsPremium, let reason = snapshot.availability.unavailableReason {
                    Label(reason, systemImage: "info.circle")
                        .foregroundStyle(.orange)
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(ModuleEngineOfferText.close) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(needsPremium ? ModuleEngineOfferText.showPremium : ModuleEngineOfferText.openSettings) {
                    dismiss()
                    if needsPremium {
                        SettingsNavigationCoordinator.shared.navigate(to: .premium)
                    } else {
                        SettingsNavigationCoordinator.shared.navigate(to: .installedPlugin(pluginId: pluginId))
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480, alignment: .topLeading)
    }
}

private struct AvailablePluginRow: View {
    let plugin: RegistryPlugin
    let categories: [PluginCategory]
    let source: IntegrationPluginSource
    let installState: PluginRegistryService.InstallState?
    let detailsURLString: String?
    /// Why the organization does not allow installing the plugin; replaces the Install button.
    var policyRefusal: String?
    /// Set for a plugin only Premium can download.
    var premiumAccess: PremiumPluginAccess?
    let onInstall: () -> Void
    var onShowPremium: () -> Void = {}
    let onOpenDetails: () -> Void

    enum PremiumPluginAccess {
        case granted
        /// Replaces the Install button with one that shows Premium.
        case missing
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IntegrationIcon(
                systemName: plugin.iconSystemName ?? "puzzlepiece.extension",
                tint: source.tint,
                imageURL: validatedHTTPSURL(plugin.iconURL),
                darkImageURL: validatedHTTPSURL(plugin.iconDarkURL)
            )

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(plugin.name)
                        .font(.headline)
                        .lineLimit(1)
                    Text("v\(plugin.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(pluginVersionAccessibilityLabel(plugin.version))
                }

                HStack(spacing: 6) {
                    if premiumAccess != nil {
                        PremiumStatusBadge()
                    }
                    PluginBadgeLine(source: source, hosting: plugin.resolvedHosting, categories: categories)
                }

                Text(plugin.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Text(plugin.author)
                        .accessibilityLabel(pluginAuthorAccessibilityLabel(plugin.author))
                    Text(PluginRegistryService.formattedSize(plugin.size))
                    if let count = plugin.downloadCount, count > 0 {
                        Label(
                            String(localized: "\(PluginRegistryService.formattedDownloadCount(count)) downloads"),
                            systemImage: "arrow.down.circle"
                        )
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
            .accessibilityElement(children: .combine)
            .modifier(PolicyRefusalAccessibilityValue(text: policyRefusalAccessibilityText))
            .accessibilityAddTraits(.isStaticText)

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 6) {
                if let state = installState {
                    PluginInstallStateView(state: state, name: plugin.name)
                }

                if let policyRefusal {
                    ManagedByOrganizationLabel(text: String(localized: "Not allowed by your organization"))
                        .help(policyRefusal)
                        // Read with the card's description instead, together with the reason.
                        .accessibilityHidden(true)
                } else if premiumAccess == .missing, installState?.isInProgress != true {
                    Button {
                        onShowPremium()
                    } label: {
                        Label(ModuleEngineOfferText.showPremium, systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityLabel(showPremiumAccessibilityLabel)
                } else if case .error = installState {
                    Button(String(localized: "Retry")) {
                        onInstall()
                    }
                    .controlSize(.small)
                    .accessibilityLabel(retryInstallAccessibilityLabel)
                } else if installState == nil {
                    Button {
                        onInstall()
                    } label: {
                        Label(String(localized: "Install"), systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityLabel(String(localized: "Install \(plugin.name)"))
                }

                if validatedExternalURL(detailsURLString) != nil {
                    Button {
                        onOpenDetails()
                    } label: {
                        Label(localizedAppText("Details", de: "Details"), systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(localizedAppText(
                        "Open details for \(plugin.name)",
                        de: "Details für \(plugin.name) öffnen",
                        ja: "\(plugin.name)の詳細を開く",
                        zh: "打开“\(plugin.name)”的详细信息",
                        es: "Abrir los detalles de \(plugin.name)",
                        ru: "Подробнее о «\(plugin.name)»"
                    ))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        // One stop per card for VoiceOver; its info and buttons stay reachable inside.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(cardAccessibilityLabel)
    }

    /// The card is named after the plugin; a plugin the organization refuses says so up front.
    private var cardAccessibilityLabel: String {
        guard policyRefusal != nil else { return plugin.name }
        return "\(plugin.name), \(String(localized: "Not allowed by your organization"))"
    }

    /// The refusal and its reason, read after the card's description.
    private var policyRefusalAccessibilityText: String? {
        guard let policyRefusal else { return nil }
        return "\(String(localized: "Not allowed by your organization")): \(policyRefusal)"
    }

    private var showPremiumAccessibilityLabel: String {
        localizedAppText(
            "Show Premium for \(plugin.name)",
            de: "Premium für \(plugin.name) anzeigen",
            ja: "\(plugin.name)のPremiumを表示",
            zh: "查看“\(plugin.name)”的 Premium",
            es: "Ver Premium para \(plugin.name)",
            ru: "Показать Premium для «\(plugin.name)»"
        )
    }

    private var retryInstallAccessibilityLabel: String {
        localizedAppText(
            "Retry installing \(plugin.name)",
            de: "Installation von \(plugin.name) erneut versuchen",
            ja: "\(plugin.name)のインストールを再試行",
            zh: "重试安装\(plugin.name)",
            es: "Reintentar la instalación de \(plugin.name)",
            ru: "Повторить установку «\(plugin.name)»"
        )
    }
}

/// Adds the managed-settings refusal to a combined description, only when there is one.
private struct PolicyRefusalAccessibilityValue: ViewModifier {
    let text: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let text {
            content.accessibilityValue(text)
        } else {
            content
        }
    }
}

private struct IncompatibleBundleRow: View {
    let bundle: IncompatibleExternalBundle
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IntegrationIcon(systemName: "exclamationmark.triangle", tint: .orange)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(bundle.pluginName)
                        .font(.headline)
                    Text("v\(bundle.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(pluginVersionAccessibilityLabel(bundle.version))
                }

                Text(reasonText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                Text(bundle.bundleURL.lastPathComponent)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isStaticText)

            Spacer(minLength: 12)

            Button(role: .destructive) {
                onRemove()
            } label: {
                Label(String(localized: "Remove"), systemImage: "trash")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Remove incompatible bundle for \(bundle.pluginName)"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(bundle.pluginName)
    }

    private var reasonText: String {
        switch bundle.reason {
        case .sdkCompatibility(let expected, let actual):
            if let actual {
                return String(localized: "Requires SDK \(expected), but this bundle declares \(actual).")
            }
            return String(localized: "Missing SDK compatibility metadata for this TypeWhisper runtime.")
        }
    }
}

private struct PluginInstallStateView: View {
    let state: PluginRegistryService.InstallState
    let name: String
    @State private var confirmsRestart = false

    // Errors and restart notices are announced by PluginRegistryService, which keeps
    // observing an install after this view has gone away.
    var body: some View {
        stateContent
            .pluginUpdateRestartConfirmation(isPresented: $confirmsRestart)
    }

    @ViewBuilder
    private var stateContent: some View {
        switch state {
        case .downloading(let progress):
            HStack(spacing: 6) {
                ProgressView(value: progress)
                    .frame(width: 80)
                Text("\(Int(progress * 100))%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 32, alignment: .trailing)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(String(localized: "Downloading \(name)"))
            .accessibilityValue("\(Int(progress * 100))%")
        case .extracting:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "Installing..."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(localizedAppText(
                "Installing \(name)",
                de: "\(name) wird installiert",
                ja: "\(name)をインストール中",
                zh: "正在安装\(name)",
                es: "Instalando \(name)",
                ru: "Установка «\(name)»"
            ))
        case .restartRequired:
            HStack(spacing: 6) {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(String(localized: "Restart TypeWhisper to finish updating."))
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                // One restart finishes every update that waits for it.
                Button(String(localized: "Restart Now")) {
                    if !PluginUpdateRestart.restartIfIdle() {
                        confirmsRestart = true
                    }
                }
                .controlSize(.small)
                .help(String(localized: "Restarts TypeWhisper to finish all plugin updates."))
            }
        case .error(let message):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(String(localized: "Error: \(message)"))
        }
    }
}

/// The restart that loads updated plugins. Settings opens again on Discover afterwards.
@MainActor
private enum PluginUpdateRestart {
    /// Restarts TypeWhisper unless that would stop a dictation, a recording, a transcription or a
    /// plugin download. Returns false then, so the caller can ask first.
    static func restartIfIdle() -> Bool {
        guard !RestartInterruption.current().stopsRunningWork else { return false }
        restart()
        return true
    }

    static func restart() {
        ApplicationRelauncher.relaunch(reopening: .integrations)
    }
}

private extension View {
    /// Asks before a plugin update restart stops work that is running.
    func pluginUpdateRestartConfirmation(isPresented: Binding<Bool>) -> some View {
        alert(String(localized: "Restart TypeWhisper Now?"), isPresented: isPresented) {
            Button(String(localized: "Restart Anyway"), role: .destructive) {
                PluginUpdateRestart.restart()
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "TypeWhisper is still recording, transcribing or downloading a plugin. Restarting now stops it."))
        }
    }
}

private extension ExternalBundleNotice {
    var detailText: String {
        switch self {
        case .legacyBundlePresent(let version):
            return String(localized: "External plugin bundle \(version) was kept for an older TypeWhisper line.")
        case .incompatibleWithCurrentRuntime(let version):
            return String(localized: "External plugin bundle \(version) is incompatible with this runtime.")
        case .bundledFallbackActive(let version):
            return String(localized: "External plugin bundle \(version) was skipped; the built-in plugin is active instead.")
        case .boundaryUpgradeRequired(let installedVersion, let availableVersion):
            return String(localized: "Marketplace replacement \(availableVersion) is available, but replacing external bundle \(installedVersion) requires confirmation.")
        }
    }

    var badgeColor: Color {
        switch self {
        case .legacyBundlePresent:
            return .secondary
        case .incompatibleWithCurrentRuntime, .bundledFallbackActive, .boundaryUpgradeRequired:
            return .orange
        }
    }
}

private struct PluginSettingsActivityView: View {
    let activity: PluginSettingsActivity

    var body: some View {
        if let progress = activity.progress {
            HStack(spacing: 6) {
                // Not only red: an error also shows the warning sign, as it does without progress.
                if activity.isError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
                ProgressView(value: progress)
                    .frame(width: 80)
                Text("\(Int(progress * 100))%")
                    .font(.caption)
                    .foregroundStyle(activity.isError ? .red : .secondary)
                    .monospacedDigit()
                    .frame(width: 32, alignment: .trailing)
                Text(activity.message)
                    .font(.caption)
                    .foregroundStyle(activity.isError ? .red : .secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(accessibilityMessage)
            .accessibilityValue("\(Int(progress * 100))%")
        } else {
            HStack(spacing: 6) {
                if activity.isError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(activity.message)
                    .font(.caption)
                    .foregroundStyle(activity.isError ? .red : .secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(accessibilityMessage)
        }
    }

    /// VoiceOver says "Error" instead of relying on the red color and the icon.
    private var accessibilityMessage: String {
        activity.isError ? String(localized: "Error: \(activity.message)") : activity.message
    }
}
