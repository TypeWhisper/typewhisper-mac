import AppKit
import Foundation
import TypeWhisperPluginSDK
import os

/// Premium access as plugins read it on their own threads. The app updates it on the main actor.
final class PremiumAccessSnapshotStore: Sendable {
    struct Snapshot: Equatable, Sendable {
        var hasPremiumAccess = false
        var hasCommercialLicense = false
        var signedAccountEntitlement: String?
    }

    static let shared = PremiumAccessSnapshotStore()

    private let state: OSAllocatedUnfairLock<Snapshot>

    init(_ snapshot: Snapshot = Snapshot()) {
        state = OSAllocatedUnfairLock(initialState: snapshot)
    }

    var current: Snapshot {
        state.withLock { $0 }
    }

    /// Stores `snapshot` and returns whether it differs from the stored one.
    @discardableResult
    func update(_ snapshot: Snapshot) -> Bool {
        state.withLock { stored in
            guard stored != snapshot else { return false }
            stored = snapshot
            return true
        }
    }
}

private enum PassiveLoadedModelRestoreContext {
    @TaskLocal static var suppressLoadedModelDefault = false

    private static let synchronousActivationAccessKey = "com.typewhisper.host.loadedModel.synchronousActivationAccess"

    static var allowsLoadedModelDefaultInCurrentCallStack: Bool {
        Thread.current.threadDictionary[synchronousActivationAccessKey] as? Bool == true
    }

    static func withSynchronousLoadedModelDefaultAccess(_ body: () -> Void) {
        let threadDictionary = Thread.current.threadDictionary
        let previousValue = threadDictionary[synchronousActivationAccessKey]
        threadDictionary[synchronousActivationAccessKey] = true
        defer {
            if let previousValue {
                threadDictionary[synchronousActivationAccessKey] = previousValue
            } else {
                threadDictionary.removeObject(forKey: synchronousActivationAccessKey)
            }
        }

        body()
    }
}

final class HostServicesImpl: NSObject, HostServices, HostModelLifecyclePolicyProviding, HostModelAutoUnloadPolicyProviding, HostManagedPolicyProviding, HostPremiumAccessProviding, @unchecked Sendable {
    let pluginId: String
    let pluginDataDirectory: URL
    /// Whether this plugin backs the engine the user actually has selected,
    /// evaluated AT CALL TIME rather than captured once.
    ///
    /// *** IT MUST BE DYNAMIC. *** `ModelManagerService.selectProvider` writes
    /// `selectedEngine` at any moment and notifies no existing host, and at startup
    /// `restoreProviderSelection()` runs AFTER `scanAndLoadPlugins()` -- three lines
    /// apart in ServiceContainer -- so a value captured during activation can be
    /// stale before the app has finished launching. Several plugins also consult
    /// their host again later from their settings views. A snapshot would suppress
    /// restore for an engine selected afterwards, and permit it for one deselected
    /// since.
    ///
    /// Defaults to `{ true }`, the pre-existing behaviour, so any host built without
    /// this knowledge behaves exactly as before.
    private let backsSelectedEngine: @Sendable () -> Bool

    var backsSelectedTranscriptionEngine: Bool { backsSelectedEngine() }
    let eventBus: EventBusProtocol
    private let ruleNamesProvider: @MainActor () -> [String]
    private let workflowProvider: @MainActor () -> [PluginWorkflowInfo]

    private let policyStore: ManagedPolicySnapshotStore
    private let premiumAccessStore: PremiumAccessSnapshotStore
    private let locality: PluginLocality?
    /// The plugin's name for the label of a synced API key.
    private let pluginName: String?
    private let apiKeyVault: SharedAPIKeyVault
    /// Asks before a synced key is deleted on every device; returns whether to go ahead.
    private let confirmSharedKeyDeletion: @Sendable (_ providerName: String) -> Bool
    /// Called after the user kept a synced key, with this plugin's ID.
    private let sharedKeyDeletionCancelled: @Sendable (_ pluginId: String) -> Void

