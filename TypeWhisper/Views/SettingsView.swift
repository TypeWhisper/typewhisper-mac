import Combine
import SwiftUI
import AppKit
import TypeWhisperPluginSDK

enum SettingsTab: Hashable {
    case home, general, appearance, dictation, hotkeys, recorder, speakers
    case dictationRecovery, fileTranscription, history, statistics, dictionary, snippets, workflows, profiles, prompts, premium, integrations, advanced, license, about
    case plugin(pluginId: String, itemId: String)
    case installedPlugin(pluginId: String)
}

private struct SettingsDestination: Identifiable, Hashable {
    let tab: SettingsTab
    let title: String
    let systemImage: String
    let badge: Int?
    var iconURL: URL?
    var darkIconURL: URL?
    /// Set for a module's transcription engine, which draws its own logo.
    var moduleEngineID: String?
    var isDimmed = false
    var hasUpdate = false

    var id: SettingsTab { tab }
}

private struct SettingsDestinationSection: Identifiable {
    let id: String
    let destinations: [SettingsDestination]
}

/// Decides when the views of a closed window go away.
@MainActor
final class ClosedWindowContent: ObservableObject {
    @Published private(set) var isShown = true

    private let delay: Duration
    private var release: Task<Void, Never>?

    /// The delay keeps the page as it was when the window is opened again right away.
    init(delay: Duration = .seconds(30)) {
        self.delay = delay
    }

    func windowOpened() {
        release?.cancel()
        release = nil
        if !isShown { isShown = true }
    }

    /// `mustStay` is asked after the delay and keeps input that would be lost.
    func windowClosed(unless mustStay: @escaping @MainActor () -> Bool) {
        release?.cancel()
        release = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, !mustStay() else { return }
            self?.isShown = false
        }
    }
}

/// The content of the Settings window.
///
/// SwiftUI keeps the views of a closed window for as long as the app runs, and they go on following
/// every change. A closed Dictation page more than doubled the CPU time of each dictation. So the
/// views go away once the window has been closed for a while, and only the selected page is kept.
struct SettingsWindowContent: View {
    @State private var selectedTab = SettingsView.initialTab
    @StateObject private var content = ClosedWindowContent()

    var body: some View {
        Group {
            if content.isShown {
                SettingsView(selectedTab: $selectedTab)
            } else {
                Color.clear
            }
        }
        .frame(minWidth: 950, idealWidth: 1050, minHeight: 550, idealHeight: 600)
        // SwiftUI calls these when the window opens and closes, not when it is minimized or hidden.
        .onAppear { content.windowOpened() }
        .onDisappear { content.windowClosed(unless: { isEditingWorkflow }) }
    }

    /// The workflow editor holds changes that are not saved yet.
    private var isEditingWorkflow: Bool {
        selectedTab == .workflows && WorkflowsNavigationCoordinator.shared?.route != nil
    }
}

struct SettingsView: View {
    @Binding var selectedTab: SettingsTab
    @ObservedObject private var fileTranscription = FileTranscriptionViewModel.shared
    @ObservedObject private var dictationRecovery = DictationRecoveryViewModel.shared
    @ObservedObject private var registryService = PluginRegistryService.shared
    @ObservedObject private var homeViewModel = HomeViewModel.shared
    @ObservedObject private var settingsNavigation = SettingsNavigationCoordinator.shared
    @ObservedObject private var pluginManager = PluginManager.shared

    static var initialTab: SettingsTab {
        guard AppConstants.isScreenshotAutomation else { return .home }

        switch AppConstants.screenshotState {
        case "general": return .general
        case "indicator-settings", "appearance": return .appearance
        case "indicator", "indicator-model-menu": return .home
        case "recording": return .dictation
        case "recovery": return .dictationRecovery
        case "hotkeys": return .hotkeys
        case "file-transcription", "file-transcription-queue": return .fileTranscription
        case "speakers": return .speakers
        case "recorder", "recorder-queue", "recorder-folders", "recorder-folder-unavailable", "recorder-meetings":
            return .recorder
        case "history": return .history
        case "statistics": return .statistics
        case "dictionary", "dictionary-term-packs", "dictionary-local-term-packs", "dictionary-local-term-pack-error",
             "dictionary-local-term-pack-replace":
            return .dictionary
        case "snippets": return .snippets
        case "workflows": return .workflows
        case "premium": return .premium
        // "plugins" moves on to the first installed plugin once the plugins are loaded.
        case "plugins", "integrations-available", "integrations-local": return .integrations
        case "advanced": return .advanced
        case "license": return .license
        case "about": return .about
        default: return .home
        }
    }

    private var destinations: [SettingsDestination] {
        let builtInDestinations = [
            SettingsDestination(tab: .home, title: String(localized: "Home"), systemImage: "house", badge: nil),
            SettingsDestination(tab: .general, title: String(localized: "General"), systemImage: "gear", badge: nil),
            SettingsDestination(tab: .appearance, title: String(localized: "Appearance"), systemImage: "circle.lefthalf.filled", badge: nil),
            SettingsDestination(tab: .dictation, title: String(localized: "Dictation"), systemImage: "mic.fill", badge: nil),
            SettingsDestination(tab: .hotkeys, title: String(localized: "Hotkeys"), systemImage: "keyboard", badge: nil),
            SettingsDestination(
                tab: .recorder,
                title: String(localized: "settings.tab.recorder"),
                systemImage: "waveform.circle",
                badge: nil
            ),
            SettingsDestination(
                tab: .dictationRecovery,
                title: localizedAppText("Recovery", de: "Wiederherstellung"),
                systemImage: "waveform",
                badge: nil
            ),
            SettingsDestination(tab: .fileTranscription, title: String(localized: "File Transcription"), systemImage: "doc.text", badge: nil),
            SettingsDestination(tab: .speakers, title: String(localized: "speakers.page.title"), systemImage: "person.wave.2", badge: nil),
            SettingsDestination(tab: .history, title: String(localized: "History & Sync"), systemImage: "clock.arrow.circlepath", badge: nil),
            SettingsDestination(
                tab: .statistics,
                title: String(localized: "Statistics"),
                systemImage: "chart.bar.xaxis",
                badge: nil
            ),
            SettingsDestination(tab: .dictionary, title: String(localized: "Dictionary"), systemImage: "book.closed", badge: nil),
            SettingsDestination(tab: .snippets, title: String(localized: "Snippets"), systemImage: "text.badge.plus", badge: nil),
            SettingsDestination(
                tab: .workflows,
                title: localizedAppText("Workflows", de: "Workflows"),
                systemImage: "point.3.connected.trianglepath.dotted",
                badge: nil
            ),
            SettingsDestination(
                tab: .premium,
                title: localizedAppText("Premium", de: "Premium"),
                systemImage: "sparkles",
                badge: nil
            ),
            SettingsDestination(
                tab: .integrations,
                title: localizedAppText("Discover plugins", de: "Plugins entdecken"),
                systemImage: "puzzlepiece.extension",
                badge: registryService.availableUpdatesCount > 0 ? registryService.availableUpdatesCount : nil
            ),
            SettingsDestination(tab: .advanced, title: String(localized: "Advanced"), systemImage: "gearshape.2", badge: nil),
            SettingsDestination(tab: .license, title: String(localized: "License"), systemImage: "key", badge: nil),
            SettingsDestination(tab: .about, title: String(localized: "About"), systemImage: "info.circle", badge: nil)
        ].compactMap { $0 }

        let pluginDestinations = pluginManager.userInterfaceContributions.flatMap { contribution in
            contribution.settingsSidebarItems.map { item in
                SettingsDestination(
                    tab: .plugin(pluginId: contribution.pluginId, itemId: item.id),
                    title: item.title,
                    systemImage: item.systemImageName,
                    badge: nil
                )
            }
        }

        let installedPluginDestinations = pluginManager.loadedPlugins
            // Speaker detection is managed on the Speakers page, not as a plugin.
            .filter { $0.id != SpeakerTranscriptCoordinator.bundledPluginID }
            .sorted { lhs, rhs in
                // Disabled plugins sink below the ones in use.
                if lhs.isEnabled != rhs.isEnabled { return lhs.isEnabled }
                return lhs.manifest.name.localizedCompare(rhs.manifest.name) == .orderedAscending
            }
            .map { plugin in
                let registryPlugin = registryService.registry.first { $0.id == plugin.id }
                return SettingsDestination(
                    tab: .installedPlugin(pluginId: plugin.id),
                    title: plugin.manifest.name,
                    systemImage: registryPlugin?.iconSystemName
                        ?? plugin.manifest.iconSystemName
                        ?? "puzzlepiece.extension",
                    badge: nil,
                    iconURL: validatedHTTPSURL(registryPlugin?.iconURL)
                        ?? validatedHTTPSURL(plugin.manifest.iconURL)
                        ?? plugin.iconResourceURL,
                    darkIconURL: validatedHTTPSURL(registryPlugin?.iconDarkURL)
                        ?? validatedHTTPSURL(plugin.manifest.iconDarkURL),
                    moduleEngineID: plugin.origin == .module ? plugin.id : nil,
                    isDimmed: !plugin.isEnabled,
                    hasUpdate: {
                        if case .updateAvailable = registryService.installInfo(for: plugin.id) { return true }
                        return false
                    }()
                )
            }

        return builtInDestinations + installedPluginDestinations + pluginDestinations
    }

