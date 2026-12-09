import Combine
import TypeWhisperModuleKit
import XCTest
@testable import TypeWhisper

@MainActor
final class ModuleRegistryTests: XCTestCase {
    func testStubBuildLoadsNoModules() {
        let registry = ModuleRegistry(host: AppModuleHost())

        XCTAssertTrue(registry.isStub)
        XCTAssertTrue(registry.modules.isEmpty)
        XCTAssertTrue(registry.contributions.isEmpty)
    }

    func testCollectsContributionsOfEveryModule() {
        let registry = ModuleRegistry(entry: TwoModulesEntry.self, host: AppModuleHost())

        XCTAssertFalse(registry.isStub)
        XCTAssertEqual(registry.modules.map(\.identifier), ["test.first", "test.second"])
        XCTAssertEqual(registry.contributions.menuItems.map(\.id), ["test.first.menu", "test.second.menu"])
        XCTAssertEqual(registry.contributions.managedPolicyKeys.map(\.name), ["TestKey"])
    }

    func testKeepsTheHostItGaveTheModules() {
        weak var weakHost: AppModuleHost?
        let registry: ModuleRegistry
        do {
            let host = AppModuleHost()
            weakHost = host
            registry = ModuleRegistry(entry: TwoModulesEntry.self, host: host)
        }

        // A module that holds the host weakly can still open its panels.
        XCTAssertNotNil(weakHost)
        XCTAssertTrue(registry.host === weakHost)
    }

    func testSkipsModulesThatNeedANewerInterface() {
        let current = ModuleKitVersion.current
        let registry = ModuleRegistry(
            entry: TwoModulesEntry.self,
            host: AppModuleHost(),
            kitVersion: ModuleKitVersion(major: current.major, minor: current.minor + 1)
        )
        let newer = ModuleRegistry(
            entry: TwoModulesEntry.self,
            host: AppModuleHost(),
            kitVersion: ModuleKitVersion(major: current.major + 1, minor: 0)
        )
        TwoModulesEntry.required = ModuleKitVersion(major: current.major, minor: current.minor + 1)
        defer { TwoModulesEntry.required = .current }
        let older = ModuleRegistry(
            entry: TwoModulesEntry.self,
            host: AppModuleHost(),
            kitVersion: current
        )

        XCTAssertEqual(registry.modules.count, 2)
        XCTAssertTrue(newer.modules.isEmpty)
        XCTAssertTrue(older.modules.isEmpty)
        XCTAssertTrue(older.contributions.isEmpty)
        XCTAssertFalse(older.isStub)
    }

    func testKeepsTranscriptionEnginesWithValidUniqueIdentifiers() {
        let registry = ModuleRegistry(entry: EngineModulesEntry.self, host: AppModuleHost())

        XCTAssertEqual(registry.contributions.transcriptionEngines.map(\.id), ["test.engine", "test.other-engine"])
    }
}

private enum EngineModulesEntry: ModuleEntryPoint {
    static var isStub: Bool { false }
    static var requiredModuleKitVersion: ModuleKitVersion { .current }

    static func makeModules() -> [any HostModule] {
        [
            EngineModule(identifier: "test.first", engineIDs: ["test.engine", "test engine", "../escape"]),
            EngineModule(identifier: "test.second", engineIDs: ["test.engine", "Test.Engine", "test.other-engine"]),
        ]
    }
}

private final class EngineModule: HostModule {
    let identifier: String
    private let engineIDs: [String]

    init(identifier: String, engineIDs: [String]) {
        self.identifier = identifier
        self.engineIDs = engineIDs
    }

    func contributions(for host: any ModuleHost) -> ModuleContributions {
        ModuleContributions(transcriptionEngines: engineIDs.map(IdentifiedEngine.init))
    }
}

/// An engine that is only ever asked for its identifier.
private final class IdentifiedEngine: ModuleTranscriptionEngine {
    let id: String

    init(id: String) {
        self.id = id
    }

    @MainActor var displayName: String { id }
    @MainActor var availability: ModuleTranscriptionAvailability { .available }
    @MainActor var models: [ModuleTranscriptionModel] { [] }
    @MainActor var selectedModelID: String? { nil }
    @MainActor func selectModel(_ id: String) {}
    @MainActor func observeChanges(_ handler: @escaping @MainActor () -> Void) -> AnyCancellable { AnyCancellable {} }
    func prepare(modelID: String) async throws {}
    @MainActor func unload() {}
    func deleteModel(_ id: String) async throws {}
    func transcribe(
        _ request: ModuleTranscriptionRequest,
        progress: @escaping @Sendable (ModuleTranscriptionProgress) -> Bool
    ) async throws -> ModuleTranscriptionResult {
        ModuleTranscriptionResult(text: "")
    }
}

private enum TwoModulesEntry: ModuleEntryPoint {
    nonisolated(unsafe) static var required = ModuleKitVersion.current

    static var isStub: Bool { false }
    static var requiredModuleKitVersion: ModuleKitVersion { required }

    static func makeModules() -> [any HostModule] {
        [
            TestModule(identifier: "test.first", policyKeys: [ModuleManagedPolicyKey(name: "TestKey", kind: .boolean)]),
            TestModule(identifier: "test.second", policyKeys: []),
        ]
    }
}

private final class TestModule: HostModule {
    let identifier: String
    private let policyKeys: [ModuleManagedPolicyKey]

    init(identifier: String, policyKeys: [ModuleManagedPolicyKey]) {
        self.identifier = identifier
        self.policyKeys = policyKeys
    }

    func contributions(for host: any ModuleHost) -> ModuleContributions {
        ModuleContributions(
            menuItems: [ModuleMenuItem(id: "\(identifier).menu", title: identifier) {}],
            managedPolicyKeys: policyKeys
        )
    }
}