    init(
        pluginId: String,
        locality: PluginLocality? = nil,
        policyStore: ManagedPolicySnapshotStore = .shared,
        premiumAccessStore: PremiumAccessSnapshotStore = .shared,
        eventBus: EventBusProtocol,
        ruleNamesProvider: @escaping @MainActor () -> [String],
        workflowProvider: @escaping @MainActor () -> [PluginWorkflowInfo] = { [] },
        backsSelectedTranscriptionEngine: @escaping @Sendable () -> Bool = { true },
        pluginName: String? = nil,
        apiKeyVault: SharedAPIKeyVault = .shared,
        confirmSharedKeyDeletion: @escaping @Sendable (_ providerName: String) -> Bool = SharedAPIKeyDeletionPrompt.confirm,
        sharedKeyDeletionCancelled: @escaping @Sendable (_ pluginId: String) -> Void = SharedAPIKeyDeletionPrompt.restoreKey
    ) {
        self.pluginId = pluginId
        self.pluginName = pluginName
        self.apiKeyVault = apiKeyVault
        self.confirmSharedKeyDeletion = confirmSharedKeyDeletion
        self.sharedKeyDeletionCancelled = sharedKeyDeletionCancelled
        self.backsSelectedEngine = backsSelectedTranscriptionEngine
        self.policyStore = policyStore
        self.premiumAccessStore = premiumAccessStore
        self.locality = locality
        self.eventBus = ManagedPolicyEventBus(base: eventBus, pluginId: pluginId, locality: locality, store: policyStore)
        self.ruleNamesProvider = ruleNamesProvider
        self.workflowProvider = workflowProvider

        self.pluginDataDirectory = AppConstants.appSupportDirectory
            .appendingPathComponent("PluginData", isDirectory: true)
            .appendingPathComponent(pluginId, isDirectory: true)

        super.init()

        // Create directory if needed
        try? FileManager.default.createDirectory(at: pluginDataDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Managed settings

    /// Read on the plugin's own threads, so it comes from the thread-safe snapshot store.
    var modelDownloadRefusal: String? {
        policyStore.providerPolicy.modelDownloadRefusal
    }

    // MARK: - Premium access

    var hasPremiumAccess: Bool { premiumAccessStore.current.hasPremiumAccess }

    var hasCommercialLicense: Bool { premiumAccessStore.current.hasCommercialLicense }

    var signedPremiumAccountEntitlement: String? { premiumAccessStore.current.signedAccountEntitlement }

    func showPremiumAccess() {
        Task { @MainActor in
            PremiumSettingsWindowManager.shared.present(.access)
        }
    }

    // MARK: - Keychain

    func storeSecret(key: String, value: String) throws {
        if AppConstants.isScreenshotAutomation {
            return
        }

        let scopedService = "\(pluginId).\(key)"
        let writeLocally = {
            if value.isEmpty {
                try KeychainService.delete(service: scopedService)
            } else {
                try KeychainService.save(key: value, service: scopedService)
            }
        }

        // A first-party plugin's `api-key` lives in iCloud Keychain while API key sync is on. The
        // vault decides where it goes, so turning sync on or off never misses the write.
        guard key == SharedAPIKeyItemFormat.pluginSecretKey,
              let account = SharedAPIKeyItemFormat.account(forPluginId: pluginId) else {
            try writeLocally()
            return
        }
        guard !apiKeyVault.keepsKeyLocal(pluginId) else {
            // A custom server's key: turning sync on must notice it before it switches. A key the
            // user saves or removes here also cancels a pending hand-off of the shared key, once the
            // Keychain took it; a refused write leaves the hand-off pending.
            try apiKeyVault.withLocalChange {
                try writeLocally()
                apiKeyVault.setPendingHandOff(false, pluginId: pluginId)
            }
            return
        }
        let displayName = SharedAPIKeyItemFormat.displayName(forAccount: account, pluginName: pluginName)
        // Clearing a key this Mac does not know leaves a key that another device just added alone.
        if SharedAPIKeyItemFormat.encode(value) == nil,
           apiKeyVault.routedAccount(pluginId: pluginId, key: key) != nil,
           apiKeyVault.current.isLoaded,
           apiKeyVault.value(forAccount: account) == nil {
            return
        }
        // Asked before the vault's lock is taken: the alert runs the main run loop.
        // Until the shared keys are read, a key may exist on other devices: ask as well.
        if SharedAPIKeyItemFormat.encode(value) == nil,
           apiKeyVault.routedAccount(pluginId: pluginId, key: key) != nil,
           apiKeyVault.value(forAccount: account) != nil || !apiKeyVault.current.isLoaded,
           !confirmSharedKeyDeletion(displayName) {
            sharedKeyDeletionCancelled(pluginId)
            throw SharedAPIKeyStoreError.deletionCancelled
        }
        try apiKeyVault.storePluginKey(
            value,
            account: account,
            displayName: displayName,
            writeLocally: writeLocally
        )
    }

    func loadSecret(key: String) -> String? {
        if AppConstants.isScreenshotAutomation {
            return ScreenshotPluginFixture.secret(
                selectedPluginId: AppConstants.screenshotPluginId,
                pluginId: pluginId,
                key: key
            )
        }

        if let account = apiKeyVault.routedAccount(pluginId: pluginId, key: key) {
            return apiKeyVault.value(forAccount: account)
        }

        let scopedService = "\(pluginId).\(key)"
        // Plugins read credentials synchronously in activate(host:), so keychain
        // latency is part of launch. The interval carries no key or value.
        let signposter = LaunchSignposts.signposter
        return signposter.withIntervalSignpost("Plugin.loadSecret", id: signposter.makeSignpostID()) {
            KeychainService.load(service: scopedService)
        }
    }

    // MARK: - UserDefaults (plugin-scoped)

    func userDefault(forKey key: String) -> Any? {
        if key == "loadedModel",
           PassiveLoadedModelRestoreContext.suppressLoadedModelDefault,
           !PassiveLoadedModelRestoreContext.allowsLoadedModelDefaultInCurrentCallStack,
           !shouldRestoreLoadedModelsPassively {
            return nil
        }

        return UserDefaults.standard.object(forKey: "plugin.\(pluginId).\(key)")
    }

    func setUserDefault(_ value: Any?, forKey key: String) {
        let defaultsKey = "plugin.\(pluginId).\(key)"
        guard let account = SharedAPIKeyItemFormat.account(forPluginId: pluginId),
              SharedAPIKeyEndpointPolicy.customEndpointDefaults[account] == key else {
            UserDefaults.standard.set(value, forKey: defaultsKey)
            return
        }
        // A custom server setting decides where the plugin's key lives. The change, and the copy
        // below, run as one step that turning sync on sees before it switches.
        apiKeyVault.withLocalChange {
            let keptKeyLocal = apiKeyVault.keepsKeyLocal(pluginId)
            UserDefaults.standard.set(value, forKey: defaultsKey)
            let keepsKeyLocal = apiKeyVault.keepsKeyLocal(pluginId)
            guard keepsKeyLocal != keptKeyLocal else { return }
            guard keepsKeyLocal else {
                apiKeyVault.setPendingHandOff(false, pluginId: pluginId)
                return
            }
            // The plugin was just set to a custom server, so its key now lives on this Mac. While
            // sync is on, that copy does not exist yet: keep the shared key here, so the plugin
            // stays configured until the user enters the server's own key. A key saved meanwhile
            // waits for this step, so it is written after the copy and wins.
            let vaultState = apiKeyVault.current
            guard vaultState.isActive else { return }
            guard vaultState.isLoaded else {
                // The shared keys are not read yet: hand the key over once they are.
                apiKeyVault.setPendingHandOff(true, pluginId: pluginId)
                return
            }
            let scopedService = "\(pluginId).\(SharedAPIKeyItemFormat.pluginSecretKey)"
            guard let shared = apiKeyVault.sharedKeyToKeepLocally(pluginId: pluginId),
                  KeychainService.load(service: scopedService) == nil else {
                return
            }
            do {
                try KeychainService.save(key: shared, service: scopedService)
            } catch {
                // Retried with the next read of the shared keys, or when sync turns off.
                apiKeyVault.setPendingHandOff(true, pluginId: pluginId)
            }
        }
    }

    // MARK: - Model Lifecycle Policy

    /// Passive restore is permitted only when the auto-unload policy allows it AND
    /// this plugin backs the selected engine.
    ///
    /// *** THIS IS THE LIVE PATH, AND THAT IS THE WHOLE POINT. *** Each local-model
    /// plugin spawns its own restore from this property, e.g. Qwen3Plugin.activate:
    /// `if shouldRestoreLoadedModelsPassively { Task { await restoreLoadedModel() } }`.
    /// An earlier fix for the same issue instead tightened
    /// `PluginManager.shouldSuppressPassiveLoadedModelRestore`, which feeds a guard
    /// whose last term is `!shouldRestoreLoadedModelsPassively` -- so it could only
    /// fire when the policy was NOT "Never", while the plugins only restore when it
    /// IS. Mutually exclusive, and therefore inert. Its tests passed because they
    /// asserted a predicate's return value rather than that a model fails to load.
    var shouldRestoreLoadedModelsPassively: Bool {
        ModelAutoUnloadPolicy.shouldRestoreLoadedModelsPassively()
            && backsSelectedTranscriptionEngine
    }

    var unloadsModelsImmediatelyAfterUse: Bool {
        ModelAutoUnloadPolicy.unloadsModelsImmediatelyAfterUse()
    }

    func performPluginActivation(
        suppressPassiveLoadedModelRestore: Bool,
        _ body: @escaping () -> Void
    ) {
        let activation = {
            PassiveLoadedModelRestoreContext.withSynchronousLoadedModelDefaultAccess(body)
        }

        guard suppressPassiveLoadedModelRestore else {
            activation()
            return
        }

        PassiveLoadedModelRestoreContext.$suppressLoadedModelDefault.withValue(true) {
            activation()
        }
    }

    // MARK: - App Context

    /// Whether the managed settings let this plugin receive text and context, such as the
    /// active app, rule names and workflows. Checked on every read, so a policy change
    /// applies at once.
    private var mayReceiveContext: Bool {
        policyStore.providerPolicy.textRefusal(pluginId: pluginId, locality: locality) == nil
    }

    var activeAppBundleId: String? {
        guard mayReceiveContext else { return nil }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    var activeAppName: String? {
        guard mayReceiveContext else { return nil }
        return NSWorkspace.shared.frontmostApplication?.localizedName
    }

    // MARK: - Rules

    var availableRuleNames: [String] {
        guard mayReceiveContext else { return [] }
        return readMainActor(ruleNamesProvider)
    }

    var availableWorkflows: [PluginWorkflowInfo] {
        guard mayReceiveContext else { return [] }
        return readMainActor(workflowProvider)
    }

    // MARK: - Capabilities

    func notifyCapabilitiesChanged() {
        DispatchQueue.main.async {
            PluginManager.shared?.notifyPluginStateChanged()
        }
    }

    func openPluginSettings() {
        DispatchQueue.main.async { [pluginId] in
            guard PluginManager.shared?.loadedPlugins.contains(where: {
                $0.id == pluginId && $0.isEnabled && $0.isRuntimeLoaded
            }) == true else { return }
            SettingsNavigationCoordinator.shared.navigate(to: .installedPlugin(pluginId: pluginId))
            ManagedAppWindowOpener.shared.open(id: "settings")
        }
    }

    // Optional, in-process UI actions. Separate selectors let older SDK v1 hosts and the
    // Store edition advertise exactly the controls that exist. No preference-writing API.
    @MainActor @objc func openTypeWhisperModelAutoUnloadSetting() { openSetting(.modelAutoUnload) }
    @MainActor @objc func openTypeWhisperIndicatorPreviewSetting() { openSetting(.indicatorPreview) }
    #if !APPSTORE
    @MainActor @objc func openTypeWhisperLiveFieldSetting() { openSetting(.liveField) }
    #endif

    @MainActor private func openSetting(_ target: HostSettingTarget) {
        guard PluginManager.shared?.loadedPlugins.contains(where: {
            $0.id == pluginId && $0.isEnabled && $0.isRuntimeLoaded
        }) == true else { return }
        SettingsNavigationCoordinator.shared.navigate(to: target)
        ManagedAppWindowOpener.shared.open(id: "settings")
    }

    func openSettingsSidebarItem(_ itemId: String) {
        DispatchQueue.main.async { [pluginId] in
            SettingsNavigationCoordinator.shared.navigate(
                to: .plugin(pluginId: pluginId, itemId: itemId)
            )
            ManagedAppWindowOpener.shared.open(id: "settings")
        }
    }

    func enqueueImportedMediaForTranscription(
        _ media: PluginImportedMedia,
        fromMediaImporterId mediaImporterId: String
    ) async -> Bool {
        await MainActor.run { [pluginId] in
            guard let importer = PluginManager.shared?.mediaImportPlugins.first(where: {
                type(of: $0).pluginId == pluginId && $0.mediaImportId == mediaImporterId
            }) else {
                return false
            }
            return FileTranscriptionViewModel.shared.enqueueImportedMedia(media, from: importer)
        }
    }

    // MARK: - Streaming Display

    func setStreamingDisplayActive(_ active: Bool) {
        DispatchQueue.main.async {
            DictationViewModel._shared?.updateExternalStreamingDisplay(active: active)
        }
    }

    private func readMainActor<Value: Sendable>(_ body: @escaping @MainActor () -> Value) -> Value {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                body()
            }
        }

        return DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                body()
            }
        }
    }
}