    private var destinationSections: [SettingsDestinationSection] {
        settingsDestinationSections(destinations)
    }

    var body: some View {
        Group {
            if #available(macOS 26, *) {
                SettingsNativeSidebarShell(
                    selectedTab: $selectedTab,
                    sections: destinationSections,
                    detail: settingsDetail(for:)
                )
            } else if #available(macOS 15, *) {
                SettingsModernShell(
                    selectedTab: $selectedTab,
                    sections: destinationSections,
                    detail: { tab in AnyView(settingsDetail(for: tab)) }
                )
            } else {
                SettingsSidebarShell(
                    selectedTab: $selectedTab,
                    sections: destinationSections,
                    detail: settingsDetail(for:)
                )
            }
        }
        .onAppear {
            leavePageOfRemovedPlugin()
            navigateToFileTranscriptionIfNeeded()
            syncIndicatorPreview()
            selectScreenshotPluginPageIfNeeded()
        }
        // The detail view's own onDisappear is not reliable inside the split
        // view, so the selected tab drives the live indicator preview.
        .onChange(of: selectedTab) { _, _ in
            syncIndicatorPreview()
        }
        .onDisappear {
            IndicatorPreviewSession.shared.stop()
        }
        .onChange(of: fileTranscription.showFilePickerFromMenu) { _, _ in
            navigateToFileTranscriptionIfNeeded()
        }
        .onChange(of: homeViewModel.navigateToStatistics) { _, navigate in
            if navigate {
                selectedTab = .statistics
                homeViewModel.navigateToStatistics = false
            }
        }
        .onReceive(settingsNavigation.$request.compactMap { $0 }) { request in
            guard settingsNavigation.claim(request) else { return }
            switch request.tab {
            case .profiles, .prompts, .workflows:
                selectedTab = .workflows
                WorkflowsNavigationCoordinator.shared.showMine()
            default:
                selectedTab = Self.availableTab(request.tab)
            }
        }
        .onChange(of: pluginManager.loadedPlugins.map(\.id)) { _, _ in
            leavePageOfRemovedPlugin()
            selectScreenshotPluginPageIfNeeded()
        }
    }

    /// An uninstalled plugin takes its sidebar entry with it.
    private func leavePageOfRemovedPlugin() {
        if case .installedPlugin(let pluginId) = selectedTab,
           !pluginManager.loadedPlugins.contains(where: { $0.id == pluginId }) {
            selectedTab = .integrations
        }
    }

    static func availableTab(_ tab: SettingsTab) -> SettingsTab {
        tab
    }

    private func selectScreenshotPluginPageIfNeeded() {
        guard AppConstants.isScreenshotAutomation,
              AppConstants.screenshotState == "plugins",
              selectedTab == .integrations,
              let plugin = pluginManager.loadedPlugins
                .filter({ $0.isEnabled && $0.supportsSettingsWindow })
                .min(by: { $0.manifest.name.localizedCompare($1.manifest.name) == .orderedAscending }) else {
            return
        }
        selectedTab = .installedPlugin(pluginId: plugin.id)
        // Keep a text field of the plugin from showing a focus ring in the capture.
        DispatchQueue.main.async {
            NSApp.windows.forEach { $0.makeFirstResponder(nil) }
        }
    }

    private func syncIndicatorPreview() {
        if selectedTab == .appearance {
            IndicatorPreviewSession.shared.start()
        } else {
            IndicatorPreviewSession.shared.stop()
        }
    }

    private func navigateToFileTranscriptionIfNeeded() {
        if fileTranscription.showFilePickerFromMenu {
            selectedTab = .fileTranscription
        }
    }

    @ViewBuilder
    private func settingsDetail(for tab: SettingsTab) -> some View {
        switch tab {
        case .home:
            #if DEBUG
            if ["indicator", "indicator-model-menu"].contains(AppConstants.screenshotState) {
                ScreenshotIndicatorShowcaseView()
            } else {
                HomeSettingsView()
            }
            #else
            HomeSettingsView()
            #endif
        case .general:
            GeneralSettingsView()
        case .appearance:
            AppearanceSettingsView()
        case .dictation:
            RecordingSettingsView()
        case .hotkeys:
            HotkeySettingsView()
        case .recorder:
            AudioRecorderView(viewModel: AudioRecorderViewModel.shared)
        case .dictationRecovery:
            DictationRecoveryView()
        case .fileTranscription:
            FileTranscriptionView()
        case .speakers:
            SpeakersView()
        case .history:
            HistorySettingsView()
        case .statistics:
            StatisticsView()
        case .dictionary:
            DictionarySettingsView()
        case .snippets:
            SnippetsSettingsView()
        case .workflows:
            WorkflowsSettingsView()
        case .profiles:
            WorkflowsSettingsView()
        case .prompts:
            WorkflowsSettingsView()
        case .premium:
            PremiumSettingsView()
        case .integrations:
            PluginSettingsView()
        case .advanced:
            AdvancedSettingsView()
        case .license:
            #if APPSTORE
            PremiumSettingsView()
            #else
            LicenseSettingsView()
            #endif
        case .about:
            AboutSettingsView()
        case .installedPlugin(let pluginId):
            PluginSettingsView(focusedPluginId: pluginId)
                .id(pluginId)
        case .plugin(let pluginId, let itemId):
            if let view = pluginManager.settingsSidebarView(pluginId: pluginId, itemId: itemId) {
                view
            } else {
                ContentUnavailableView(
                    String(localized: "Integration Unavailable"),
                    systemImage: "puzzlepiece.extension",
                    description: Text(String(localized: "Enable the integration to open this page."))
                )
            }
        }
    }
}

// Let SwiftUI own the sidebar, its toolbar and search placement on Liquid Glass
// systems. Embedding our own split controller prevents the window from treating
// the sidebar as part of its chrome and caused a scroll-pocket overlay on macOS 27.
@available(macOS 26, *)
private struct SettingsNativeSidebarShell<DetailContent: View>: View {
    @Binding var selectedTab: SettingsTab
    let sections: [SettingsDestinationSection]
    let detail: (SettingsTab) -> DetailContent

    @State private var sidebarSearchText = ""

    var body: some View {
        NavigationSplitView {
            SettingsSidebarList(
                selectedTab: $selectedTab,
                sidebarSearchText: sidebarSearchText,
                sections: sections
            )
            .navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 320)
        } detail: {
            detail(selectedTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationSplitViewStyle(.balanced)
        .searchable(
            text: $sidebarSearchText,
            placement: .sidebar,
            prompt: localizedAppText("Search Settings", de: "Einstellungen durchsuchen")
        )
    }
}

@available(macOS 15, *)
private struct SettingsModernShell: View {
    @Binding var selectedTab: SettingsTab
    let sections: [SettingsDestinationSection]
    let detail: (SettingsTab) -> AnyView

    @State private var sidebarSearchText = ""
    @State private var isSidebarVisible = true

    var body: some View {
        SettingsSplitView(
            selectedTab: $selectedTab,
            sidebarSearchText: $sidebarSearchText,
            sections: sections,
            isSidebarVisible: $isSidebarVisible,
            detail: detail
        )
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(action: { isSidebarVisible.toggle() }) {
                    Image(systemName: "sidebar.leading")
                }
                .help(localizedAppText("Toggle Sidebar", de: "Seitenleiste ein-/ausblenden"))
                .accessibilityLabel(localizedAppText("Toggle Sidebar", de: "Seitenleiste ein-/ausblenden"))
            }
        }
    }
}

// Bridges to a native AppKit NSSplitViewController rather than SwiftUI's
// NavigationSplitView or a hand-rolled HStack. Three prior pure-SwiftUI attempts
// each fixed one property at the cost of another:
//   - NavigationSplitView: resize is fluid (native), but its built-in collapse
//     animation reflows row labels frame-by-frame — a visible glitch on this
//     macOS version.
//   - Custom HStack + zero-duration toggle: fixed the glitch, but the divider
//     and sidebar content could pop out of sync with each other.
//   - Custom HStack + live @GestureState width: fixed the sync issue, but
//     SwiftUI's List (backed by NSTableView) can't relayout at pointer-tracking
//     speed, so rows visibly lag behind the resizing frame during a live drag.
// NSSplitViewController is the actual mechanism Finder/Mail/Notes use for their
// sidebars — it owns both resize and collapse natively, so neither is fighting
// a SwiftUI layout pass, and VoiceOver/keyboard resize support comes for free.
@available(macOS 15, *)
@MainActor
enum SettingsHostingControllerFactory {
    static func make<Content: View>(rootView: Content) -> NSHostingController<Content> {
        let hostingController = NSHostingController(rootView: rootView)
        // NSSplitViewController owns the sidebar and detail sizes. Prevent
        // SwiftUI from feeding content-size constraints back into AppKit while
        // either hosted hierarchy is already updating its layout.
        hostingController.sizingOptions = []
        return hostingController
    }
}

