import Combine
import Foundation
import SwiftUI
import TypeWhisperModuleKit
import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

/// Module engines that only lack Premium: how the app reports them and offers them in Discover.
@MainActor
final class ModuleEngineOffersTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = try TestSupport.makeTemporaryDirectory()
        ManagedPolicySnapshotStore.shared.update(.empty)
    }

    override func tearDown() async throws {
        PluginManager.shared = nil
        for id in [OfferEngine.engineID, "com.example.other-engine", "com.example.blocked-engine"] {
            UserDefaults.standard.removeObject(forKey: "plugin.\(id).enabled")
            UserDefaults.standard.removeObject(forKey: "plugin.\(id).loadedModel")
        }
        TestSupport.remove(directory)
        try await super.tearDown()
    }

    // MARK: - Availability

    func testAnEngineThatOnlyLacksPremiumGivesWayLikeAnUnavailableOne() async throws {
        let engine = OfferEngine(availability: .premiumRequired(reason: "Needs Premium."))
        let adapter = try XCTUnwrap(install([engine]).adapters.first)

        XCTAssertEqual(adapter.authStatus(for: .transcription), .unavailable(reason: "Needs Premium."))
        XCTAssertFalse(adapter.isConfigured)
        do {
            _ = try await adapter.transcribe(
                audio: AudioData(samples: [0.1], wavData: Data(), duration: 1),
                language: nil,
                translate: false,
                prompt: nil
            )
            XCTFail("An engine without Premium must refuse.")
        } catch let TranscriptionEngineError.engineUnavailable(_, reason) {
            XCTAssertEqual(reason, "Needs Premium.")
        }
    }

    func testTheAvailabilityNamesWhatIsMissing() {
        XCTAssertTrue(ModuleTranscriptionAvailability.available.isAvailable)
        XCTAssertNil(ModuleTranscriptionAvailability.available.unavailableReason)
        XCTAssertFalse(ModuleTranscriptionAvailability.unavailable(reason: "Old Mac").needsPremium)
        XCTAssertEqual(ModuleTranscriptionAvailability.unavailable(reason: "Old Mac").unavailableReason, "Old Mac")
        XCTAssertTrue(ModuleTranscriptionAvailability.premiumRequired(reason: "Premium").needsPremium)
        XCTAssertFalse(ModuleTranscriptionAvailability.premiumRequired(reason: "Premium").isAvailable)
        XCTAssertEqual(ModuleTranscriptionAvailability.premiumRequired(reason: "Premium").unavailableReason, "Premium")
    }

    // MARK: - Offers

    func testOffersOnlyEnginesThatLackNothingButPremium() {
        let premium = OfferEngine(availability: .premiumRequired(reason: "Needs Premium."))
        premium.summary = "  Fast on this Mac.  "
        let oldMac = OfferEngine(id: "com.example.other-engine", availability: .unavailable(reason: "Needs macOS 26."))
        let ready = OfferEngine(id: "com.example.blocked-engine", availability: .available)
        let (manager, _) = install([premium, oldMac, ready])

        let offers = ModuleEngineOffers.offers(
            in: manager.loadedPlugins,
            policyRefusals: [:],
            suppressesOptionalPrompts: false
        )

        XCTAssertEqual(offers, [ModuleEngineOffer(
            id: OfferEngine.engineID,
            name: "Offer Engine",
            summary: "Fast on this Mac.",
            reason: "Needs Premium."
        )])
    }

    func testAnEngineWithoutSummaryGetsTheGenericLine() throws {
        let (manager, _) = install([OfferEngine(availability: .premiumRequired(reason: "Needs Premium."))])

        let offer = try XCTUnwrap(ModuleEngineOffers.offers(
            in: manager.loadedPlugins,
            policyRefusals: [:],
            suppressesOptionalPrompts: false
        ).first)

        XCTAssertEqual(offer.summary, ModuleEngineOffers.genericSummary)
        XCTAssertFalse(offer.summary.isEmpty)
    }

    func testNoOffersWhereTheOrganizationHidesPurchasePromptsOrRefusesTheEngine() {
        let (manager, _) = install([OfferEngine(availability: .premiumRequired(reason: "Needs Premium."))])

        XCTAssertEqual(ModuleEngineOffers.offers(
            in: manager.loadedPlugins,
            policyRefusals: [:],
            suppressesOptionalPrompts: true
        ), [])
        XCTAssertEqual(ModuleEngineOffers.offers(
            in: manager.loadedPlugins,
            policyRefusals: [OfferEngine.engineID: "Not allowed."],
            suppressesOptionalPrompts: false
        ), [])
    }

    func testTheOfferEndsOnceTheEngineCanBeUsed() {
        let engine = OfferEngine(availability: .premiumRequired(reason: "Needs Premium."))
        let (manager, _) = install([engine])

        engine.availability = .available

        XCTAssertEqual(ModuleEngineOffers.offers(
            in: manager.loadedPlugins,
            policyRefusals: [:],
            suppressesOptionalPrompts: false
        ), [])
    }

    // MARK: - Picker icons

    func testThePickersShowAModuleEnginesLogoAtMenuSize() {
        let engine = OfferEngine(availability: .available)
        engine.icon = AnyView(Circle().fill(Color.red))
        let (manager, _) = install([engine])
        let store = EngineIconStore(pluginManager: { manager }, registry: { [] })

        let image = store.icon(forProviderId: OfferEngine.engineID, isDark: false)

        XCTAssertEqual(image.size, EngineIconStore.menuIconSize)
        XCTAssertFalse(image.isTemplate)
        // Rendered once per appearance.
        XCTAssertTrue(store.icon(forProviderId: OfferEngine.engineID, isDark: false) === image)
    }

    func testAnEngineWithoutLogoGetsASymbol() {
        let (manager, _) = install([OfferEngine(availability: .available)])
        let store = EngineIconStore(pluginManager: { manager }, registry: { [] })

        XCTAssertTrue(store.icon(forProviderId: OfferEngine.engineID, isDark: true).isTemplate)
        XCTAssertTrue(store.icon(forProviderId: "com.example.unknown", isDark: false).isTemplate)
    }

    // MARK: - Placement and search

    func testAnOfferFollowsThePluginsThatShareItsFirstWord() {
        let plugins = [
            Named(id: "a", name: "Parakeet"),
            Named(id: "b", name: "Acme Speech (Local)"),
            Named(id: "c", name: "WhisperKit"),
            Named(id: "d", name: "acme"),
            Named(id: "e", name: "Qwen3 ASR"),
        ]

        let entries = ModuleEngineOffers.merge([Self.offer("Acme Speech Pro")], into: plugins, name: \.name)

        XCTAssertEqual(entries.map(\.id), [
            "plugin:a", "plugin:b", "plugin:c", "plugin:d", "module-engine:Acme Speech Pro", "plugin:e",
        ])
    }

    func testAnOfferWithoutRelatedPluginsGoesToTheTop() {
        let plugins = [Named(id: "a", name: "Parakeet"), Named(id: "b", name: "WhisperKit")]

        let entries = ModuleEngineOffers.merge(
            [Self.offer("Granite Pro"), Self.offer("Voxtral Pro")],
            into: plugins,
            name: \.name
        )

        XCTAssertEqual(entries.map(\.id), [
            "module-engine:Granite Pro", "module-engine:Voxtral Pro", "plugin:a", "plugin:b",
        ])
        XCTAssertEqual(ModuleEngineOffers.merge([Self.offer("Solo")], into: [Named](), name: \.name).map(\.id), [
            "module-engine:Solo",
        ])
    }

    func testTheSearchFindsAnOfferByNameSummaryOrCategory() {
        let offer = ModuleEngineOffer(id: "x", name: "Acme Speech Pro", summary: "Runs on this Mac.", reason: "")

        XCTAssertTrue(ModuleEngineOffers.matches(offer, query: "  ", categoryTitles: ["Transcription"]))
        XCTAssertTrue(ModuleEngineOffers.matches(offer, query: "acme", categoryTitles: ["Transcription"]))
        XCTAssertTrue(ModuleEngineOffers.matches(offer, query: "this mac", categoryTitles: ["Transcription"]))
        XCTAssertTrue(ModuleEngineOffers.matches(offer, query: "transcr", categoryTitles: ["Transcription"]))
        XCTAssertFalse(ModuleEngineOffers.matches(offer, query: "speech synthesis", categoryTitles: ["Transcription"]))
    }

    // MARK: - Helpers

    private struct Named: Identifiable {
        let id: String
        let name: String
    }

    func testModulesLearnWhetherTheAppInstallsDownloadedPlugins() {
        // The direct edition downloads plugins; the App Store edition sets false.
        XCTAssertTrue(AppModuleHost().installsDownloadedPlugins)
        XCTAssertFalse(AppModuleHost(installsDownloadedPlugins: false).installsDownloadedPlugins)
    }

    private static func offer(_ name: String) -> ModuleEngineOffer {
        ModuleEngineOffer(id: name, name: name, summary: "", reason: "Needs Premium.")
    }

    private func install(_ engines: [OfferEngine]) -> (manager: PluginManager, adapters: [ModuleTranscriptionEngineAdapter]) {
        let manager = PluginManager(appSupportDirectory: directory)
        PluginManager.shared = manager
        let adapters = manager.registerModuleTranscriptionEngines(engines)
        return (manager, adapters)
    }
}