enum ScreenshotPluginFixture {
    static func secret(selectedPluginId: String?, pluginId: String, key: String) -> String? {
        guard selectedPluginId == pluginId else { return nil }

        switch key {
        case "api-key":
            return "tw-screenshot-api-key"
        case let value where value.hasPrefix("api-key."):
            return "tw-screenshot-api-key"
        case "hf-token":
            return "hf_tw_screenshot_fixture"
        case "authorization-key":
            return "tw-screenshot-authorization-key"
        case "cf-client-id":
            return "tw-screenshot-client-id"
        case "cf-client-secret":
            return "tw-screenshot-client-secret"
        case "service-account-json":
            return #"{"type":"service_account","project_id":"typewhisper-screenshot","private_key_id":"screenshot","private_key":"-----BEGIN PRIVATE KEY-----\nSCREENSHOT FIXTURE\n-----END PRIVATE KEY-----\n","client_email":"screenshots@typewhisper-screenshot.iam.gserviceaccount.com"}"#
        case "contributor-token":
            return "tw-screenshot-contributor-token"
        case "oauth-access-token", "oauth-refresh-token", "oauth-id-token":
            // Keep the OpenAI screenshot in API-key mode instead of simulating a ChatGPT account.
            return nil
        default:
            return nil
        }
    }
}