@available(macOS 15, *)
private struct SettingsSplitView: NSViewControllerRepresentable {
    @Binding var selectedTab: SettingsTab
    @Binding var sidebarSearchText: String
    let sections: [SettingsDestinationSection]
    @Binding var isSidebarVisible: Bool
    let detail: (SettingsTab) -> AnyView

    func makeNSViewController(context: Context) -> NSSplitViewController {
        let splitViewController = NSSplitViewController()
        splitViewController.splitView.dividerStyle = .thin

        let sidebarHostingController = SettingsHostingControllerFactory.make(
            rootView: SettingsSidebarContent(
                selectedTab: $selectedTab,
                sidebarSearchText: $sidebarSearchText,
                sections: sections
            )
        )
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarHostingController)
        sidebarItem.minimumThickness = 240
        sidebarItem.maximumThickness = 320
        sidebarItem.canCollapse = true
        sidebarItem.isCollapsed = !isSidebarVisible

        let detailHostingController = SettingsHostingControllerFactory.make(
            rootView: AnyView(
                detail(selectedTab)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            )
        )
        let detailItem = NSSplitViewItem(viewController: detailHostingController)

        splitViewController.addSplitViewItem(sidebarItem)
        splitViewController.addSplitViewItem(detailItem)

        context.coordinator.sidebarItem = sidebarItem
        context.coordinator.sidebarHostingController = sidebarHostingController
        context.coordinator.detailHostingController = detailHostingController
        context.coordinator.isSidebarVisible = $isSidebarVisible
        // The user can collapse the sidebar natively — dragging the divider past
        // its minimum thickness, or double-clicking it — without going through
        // our toolbar button at all. Without this observer, isSidebarVisible
        // never learns about it, so the button's next click just re-asserts the
        // (already collapsed) state as a no-op, requiring a second click to
        // actually reopen it.
        context.coordinator.observeCollapseState(of: sidebarItem)

        return splitViewController
    }

    func updateNSViewController(_ splitViewController: NSSplitViewController, context: Context) {
        context.coordinator.sidebarHostingController?.rootView = SettingsSidebarContent(
            selectedTab: $selectedTab,
            sidebarSearchText: $sidebarSearchText,
            sections: sections
        )
        context.coordinator.detailHostingController?.rootView = AnyView(
            detail(selectedTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        )
        context.coordinator.isSidebarVisible = $isSidebarVisible

        guard let sidebarItem = context.coordinator.sidebarItem else { return }
        let shouldBeCollapsed = !isSidebarVisible
        guard sidebarItem.isCollapsed != shouldBeCollapsed else { return }

        NSAnimationContext.runAnimationGroup { animationContext in
            animationContext.duration = 0.2
            animationContext.allowsImplicitAnimation = true
            sidebarItem.animator().isCollapsed = shouldBeCollapsed
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var sidebarItem: NSSplitViewItem?
        var sidebarHostingController: NSHostingController<SettingsSidebarContent>?
        var detailHostingController: NSHostingController<AnyView>?
        var isSidebarVisible: Binding<Bool>?
        private var collapseObservation: NSKeyValueObservation?

        // Captures the binding itself rather than `self` — `Coordinator` is a
        // plain (non-Sendable) class, and KVO's changeHandler is `@Sendable`, so
        // capturing `self` (even weakly) to reach `self.isSidebarVisible` trips
        // Swift 6 strict concurrency checking. The binding's identity is stable
        // for the representable's lifetime, so a snapshot at observation time
        // stays valid.
        func observeCollapseState(of sidebarItem: NSSplitViewItem) {
            let isSidebarVisible = isSidebarVisible
            collapseObservation = sidebarItem.observe(\.isCollapsed, options: [.new]) { _, change in
                guard let isCollapsed = change.newValue else { return }
                let shouldBeVisible = !isCollapsed
                if isSidebarVisible?.wrappedValue != shouldBeVisible {
                    isSidebarVisible?.wrappedValue = shouldBeVisible
                }
            }
        }
    }
}

private struct SettingsSidebarContent: View {
    @Binding var selectedTab: SettingsTab
    @Binding var sidebarSearchText: String
    let sections: [SettingsDestinationSection]

    var body: some View {
        VStack(spacing: 0) {
            SettingsSidebarSearchField(text: $sidebarSearchText)
            SettingsSidebarList(
                selectedTab: $selectedTab,
                sidebarSearchText: sidebarSearchText,
                sections: sections
            )
        }
    }
}

private struct SettingsSidebarList: View {
    @Binding var selectedTab: SettingsTab
    let sidebarSearchText: String
    let sections: [SettingsDestinationSection]

    private var filteredSections: [SettingsDestinationSection] {
        let query = sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sections }

        return sections
            .map { section in
                SettingsDestinationSection(
                    id: section.id,
                    destinations: section.destinations.filter { destination in
                        destination.title.localizedCaseInsensitiveContains(query)
                    }
                )
            }
            .filter { !$0.destinations.isEmpty }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: $selectedTab) {
                ForEach(filteredSections) { section in
                    Section {
                        ForEach(section.destinations) { destination in
                            SettingsSidebarRow(
                                destination: destination,
                                isSelected: destination.tab == selectedTab
                            )
                            .tag(destination.tab)
                            .id(destination.tab)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            // A page opened from elsewhere (e.g. a freshly installed plugin) may sit
            // below the visible rows.
            .onChange(of: selectedTab) { _, tab in
                proxy.scrollTo(tab)
            }
        }
        // Changing the section/row count via search filtering can leave stale,
        // blank space behind from SwiftUI's incremental List diffing. Keying the
        // List on the query forces a clean rebuild instead of a partial diff.
        .id(sidebarSearchText)
    }
}

private struct SettingsSidebarSearchField: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(
                localizedAppText("Search Settings", de: "Einstellungen durchsuchen"),
                text: $text
            )
            .textFieldStyle(.plain)

            if !text.isEmpty {
                Button(action: { text = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(localizedAppText("Clear Search", de: "Suche löschen"))
                .accessibilityLabel(localizedAppText("Clear Search", de: "Suche löschen"))
            }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: SettingsLayoutMetrics.compactCornerRadius)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .padding(EdgeInsets(top: 8, leading: 8, bottom: 4, trailing: 8))
    }
}

private func settingsDestination(_ destinations: [SettingsDestination], _ tab: SettingsTab) -> SettingsDestination {
    destinations.first(where: { $0.tab == tab })!
}

private func settingsDestinationIfAvailable(_ destinations: [SettingsDestination], _ tab: SettingsTab) -> SettingsDestination? {
    destinations.first(where: { $0.tab == tab })
}

private func settingsTitle(_ destinations: [SettingsDestination], _ tab: SettingsTab) -> String {
    settingsDestination(destinations, tab).title
}

private func settingsSystemImage(_ destinations: [SettingsDestination], _ tab: SettingsTab) -> String {
    settingsDestination(destinations, tab).systemImage
}

private func settingsBadge(_ destinations: [SettingsDestination], _ tab: SettingsTab) -> Int? {
    settingsDestination(destinations, tab).badge
}

private func settingsDestinationSections(_ destinations: [SettingsDestination]) -> [SettingsDestinationSection] {
    var coreDestinations = [
        settingsDestination(destinations, .general),
        settingsDestination(destinations, .appearance),
        settingsDestination(destinations, .dictation)
    ]
    if let recoveryDestination = settingsDestinationIfAvailable(destinations, .dictationRecovery) {
        coreDestinations.append(recoveryDestination)
    }
    coreDestinations.append(contentsOf: [
        settingsDestination(destinations, .hotkeys),
        settingsDestination(destinations, .fileTranscription),
        settingsDestination(destinations, .recorder),
        settingsDestination(destinations, .speakers)
    ])

    let workspaceDestinations = [
        settingsDestination(destinations, .history),
        settingsDestination(destinations, .statistics),
        settingsDestination(destinations, .dictionary),
        settingsDestination(destinations, .snippets),
        settingsDestination(destinations, .workflows),
        settingsDestination(destinations, .premium)
    ]

    let pluginDestinations = destinations.filter {
        switch $0.tab {
        case .plugin, .installedPlugin: return true
        default: return false
        }
    }

    let integrationDestinations = [settingsDestination(destinations, .integrations)] + pluginDestinations

    #if APPSTORE
    // Premium is bought on the Premium page, so there is no License page.
    let systemDestinations = [
        settingsDestination(destinations, .advanced),
        settingsDestination(destinations, .about)
    ]
    #else
    let systemDestinations = [
        settingsDestination(destinations, .advanced),
        settingsDestination(destinations, .license),
        settingsDestination(destinations, .about)
    ]
    #endif

    return [
        SettingsDestinationSection(
            id: "home",
            destinations: [settingsDestination(destinations, .home)]
        ),
        SettingsDestinationSection(
            id: "core",
            destinations: coreDestinations
        ),
        SettingsDestinationSection(
            id: "workspace",
            destinations: workspaceDestinations
        ),
        SettingsDestinationSection(
            id: "integrations",
            destinations: integrationDestinations
        ),
        SettingsDestinationSection(
            id: "system",
            destinations: systemDestinations
        )
    ]
}

private struct SettingsSidebarShell<DetailContent: View>: View {
    @Binding var selectedTab: SettingsTab
    let sections: [SettingsDestinationSection]
    let detail: (SettingsTab) -> DetailContent

    @State private var isSidebarVisible = true
    @State private var sidebarSearchText = ""

    var body: some View {
        HStack(spacing: 0) {
            if isSidebarVisible {
                SettingsSidebarContent(
                    selectedTab: $selectedTab,
                    sidebarSearchText: $sidebarSearchText,
                    sections: sections
                )
                .frame(width: 240)

                Divider()
            }

            detail(selectedTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        // macOS 14 glitches when the default NavigationSplitView sidebar reveal animates.
        // Use a custom zero-duration toggle instead.
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(action: toggleSidebar) {
                    Image(systemName: "sidebar.leading")
                }
                .help(localizedAppText("Toggle Sidebar", de: "Seitenleiste ein-/ausblenden"))
                .accessibilityLabel(localizedAppText("Toggle Sidebar", de: "Seitenleiste ein-/ausblenden"))
            }
        }
    }

    private func toggleSidebar() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            withAnimation(nil) {
                isSidebarVisible.toggle()
            }
        }
    }
}