@MainActor
private final class OfferEngine: ModuleTranscriptionEngine {
    static let engineID = "com.example.offer-engine"

    nonisolated let id: String
    let displayName = "Offer Engine"
    var summary = "" { didSet { changes.send() } }
    var icon: AnyView?
    var availability: ModuleTranscriptionAvailability { didSet { changes.send() } }
    let models = [ModuleTranscriptionModel(
        id: "small",
        displayName: "Small",
        languages: ["en"],
        detectsLanguage: true,
        state: .downloaded
    )]
    let selectedModelID: String? = "small"
    private let changes = PassthroughSubject<Void, Never>()

    init(id: String = OfferEngine.engineID, availability: ModuleTranscriptionAvailability) {
        self.id = id
        self.availability = availability
    }

    func selectModel(_ id: String) {}

    func makeIcon() -> AnyView? { icon }

    func observeChanges(_ handler: @escaping @MainActor () -> Void) -> AnyCancellable {
        changes.sink { MainActor.assumeIsolated { handler() } }
    }

    func prepare(modelID: String) async throws {}

    func unload() {}

    func deleteModel(_ id: String) async throws {}

    func transcribe(
        _ request: ModuleTranscriptionRequest,
        progress: @escaping @Sendable (ModuleTranscriptionProgress) -> Bool
    ) async throws -> ModuleTranscriptionResult {
        ModuleTranscriptionResult(text: "")
    }
}