/// Keeps transcripts and other content off plugins the managed settings do not let receive text.
/// Events without content, such as recording start and stop, still arrive.
struct ManagedPolicyEventBus: EventBusProtocol {
    let base: EventBusProtocol
    let pluginId: String
    let locality: PluginLocality?
    var store: ManagedPolicySnapshotStore = .shared

    @discardableResult
    func subscribe(handler: @escaping @Sendable (TypeWhisperEvent) async -> Void) -> UUID {
        let pluginId = pluginId
        let locality = locality
        let store = store
        return base.subscribe { event in
            // Checked per event, so a policy that changes while the plugin runs applies at once.
            guard store.providerPolicy.textRefusal(pluginId: pluginId, locality: locality) != nil else {
                await handler(event)
                return
            }
            if let event = event.withoutContext {
                await handler(event)
            }
        }
    }

    func unsubscribe(id: UUID) {
        base.unsubscribe(id: id)
    }
}

extension TypeWhisperEvent {
    /// The event for a plugin that may not receive text: lifecycle events lose the active app,
    /// and events that carry transcript, inserted or corrected text, or files with it are
    /// withheld (nil).
    var withoutContext: TypeWhisperEvent? {
        switch self {
        case .recordingStarted(let payload):
            .recordingStarted(RecordingStartedPayload(timestamp: payload.timestamp))
        case .recordingStopped:
            self
        case .transcriptionFailed(let payload):
            .transcriptionFailed(TranscriptionFailedPayload(timestamp: payload.timestamp, error: payload.error))
        case .transcriptionCompleted, .textInserted, .textCorrectionCommitted, .actionCompleted,
             .partialTranscriptionUpdate, .recorderTranscriptReady, .recorderTranscriptUpdated:
            nil
        }
    }
}