private struct SettingsSidebarRow: View {
    let destination: SettingsDestination
    let isSelected: Bool

    // Incremented each time this row becomes selected, to fire the icon bounce
    // only when the tab is pressed (not when it is deselected).
    @State private var bounceTrigger = 0
    // The List applies its restored selection after the rows are created, so a
    // freshly opened sidebar sees a false->true transition for the selected row.
    // Gate the bounce on this flag so only genuine in-session selections animate.
    @State private var hasAppeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            if let moduleEngineIcon {
                Label {
                    Text(destination.title)
                } icon: {
                    moduleEngineIcon
                        .frame(width: 18, height: 18)
                        // Decorative next to the engine's name.
                        .accessibilityHidden(true)
                }
            } else if destination.iconURL != nil {
                Label {
                    Text(destination.title)
                } icon: {
                    SettingsSidebarPluginIcon(destination: destination)
                }
            } else {
                Label(destination.title, systemImage: destination.systemImage)
                    .symbolEffect(.bounce, value: bounceTrigger)
            }

            Spacer(minLength: 8)

            if destination.hasUpdate {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
                    .help(localizedAppText("Update available", de: "Update verfügbar", ja: "アップデートがあります"))
                    // Read as the row's value instead.
                    .accessibilityHidden(true)
            }

            if let badge = destination.badge {
                SettingsSidebarBadge(count: badge)
                    .accessibilityHidden(true)
            }
        }
        .opacity(destination.isDimmed && !isSelected ? 0.5 : 1)
        .contentShape(Rectangle())
        // One text element per row, named by its title. The update badge and the
        // dimmed look of a disabled plugin become its value. SwiftUI keeps the
        // outline row itself unnamed; VoiceOver reads this element for the row.
        .accessibilityElement(children: .combine)
        .modifier(SettingsSidebarRowStatus(status: accessibilityStatus))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onChange(of: isSelected) { _, selected in
            guard hasAppeared, selected, !reduceMotion else { return }
            bounceTrigger += 1
        }
        .onAppear {
            DispatchQueue.main.async { hasAppeared = true }
        }
    }

    /// The logo a module's engine draws, or nil for the generic icon.
    private var moduleEngineIcon: AnyView? {
        guard let id = destination.moduleEngineID else { return nil }
        return PluginManager.shared.loadedPlugins.first { $0.id == id }?.moduleEngineAdapter?.makeIcon()
    }

    private var accessibilityStatus: String {
        var parts: [String] = []
        if destination.isDimmed {
            parts.append(localizedAppText("Disabled", de: "Deaktiviert", ja: "無効", zh: "已停用"))
        }
        if destination.hasUpdate {
            parts.append(localizedAppText("Update available", de: "Update verfügbar", ja: "アップデートがあります", zh: "有可用更新"))
        }
        if let badge = destination.badge {
            parts.append(localizedAppText(
                "\(badge) updates",
                de: "\(badge) Updates",
                ja: "\(badge)件の更新",
                zh: "\(badge) 个更新",
                es: "\(badge) actualizaciones",
                ru: "Доступно обновлений: \(badge)"
            ))
        }
        return parts.joined(separator: ", ")
    }
}

/// Sets the row's status as its value only when there is one. An empty value
/// would replace the title, which UI scripting reads as the row text.
private struct SettingsSidebarRowStatus: ViewModifier {
    let status: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if status.isEmpty {
            content
        } else {
            content.accessibilityValue(status)
        }
    }
}

/// The plugin's own logo, so installed plugins are recognizable in the sidebar.
private struct SettingsSidebarPluginIcon: View {
    let destination: SettingsDestination

    @Environment(\.colorScheme) private var colorScheme
    @State private var image: NSImage?

    private static let cache = NSCache<NSURL, NSImage>()

    private var resolvedURL: URL? {
        colorScheme == .dark ? destination.darkIconURL ?? destination.iconURL : destination.iconURL
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
            } else {
                Image(systemName: destination.systemImage)
            }
        }
        // Decorative next to the plugin name.
        .accessibilityHidden(true)
        .task(id: resolvedURL) {
            guard let resolvedURL else {
                image = nil
                return
            }
            if let cached = Self.cache.object(forKey: resolvedURL as NSURL) {
                image = cached
                return
            }

            var request = URLRequest(url: resolvedURL)
            request.timeoutInterval = 15
            let data = try? await URLSession.shared.data(for: request).0
            guard !Task.isCancelled, let loaded = data.flatMap(NSImage.init(data:)) else { return }
            Self.cache.setObject(loaded, forKey: resolvedURL as NSURL)
            image = loaded
        }
    }
}

private struct SettingsSidebarBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.tertiary, in: Capsule())
            .foregroundStyle(.secondary)
    }
}

/// Tells a view about changes of the few values it shows of an object that changes often.
///
/// `DictationViewModel` reports about 50 changes during a dictation, and the Dictation page shows
/// none of them. Every redraw of that page costs CPU time, and SwiftUI keeps some memory for it
/// until the page goes away.
@MainActor
final class ShownValueChanges<Object: ObservableObject>: ObservableObject {
    private var subscription: AnyCancellable?

    init(of object: Object, _ values: @escaping @MainActor (Object) -> [AnyHashable]) {
        var shown = values(object)
        // The object reports a change before it has the new value.
        subscription = object.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak object] _ in
                MainActor.assumeIsolated {
                    guard let self, let object else { return }
                    let current = values(object)
                    guard current != shown else { return }
                    shown = current
                    self.objectWillChange.send()
                }
            }
    }
}

struct RecordingSettingsView: View {
    private let dictation = DictationViewModel.shared
    /// Everything this page shows of the dictation view model. A new control needs its value here.
    @StateObject private var dictationChanges = ShownValueChanges(of: DictationViewModel.shared) { dictation in
        var values: [AnyHashable] = [
            dictation.microphoneGainMode, dictation.microphoneManualGainDB,
            dictation.toggleSilenceStopEnabled, dictation.toggleSilenceStopDuration,
            dictation.soundFeedbackEnabled, dictation.soundFeedbackVolume,
            dictation.preserveClipboard, dictation.mediaPauseEnabled,
            dictation.audioDuckingEnabled, dictation.audioDuckingLevel,
            dictation.needsMicPermission, dictation.needsAccessibilityPermission
        ]
#if APPSTORE
        values.append(dictation.needsInputMonitoringPermission)
#endif
        return values
    }
    @ObservedObject private var settings = SettingsViewModel.shared
    @ObservedObject private var audioDevice = ServiceContainer.shared.audioDeviceService
    @ObservedObject private var pluginManager = PluginManager.shared
    @ObservedObject private var modelManager = ServiceContainer.shared.modelManagerService
    @State private var customSounds: [String] = SoundChoice.installedCustomSounds()
    @State private var draggedInputDevicePriorityItem: AudioInputDevicePriorityItem?
    @AppStorage(UserDefaultsKeys.airPodsInstantStartEnabled) private var bluetoothInstantStartEnabled = false
    @AppStorage(UserDefaultsKeys.microphonePrerollEnabled) private var microphonePrerollEnabled = false
    @AppStorage(UserDefaultsKeys.transcriptionNumberNormalizationEnabled) private var numberNormalizationEnabled = true
    @AppStorage(UserDefaultsKeys.greetingCommaRemovalEnabled) private var greetingCommaRemovalEnabled = true
    @AppStorage(UserDefaultsKeys.greetingLineBreaksEnabled)
    private var greetingLineBreaksEnabled = GreetingLineBreaker.isEnabledByDefault
    @AppStorage(UserDefaultsKeys.automaticParagraphsEnabled)
    private var automaticParagraphsEnabled = ParagraphBreaker.isEnabledByDefault
    @AppStorage(UserDefaultsKeys.transcriptionNumberNormalizationMinimumValue)
    private var numberNormalizationMinimumValue = TranscriptionNormalizationService.defaultNumberNormalizationMinimumValue
    private let soundService = ServiceContainer.shared.soundService
    private let audioRecordingService = ServiceContainer.shared.audioRecordingService

    private var dictationBindings: ObservedObject<DictationViewModel>.Wrapper {
        ObservedObject(wrappedValue: dictation).projectedValue
    }

    private var needsPermissions: Bool {
#if APPSTORE
        dictation.needsMicPermission || dictation.needsAccessibilityPermission
            || dictation.needsInputMonitoringPermission
#else
        dictation.needsMicPermission || dictation.needsAccessibilityPermission
#endif
    }

    private var usesBluetoothInput: Bool {
        let selection = audioDevice.resolvedRecordingInputSelection()
        return selection.usesBluetoothTransport
    }

    private func transcriptionAuthNotice(for engines: [TranscriptionEnginePlugin]) -> String? {
        engines
            .map { modelManager.transcriptionAuthStatus(for: $0) }
            .first { !$0.isAvailable }?
            .unavailableReason
    }

    /// The picker shows the engine dictation uses right now. While that is a
    /// temporary fallback, this names the saved default engine (#1549).
    private var unavailableSavedEngineNotice: String? {
        guard let savedEngine = modelManager.unavailableSavedEngine else { return nil }
        return DefaultEngineChoice.unavailableSavedEngineNotice(
            savedEngineName: savedEngine.displayName,
            fallbackEngineName: modelManager.defaultEngine?.providerDisplayName
        )
    }

    /// Also shown when no engine is left, so the saved choice is still named.
    @ViewBuilder
    private var unavailableSavedEngineLabel: some View {
        if let notice = unavailableSavedEngineNotice {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private func enginePickerLabel(for engine: TranscriptionEnginePlugin) -> some View {
        let authStatus = modelManager.transcriptionAuthStatus(for: engine)
        EngineNameLabel(
            engine: engine,
            note: !authStatus.isAvailable
                ? String(localized: "unavailable")
                : (!engine.isConfigured ? String(localized: "not ready") : nil)
        )
    }

    private var inputDeviceSelectionBinding: Binding<String?> {
        Binding(
            get: { audioDevice.selectedDeviceUID },
            set: { newValue in
                if let newValue {
                    audioDevice.selectInputDeviceAsPrimary(newValue)
                } else {
                    audioDevice.clearInputDevicePriorityList()
                }
            }
        )
    }

    @ViewBuilder
    private var microphonePriorityEditor: some View {
        if shouldShowMicrophonePriorityList {
            LabeledContent(String(localized: "Microphone Priority")) {
                VStack(alignment: .trailing, spacing: 6) {
                    microphonePriorityList
                        .frame(maxWidth: 560, alignment: .leading)

                    microphonePriorityAddMenu
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            HStack {
                Spacer()
                microphonePriorityAddMenu
            }
        }
    }

    private var shouldShowMicrophonePriorityList: Bool {
        let priorityList = audioDevice.inputDevicePriorityList
        guard priorityList.count == 1, let item = priorityList.first else {
            return priorityList.count > 1
        }

        return !audioDevice.isInputDevicePriorityItemAvailable(item)
    }

    @ViewBuilder
    private var microphonePriorityList: some View {
        if !audioDevice.inputDevicePriorityList.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(audioDevice.inputDevicePriorityList.enumerated()), id: \.element.id) { index, item in
                    microphonePriorityRow(index: index, item: item)
                        .onDrag {
                            draggedInputDevicePriorityItem = item
                            return NSItemProvider(object: item.uid as NSString)
                        }
                        .onDrop(
                            of: ["public.text"],
                            delegate: MicrophonePriorityDropDelegate(
                                item: item,
                                audioDevice: audioDevice,
                                draggedItem: $draggedInputDevicePriorityItem
                            )
                        )

                    if index < audioDevice.inputDevicePriorityList.count - 1 {
                        Divider()
                            .padding(.leading, 40)
                    }
                }
            }
        }
    }

    private var microphonePriorityAddMenu: some View {
        Menu {
            if audioDevice.inputDevicePriorityCandidates.isEmpty {
                Text(String(localized: "No more microphones"))
            } else {
                ForEach(audioDevice.inputDevicePriorityCandidates) { device in
                    Button(audioDevice.displayName(for: device)) {
                        audioDevice.addInputDeviceToPriorityList(device)
                    }
                }
            }
        } label: {
            Label(String(localized: "Add Microphone"), systemImage: "plus")
                .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .help(String(localized: "Add Microphone"))
    }

    private func microphonePriorityRow(index: Int, item: AudioInputDevicePriorityItem) -> some View {
        let isAvailable = audioDevice.isInputDevicePriorityItemAvailable(item)
        let canMoveUp = index > 0
        let canMoveDown = index < audioDevice.inputDevicePriorityList.count - 1

        let deviceName = audioDevice.displayName(for: item)

        return HStack(spacing: 8) {
            // The grip only hints at dragging; VoiceOver users reorder with the
            // row's Move Up / Move Down actions.
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 12)
                .accessibilityHidden(true)

            HStack(spacing: 8) {
                Text("\(index + 1).")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 20, alignment: .trailing)

                Text(deviceName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !isAvailable {
                    Text(String(localized: "Disconnected"))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(deviceName)
            .accessibilityValue(microphonePriorityAccessibilityValue(index: index, isAvailable: isAvailable))
            .accessibilityAddTraits(.isStaticText)

            Spacer(minLength: 8)

            Button {
                audioDevice.removeInputDevicePriorityItem(item)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .font(.system(size: 13))
            .help(String(localized: "Remove microphone"))
            .accessibilityLabel(localizedAppText(
                "Remove \(deviceName)",
                de: "\(deviceName) entfernen",
                ja: "\(deviceName)を削除",
                zh: "移除\(deviceName)",
                es: "Quitar \(deviceName)",
                ru: "Удалить «\(deviceName)»"
            ))
        }
        .padding(.vertical, 3)
        .frame(minHeight: 24)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                moveMicrophonePriorityItemUp(item)
            } label: {
                Label(String(localized: "Move Up"), systemImage: "chevron.up")
            }
            .disabled(!canMoveUp)

            Button {
                moveMicrophonePriorityItemDown(item)
            } label: {
                Label(String(localized: "Move Down"), systemImage: "chevron.down")
            }
            .disabled(!canMoveDown)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(deviceName)
        .modifier(MicrophonePriorityAccessibilityActions(
            canMoveUp: canMoveUp,
            canMoveDown: canMoveDown,
            moveUp: { moveMicrophonePriorityItemUp(item) },
            moveDown: { moveMicrophonePriorityItemDown(item) }
        ))
    }

    private func microphonePriorityAccessibilityValue(index: Int, isAvailable: Bool) -> String {
        let position = localizedAppText(
            "Priority \(index + 1) of \(audioDevice.inputDevicePriorityList.count)",
            de: "Priorität \(index + 1) von \(audioDevice.inputDevicePriorityList.count)",
            ja: "優先順位 \(index + 1)/\(audioDevice.inputDevicePriorityList.count)",
            zh: "优先级 \(index + 1)/\(audioDevice.inputDevicePriorityList.count)",
            es: "Prioridad \(index + 1) de \(audioDevice.inputDevicePriorityList.count)",
            ru: "Приоритет: \(index + 1) из \(audioDevice.inputDevicePriorityList.count)"
        )
        guard !isAvailable else { return position }
        return "\(position), \(String(localized: "Disconnected"))"
    }

    private func moveMicrophonePriorityItemUp(_ item: AudioInputDevicePriorityItem) {
        guard let index = audioDevice.inputDevicePriorityList.firstIndex(of: item),
              index > 0 else { return }

        audioDevice.moveInputDevicePriorityItems(from: IndexSet(integer: index), to: index - 1)
    }

    private func moveMicrophonePriorityItemDown(_ item: AudioInputDevicePriorityItem) {
        guard let index = audioDevice.inputDevicePriorityList.firstIndex(of: item),
              index < audioDevice.inputDevicePriorityList.count - 1 else { return }

        audioDevice.moveInputDevicePriorityItems(from: IndexSet(integer: index), to: index + 2)
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(String(localized: "Dictation"))
            Divider()

            Form {
                if needsPermissions {
                    PermissionsBanner(dictation: dictation)
                }

                Section(String(localized: "Spoken Language")) {
                LanguageSelectionEditor(
                    selection: $settings.languageSelection,
                    availableLanguages: settings.availableLanguages,
                    hintBehavior: LanguageSelectionHintBehavior(engine: settings.activeTranscriptionEngine),
                    autoDetectionBehavior: LanguageAutoDetectionBehavior(engine: settings.activeTranscriptionEngine)
                )

                Text(String(localized: "Controls push-to-talk dictation, workflows that inherit the global spoken language, and CLI/API defaults when they use app defaults. Recorder and Recovery have separate language settings."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

                Section(String(localized: "Engine")) {
                let engines = pluginManager.transcriptionEngines
                if engines.isEmpty {
                    Text(String(localized: "No transcription engines installed. Install engines via Integrations."))
                        .foregroundStyle(.secondary)

                    unavailableSavedEngineLabel
                } else {
                    // Shows the engine dictation uses right now, which can be a
                    // temporary fallback; only a choice made here is saved (#1533).
                    Picker(String(localized: "Default Engine"), selection: Binding(
                        get: { modelManager.selectedProviderId },
                        set: { newValue in
                            if let newValue { modelManager.selectProvider(newValue) }
                        }
                    )) {
                        Text(String(localized: "None")).tag(nil as String?)
                        Divider()
                        ForEach(engines, id: \.providerId) { engine in
                            enginePickerLabel(for: engine)
                                .tag(engine.providerId as String?)
                                .disabled(!modelManager.canUseForTranscription(engine))
                        }
                    }
                    .disabled(pluginManager.selectionPolicy.enforcesTranscription)
                    .managedLockAccessibilityHint(
                        isLocked: pluginManager.selectionPolicy.enforcesTranscription,
                        reason: pluginManager.enforcedTranscriptionResolution?.unavailableReason
                    )

                    if let enforced = pluginManager.enforcedTranscriptionResolution {
                        ManagedByOrganizationLabel(text: enforced.unavailableReason ?? String(localized: "Managed by your organization."))
                    }

                    unavailableSavedEngineLabel

                    if let notice = transcriptionAuthNotice(for: engines) {
                        Label(notice, systemImage: "key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let providerId = modelManager.selectedProviderId,
                       let engine = pluginManager.transcriptionEngine(for: providerId),
                       modelManager.canUseForTranscription(engine) {
                        let models = engine.transcriptionModels
                        if models.count > 1 {
                            Picker(String(localized: "Model"), selection: Binding(
                                get: { engine.selectedModelId },
                                // Changing the model keeps the saved engine as it is.
                                set: { if let id = $0 { modelManager.selectModel(id, of: providerId) } }
                            )) {
                                ForEach(models, id: \.id) { model in
                                    Text(model.displayName).tag(model.id as String?)
                                }
                            }
                            .disabled(pluginManager.selectionPolicy.enforcesTranscription)
                            .managedLockAccessibilityHint(
                                isLocked: pluginManager.selectionPolicy.enforcesTranscription,
                                reason: pluginManager.enforcedTranscriptionResolution?.unavailableReason
                            )
                        }
                    }

                }
            }

                Section(String(localized: "Microphone")) {
                Picker(String(localized: "Input Device"), selection: inputDeviceSelectionBinding) {
                    Text(String(localized: "System Default")).tag(nil as String?)
                    Divider()
                    ForEach(audioDevice.inputDevices) { device in
                        Text(audioDevice.displayName(for: device)).tag(device.uid as String?)
                    }
                }

                microphonePriorityEditor

                if usesBluetoothInput {
                    Toggle(
                        String(localized: "Faster Bluetooth start"),
                        isOn: $bluetoothInstantStartEnabled
                    )
                    .onChange(of: bluetoothInstantStartEnabled) { _, _ in
                        audioRecordingService.handleBluetoothInstantStartPreferenceChange()
                    }

                    Text(String(localized: "Keeps the Bluetooth microphone active between dictations. Audio between dictations is discarded. This shows the orange microphone indicator, uses more battery, and keeps headset audio in call-quality mode."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Toggle(
                        String(localized: "Start speaking right away"),
                        isOn: $microphonePrerollEnabled
                    )
                    .onChange(of: microphonePrerollEnabled) { _, _ in
                        audioRecordingService.handleMicrophonePrerollPreferenceChange()
                    }

                    Text(String(localized: "Keeps the microphone running between dictations and holds the last half second of audio in memory only, so your first words are not cut off. Nothing is saved, sent, or processed until you start dictating. The orange microphone indicator stays on while this is enabled."))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text(String(localized: "On Macs where the built-in microphone needs voice processing, it cannot stay active between dictations. This setting has no effect there; choose another microphone to use it."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let message = audioDevice.selectedDeviceStatusMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .font(.caption)
                }

                Picker(selection: dictationBindings.microphoneGainMode) {
                    ForEach(MicrophoneGainMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    SettingsInfoLabel(
                        title: localizedAppText(
                            "Microphone gain",
                            de: "Mikrofonverstärkung",
                            es: "Ganancia del micrófono",
                            ru: "Усиление микрофона"
                        ),
                        info: localizedAppText(
                            "Raises the microphone level before the level meter, the live preview and transcription. Automatic (Whisper Mode) lifts quiet speech on its own. Manual adds a fixed boost; a limiter keeps loud sounds from clipping. Louder settings also raise room noise. Use Test Microphone to check the level.",
                            de: "Hebt den Mikrofonpegel vor Pegelanzeige, Live-Vorschau und Transkription an. Automatisch (Whisper-Modus) hebt leise Sprache selbstständig an. Manuell verstärkt um einen festen Wert; ein Limiter verhindert Übersteuerung bei lauten Geräuschen. Höhere Werte verstärken auch Umgebungsgeräusche. Mit „Mikrofon testen“ lässt sich der Pegel prüfen.",
                            es: "Sube el nivel del micrófono antes del medidor de nivel, la vista previa en vivo y la transcripción. Automático (modo Whisper) sube la voz baja por sí solo. Manual aplica un aumento fijo; un limitador evita que los sonidos fuertes saturen. Los valores altos también suben el ruido de la sala. Usa Probar micrófono para comprobar el nivel.",
                            ru: "Усиливает сигнал микрофона до того, как он попадёт на индикатор уровня, в предпросмотр и на расшифровку. В режиме «Авто (режим шёпота)» тихая речь усиливается автоматически. В ручном режиме усиление фиксированное, а ограничитель защищает громкие звуки от искажений. Чем выше усиление, тем заметнее фоновый шум. Чтобы проверить уровень сигнала, нажмите «Проверить микрофон»."
                        )
                    )
                }

                if dictation.microphoneGainMode == .manual {
                    LabeledContent(localizedAppText("Boost", de: "Verstärkung", es: "Aumento", ru: "Усиление")) {
                        HStack(spacing: 8) {
                            Slider(
                                value: dictationBindings.microphoneManualGainDB,
                                in: MicrophoneGainSetting.manualGainRangeDB,
                                step: 1
                            )
                            .accessibilityLabel(localizedAppText(
                                "Microphone boost",
                                de: "Mikrofonverstärkung",
                                es: "Aumento del micrófono",
                                ru: "Усиление микрофона"
                            ))
                            .accessibilityValue(MicrophoneGainSetting.formattedGainDB(dictation.microphoneManualGainDB))

                            Text(MicrophoneGainSetting.formattedGainDB(dictation.microphoneManualGainDB))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 48, alignment: .trailing)
                                .accessibilityHidden(true)
                        }
                    }
                }

                if audioDevice.isPreviewActive {
                    HStack(spacing: 8) {
                        Image(systemName: "mic.fill")
                            .foregroundStyle(.secondary)
                            .font(.caption)

                        AudioWaveformView(
                            audioLevel: audioDevice.previewAudioLevel,
                            isSetup: false,
                            compact: true,
                            color: .green
                        )
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(AudioWaveformView.levelAccessibilityLabel)
                    .accessibilityValue(AudioWaveformView.levelAccessibilityValue(audioDevice.previewAudioLevel))
                    .accessibilityAddTraits([.isStaticText, .updatesFrequently])
                }

                Button(audioDevice.isPreviewActive
                    ? String(localized: "Stop Preview")
                    : String(localized: "Test Microphone")
                ) {
                    if audioDevice.isPreviewActive {
                        audioDevice.stopPreview()
                    } else {
                        audioDevice.startPreview()
                    }
                }
                .disabled(!audioDevice.isPreviewActive && dictation.needsMicPermission)

                if let error = audioDevice.previewError {
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                }

                if let name = audioDevice.disconnectedDeviceName {
                    Label(
                        String(localized: "Microphone disconnected. Falling back to system default."),
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(.orange)
                    .font(.caption)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                            if audioDevice.disconnectedDeviceName == name {
                                audioDevice.disconnectedDeviceName = nil
                            }
                        }
                    }
                }
            }

                Section(String(localized: "Toggle Mode")) {
                Toggle(
                    String(localized: "Stop recording after silence"),
                    isOn: dictationBindings.toggleSilenceStopEnabled
                )

                if dictation.toggleSilenceStopEnabled {
                    SilenceDurationField(duration: dictationBindings.toggleSilenceStopDuration)
                }

                Text(String(localized: "Ends a toggle dictation once you stay silent for the chosen duration, then transcribes and inserts it as usual. The indicator counts down before it stops; keep talking to continue recording. It never stops before you start speaking. Push-to-talk and holding the Hybrid shortcut are not affected."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

                Section(String(localized: "Sound")) {
                Toggle(String(localized: "Play sound feedback"), isOn: dictationBindings.soundFeedbackEnabled)

                if dictation.soundFeedbackEnabled {
                    LabeledContent(String(localized: "Volume", comment: "Label of the sound cue volume slider in Settings › Sound.")) {
                        HStack {
                            Image(systemName: "speaker.fill")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Slider(value: dictationBindings.soundFeedbackVolume, in: 0...1) { isEditing in
                                // Letting go plays a cue at the new volume.
                                if !isEditing {
                                    soundService.play(.recordingStarted, enabled: true)
                                }
                            }
                            .accessibilityLabel(String(
                                localized: "Sound feedback volume",
                                comment: "Accessibility label of the sound cue volume slider in Settings › Sound."
                            ))
                            .accessibilityValue(
                                dictation.soundFeedbackVolume.formatted(.percent.precision(.fractionLength(0)))
                            )
                            Image(systemName: "speaker.wave.3.fill")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    SoundEventPicker(event: .recordingStarted, soundService: soundService, customSounds: $customSounds)
                    SoundEventPicker(event: .transcriptionSuccess, soundService: soundService, customSounds: $customSounds)
                    SoundEventPicker(event: .error, soundService: soundService, customSounds: $customSounds)
                }

                Text(String(localized: "Plays a sound when recording starts and when transcription completes."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

            }

                // A clipboard-only App Store build leaves every dictation on the clipboard.
                if TextInsertionService.canEnableAutomaticPaste {
                    Section(String(localized: "Clipboard")) {
                        Toggle(String(localized: "Preserve clipboard content"), isOn: dictationBindings.preserveClipboard)

                        Text(String(localized: "Restores your clipboard after text insertion. Without this, your clipboard contains the transcribed text after dictation."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    TerminalAppsSettingsSection()
                }

                Section(String(localized: "Output Formatting")) {
                Toggle(String(localized: "App-aware formatting"), isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: UserDefaultsKeys.appFormattingEnabled) },
                    set: { UserDefaults.standard.set($0, forKey: UserDefaultsKeys.appFormattingEnabled) }
                ))

                Text(String(localized: "When enabled, TypeWhisper uses target-app rules and available cursor context for smarter insertion. Workflow output format settings still choose the inserted format for each workflow."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(String(localized: "Normalize spoken numbers to digits"), isOn: $numberNormalizationEnabled)

                Picker(String(localized: "Convert numbers to digits"), selection: $numberNormalizationMinimumValue) {
                    Text(String(localized: "Always")).tag(0)
                    Text(String(localized: "10 and above")).tag(10)
                    Text(String(localized: "100 and above")).tag(100)
                }
                .disabled(!numberNormalizationEnabled)

                Text(String(localized: "Smaller numbers stay as spoken words. Decimals and digit sequences still convert to digits. Existing digits stay unchanged."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(String(localized: "Strip final period from standalone values"), isOn: Binding(
                    get: { UserDefaults.standard.bool(forKey: UserDefaultsKeys.stripFinalPeriodFromStandaloneValuesEnabled) },
                    set: { UserDefaults.standard.set($0, forKey: UserDefaultsKeys.stripFinalPeriodFromStandaloneValuesEnabled) }
                ))

                Text(String(localized: "Removes a model-added period when a dictated email address, URL, number, or version string is inserted on its own, keeping the value usable in form fields. Abbreviations, dates, and sentences are left alone."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(String(localized: "Remove comma between greeting and name"), isOn: $greetingCommaRemovalEnabled)

                Text(String(localized: "Writes “Hi, Anna” as “Hi Anna” when a dictated line starts with an English or German greeting and a name. Sentences such as “Hi, how are you” keep their comma."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(String(localized: "Put greeting and sign-off on their own lines"), isOn: $greetingLineBreaksEnabled)

                Text(String(localized: "Lays out a dictated message like an email: “Hi Anna,” gets its own line with a blank line after it, and “Best regards, Paul” ends the message on two lines. Works in English, German, Spanish, French and Italian. Chats, terminals and code editors keep the text as dictated."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(String(localized: "Split long dictations into paragraphs"), isOn: $automaticParagraphsEnabled)

                Text(String(localized: "Starts a new paragraph at English and German phrases that open a topic, such as “As for the costs”, and otherwise after 60 to 90 words. Text stays as it is in chats, terminals and code editors, in workflows that use a language model, and when the engine sets line breaks itself."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

                Section(String(localized: "Audio Ducking")) {
                Toggle(String(localized: "Reduce system volume during recording"), isOn: dictationBindings.audioDuckingEnabled)

                if dictation.audioDuckingEnabled {
                    HStack {
                        Image(systemName: "speaker.slash")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Slider(value: dictationBindings.audioDuckingLevel, in: 0...0.5, step: 0.05)
                            .accessibilityLabel(localizedAppText(
                                "Volume during recording",
                                de: "Lautstärke während der Aufnahme",
                                ja: "録音中の音量",
                                zh: "录音期间的音量"
                            ))
                            .accessibilityValue(
                                dictation.audioDuckingLevel.formatted(.percent.precision(.fractionLength(0)))
                            )
                        Image(systemName: "speaker.wave.2")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }

                    Text(String(localized: "Percentage of your current volume to use during recording. 0% mutes completely."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

                Section(String(localized: "Media Pause")) {
                Toggle(String(localized: "Pause media playback during recording"), isOn: dictationBindings.mediaPauseEnabled)

                Text(String(localized: "Automatically pauses music and videos while recording and resumes when done. Uses macOS system media controls - may not work with all apps."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

                if needsPermissions {
                    Section(String(localized: "Permissions")) {
                    if dictation.needsMicPermission {
                        HStack {
                            Label(
                                String(localized: "Microphone"),
                                systemImage: "mic.slash"
                            )
                            .foregroundStyle(.orange)

                            Spacer()

                            Button(String(localized: "Grant Access")) {
                                dictation.requestMicPermission()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .onAppear { dictation.requestMicPermissionIfUndetermined() }
                    }

#if APPSTORE
                    if dictation.needsAccessibilityPermission {
                        AppStorePermissionRow(
                            dictation: dictation,
                            kind: .accessibility,
                            titleStyle: .short,
                            labelColor: .orange
                        )
                    }

                    if dictation.needsInputMonitoringPermission {
                        AppStorePermissionRow(
                            dictation: dictation,
                            kind: .inputMonitoring,
                            titleStyle: .short,
                            labelColor: .orange
                        )
                    }
#else
                    if dictation.needsAccessibilityPermission {
                        HStack {
                            Label(
                                AccessibilityPermissionPane.localizedName(),
                                systemImage: "lock.shield"
                            )
                            .foregroundStyle(.orange)

                            Spacer()

                            Button(String(localized: "Grant Access")) {
                                dictation.requestAccessibilityPermission()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
#endif
                    }
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
            .padding(.bottom, SettingsLayoutMetrics.pagePadding)
        }
        .frame(minWidth: 500, minHeight: 300)
        .onAppear {
            modelManager.restoreProviderSelection()
            customSounds = SoundChoice.installedCustomSounds()
        }
    }

}

// MARK: - Terminal Apps

/// Terminals the user adds to the built-in ones (#1974). TypeWhisper pastes into them instead of
/// writing through accessibility, and an unchanged window after the paste does not count as a
/// missed text field. The list lives in UserDefaults, so a restored backup shows up here too.
private struct TerminalAppsSettingsSection: View {
    @ObservedObject private var installedAppsViewModel = ServiceContainer.shared.installedAppsViewModel
    @State private var bundleIdentifiers = TerminalAppsSettingsSection.savedBundleIdentifiers()
    @State private var isPickingApps = false

    var body: some View {
        Section(String(localized: "Terminal Apps")) {
            ForEach(bundleIdentifiers, id: \.self) { bundleId in
                WorkflowSelectionRow(
                    title: appName(for: bundleId),
                    subtitle: bundleId,
                    icon: installedApp(for: bundleId)?.icon
                ) {
                    bundleIdentifiers.removeAll { $0 == bundleId }
                }
            }

            Button(String(localized: "Select Apps…")) {
                isPickingApps = true
            }
            .sheet(isPresented: $isPickingApps) {
                WorkflowAppPickerSheet(
                    installedApps: installedAppsViewModel.installedApps,
                    selectedBundleIdentifiers: $bundleIdentifiers
                )
            }

            Text(String(localized: "TypeWhisper pastes dictations into terminal apps and does not report “No text field detected” for them, because a terminal often shows pasted text only once the shell echoes it. Terminal, iTerm2, WezTerm, Warp, Ghostty, cmux and agterm are always included. Add another terminal if dictating into it ends with that message."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .task {
            await installedAppsViewModel.loadIfNeeded()
        }
        .onAppear {
            bundleIdentifiers = Self.savedBundleIdentifiers()
        }
        // A backup restored while this page stays open changes the saved list; editing a stale
        // copy would drop the restored terminals.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            let saved = Self.savedBundleIdentifiers()
            if saved != bundleIdentifiers { bundleIdentifiers = saved }
        }
        .onChange(of: bundleIdentifiers) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: UserDefaultsKeys.terminalAppBundleIdentifiers)
        }
    }

    private static func savedBundleIdentifiers() -> [String] {
        UserDefaults.standard.stringArray(forKey: UserDefaultsKeys.terminalAppBundleIdentifiers) ?? []
    }

    private func installedApp(for bundleId: String) -> InstalledApp? {
        installedAppsViewModel.installedApps.first { $0.id == bundleId }
    }

    private func appName(for bundleId: String) -> String {
        installedApp(for: bundleId)?.name ?? workflowAppDisplayName(for: bundleId)
    }
}

// MARK: - Silence Duration

/// Seconds of silence that end a toggle dictation (#1023), typed as a number. The value
/// applies on Return or when the field loses focus; anything outside 1 to 10 seconds is
/// clamped, and text without a number restores the saved value.
private struct SilenceDurationField: View {
    @Binding var duration: TimeInterval
    @State private var text = ""
    @FocusState private var isFocused: Bool

    private var locale: Locale {
        Locale(identifier: preferredAppLanguageCode())
    }

    var body: some View {
        LabeledContent(String(localized: "Silence duration")) {
            HStack(spacing: 6) {
                TextField(String(localized: "Silence duration"), text: $text)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 56)
                    .focused($isFocused)
                    .onSubmit(commit)
                    .accessibilityHint(String(localized: "Seconds, from 1 to 10"))
                Text(String(localized: "seconds"))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .onAppear {
            text = DictationSilenceDurationInput.text(for: duration, locale: locale)
        }
        .onChange(of: text) { _, newValue in
            let filtered = DictationSilenceDurationInput.filtered(newValue)
            if filtered != newValue {
                text = filtered
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused {
                commit()
            }
        }
        .onChange(of: duration) { _, newValue in
            guard !isFocused else { return }
            text = DictationSilenceDurationInput.text(for: newValue, locale: locale)
        }
        .onDisappear(perform: commit)
    }

    private func commit() {
        if let value = DictationSilenceDurationInput.duration(from: text), value != duration {
            duration = value
        }
        text = DictationSilenceDurationInput.text(for: duration, locale: locale)
    }
}

// MARK: - Sound Event Picker

private struct SoundEventPicker: View {
    let event: SoundEvent
    let soundService: SoundService
    @Binding var customSounds: [String]
    @State private var selection: String

    init(event: SoundEvent, soundService: SoundService, customSounds: Binding<[String]>) {
        self.event = event
        self.soundService = soundService
        self._customSounds = customSounds
        self._selection = State(initialValue: soundService.choice(for: event).storageKey)
    }

    var body: some View {
        HStack {
            Picker(event.displayName, selection: $selection) {
                Text(String(localized: "Default")).tag(event.defaultChoice.storageKey)

                Divider()

                ForEach(SoundChoice.bundledSounds, id: \.name) { sound in
                    Text(sound.displayName).tag(SoundChoice.bundled(sound.name).storageKey)
                }

                if !customSounds.isEmpty {
                    Divider()
                    ForEach(customSounds, id: \.self) { name in
                        Text(name).tag(SoundChoice.custom(name).storageKey)
                    }
                }

                Divider()

                ForEach(SoundChoice.systemSounds, id: \.self) { name in
                    Text(name).tag(SoundChoice.system(name).storageKey)
                }

                Divider()

                Text(String(localized: "None")).tag(SoundChoice.none.storageKey)
            }
            .onChange(of: selection) { _, newValue in
                let choice = SoundChoice(storageKey: newValue)
                soundService.updateChoice(for: event, choice: choice)
                soundService.preview(choice)
            }

            Button {
                soundService.preview(SoundChoice(storageKey: selection))
            } label: {
                Image(systemName: "speaker.wave.2")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Preview sound"))
            .accessibilityLabel(localizedAppText(
                "Preview sound for \(event.displayName)",
                de: "Sound für „\(event.displayName)“ abspielen",
                ja: "「\(event.displayName)」の音を再生",
                zh: "预览“\(event.displayName)”的声音",
                es: "Escuchar el sonido de \(event.displayName)",
                ru: "Прослушать звук для «\(event.displayName)»"
            ))

            Button {
                importCustomSound()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Add custom sound"))
            .accessibilityLabel(localizedAppText(
                "Add custom sound for \(event.displayName)",
                de: "Eigenen Sound für „\(event.displayName)“ hinzufügen",
                ja: "「\(event.displayName)」にカスタム音を追加",
                zh: "为“\(event.displayName)”添加自定义声音",
                es: "Agregar un sonido personalizado para \(event.displayName)",
                ru: "Добавить свой звук для «\(event.displayName)»"
            ))
        }
    }

    private func importCustomSound() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = SoundChoice.allowedContentTypes
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a sound file")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let filename = try soundService.importCustomSound(from: url)
            customSounds = SoundChoice.installedCustomSounds()
            selection = SoundChoice.custom(filename).storageKey
        } catch {
            // File copy failed - silently ignore
        }
    }
}

private struct MicrophonePriorityAccessibilityActions: ViewModifier {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let moveUp: () -> Void
    let moveDown: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if canMoveUp && canMoveDown {
            content
                .accessibilityAction(named: Text(String(localized: "Move Up")), moveUp)
                .accessibilityAction(named: Text(String(localized: "Move Down")), moveDown)
        } else if canMoveUp {
            content
                .accessibilityAction(named: Text(String(localized: "Move Up")), moveUp)
        } else if canMoveDown {
            content
                .accessibilityAction(named: Text(String(localized: "Move Down")), moveDown)
        } else {
            content
        }
    }
}

private struct MicrophonePriorityDropDelegate: DropDelegate {
    let item: AudioInputDevicePriorityItem
    let audioDevice: AudioDeviceService
    @Binding var draggedItem: AudioInputDevicePriorityItem?

    func dropEntered(info: DropInfo) {
        guard let draggedItem,
              draggedItem != item,
              let fromIndex = audioDevice.inputDevicePriorityList.firstIndex(of: draggedItem),
              let toIndex = audioDevice.inputDevicePriorityList.firstIndex(of: item) else { return }

        let destination = toIndex > fromIndex ? toIndex + 1 : toIndex
        audioDevice.moveInputDevicePriorityItems(from: IndexSet(integer: fromIndex), to: destination)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedItem = nil
        return true
    }
}

// MARK: - Permissions Banner

struct PermissionsBanner: View {
    @ObservedObject var dictation: DictationViewModel

    var body: some View {
        Section {
            if dictation.needsMicPermission {
                HStack {
                    Label(
                        String(localized: "Microphone access required"),
                        systemImage: "mic.slash"
                    )
                    .foregroundStyle(.red)

                    Spacer()

                    Button(String(localized: "Grant Access")) {
                        dictation.requestMicPermission()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .onAppear { dictation.requestMicPermissionIfUndetermined() }
            }

#if APPSTORE
            if dictation.needsAccessibilityPermission {
                AppStorePermissionRow(dictation: dictation, kind: .accessibility, labelColor: .red)
            }

            if dictation.needsInputMonitoringPermission {
                AppStorePermissionRow(dictation: dictation, kind: .inputMonitoring, labelColor: .red)
            }
#else
            if dictation.needsAccessibilityPermission {
                HStack {
                    Label(
                        AccessibilityPermissionPane.neededToPasteText(),
                        systemImage: "lock.shield"
                    )
                    .foregroundStyle(.red)

                    Spacer()

                    Button(String(localized: "Grant Access")) {
                        dictation.requestAccessibilityPermission()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
#endif
        }
    }
}
