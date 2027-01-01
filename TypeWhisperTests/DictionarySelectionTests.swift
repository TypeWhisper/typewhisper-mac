import XCTest
@testable import TypeWhisper

@MainActor
final class DictionarySelectionTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var service: DictionaryService!
    private var viewModel: DictionaryViewModel!

    override func setUp() async throws {
        directory = try TestSupport.makeTemporaryDirectory(prefix: "DictionarySelection")
        suiteName = "DictionarySelection-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        service = DictionaryService(appSupportDirectory: directory)
        service.addEntry(type: .term, original: "Kubernetes")
        service.addEntry(type: .term, original: "Kustomize")
        service.addEntry(type: .correction, original: "recieve", replacement: "receive")
        service.addEntry(type: .correction, original: "teh", replacement: "the")
        service.learnCorrection(original: "hte", replacement: "the")
        viewModel = DictionaryViewModel(dictionaryService: service, defaults: defaults)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        TestSupport.remove(directory)
        viewModel = nil
        service = nil
    }

    private var allRowIDs: Set<DictionaryListRowID> {
        Set(viewModel.visibleListRows.map(\.id))
    }

    private func entryRowID(_ original: String) throws -> DictionaryListRowID {
        .entry(try XCTUnwrap(service.entries.first { $0.original == original }).id)
    }

    private func originals(_ ids: Set<UUID>) -> Set<String> {
        Set(service.entries.filter { ids.contains($0.id) }.map(\.original))
    }

    private var selectedOriginals: Set<String> {
        originals(viewModel.entryIDs(in: viewModel.selectedRowIDs))
    }

    func testSelectingEveryRowCoversOnlyWhatFilterAndSearchShow() throws {
        XCTAssertEqual(viewModel.entryIDs(in: allRowIDs).count, 5)

        viewModel.filterTab = .corrections
        XCTAssertEqual(originals(viewModel.entryIDs(in: allRowIDs)), ["recieve", "teh", "hte"])

        viewModel.filterTab = .autoLearned
        XCTAssertEqual(originals(viewModel.entryIDs(in: allRowIDs)), ["hte"])

        viewModel.filterTab = .all
        viewModel.searchQuery = "kub"
        XCTAssertEqual(originals(viewModel.entryIDs(in: allRowIDs)), ["Kubernetes"])
    }

    func testRowsHiddenByFilterOrSearchLeaveTheSelection() throws {
        viewModel.selectedRowIDs = allRowIDs
        viewModel.searchQuery = "ku"
        XCTAssertEqual(selectedOriginals, ["Kubernetes", "Kustomize"])
        viewModel.searchQuery = ""
        XCTAssertEqual(selectedOriginals, ["Kubernetes", "Kustomize"])

        viewModel.filterTab = .corrections
        XCTAssertTrue(viewModel.selectedRowIDs.isEmpty)
    }

    func testGroupSelectionFollowsExpandingAndCollapsing() throws {
        let group = DictionaryListRowID.correctionGroup("the")
        viewModel.selectedRowIDs = [group]
        XCTAssertEqual(selectedOriginals, ["teh", "hte"])

        XCTAssertTrue(viewModel.expandSelectedCorrectionGroup())
        XCTAssertEqual(viewModel.selectedRowIDs, [try entryRowID("teh"), try entryRowID("hte")])

        viewModel.setCorrectionGroup("the", expanded: false)
        XCTAssertEqual(viewModel.selectedRowIDs, [group])

        // A partly selected group must not keep a hidden selection when it closes.
        viewModel.setCorrectionGroup("the", expanded: true)
        viewModel.selectedRowIDs = [try entryRowID("teh"), try entryRowID("Kubernetes")]
        viewModel.setCorrectionGroup("the", expanded: false)
        XCTAssertEqual(selectedOriginals, ["Kubernetes"])

        // The left arrow goes from an alias to its group.
        viewModel.setCorrectionGroup("the", expanded: true)
        viewModel.selectedRowIDs = [try entryRowID("teh")]
        XCTAssertTrue(viewModel.collapseSelectedCorrectionGroup())
        XCTAssertEqual(viewModel.selectedRowIDs, [group])
    }

    func testPrimaryActionEditsOneEntryAndIgnoresSeveral() throws {
        viewModel.performPrimaryAction(on: [try entryRowID("Kubernetes"), try entryRowID("Kustomize")])
        XCTAssertFalse(viewModel.isEditing)

        viewModel.performPrimaryAction(on: [try entryRowID("Kubernetes")])
        XCTAssertTrue(viewModel.isEditing)
        XCTAssertEqual(viewModel.editOriginal, "Kubernetes")
    }

    func testOneEntryIsDeletedAtOnceAndSeveralNeedConfirmation() async throws {
        viewModel.requestDeletion(of: [try entryRowID("recieve")])
        XCTAssertNil(viewModel.pendingDeletionRequest)
        XCTAssertFalse(service.entries.contains { $0.original == "recieve" })
        await waitForEntries(4)

        let rowIDs: Set = [try entryRowID("Kubernetes"), .correctionGroup("the")]
        viewModel.selectedRowIDs = rowIDs
        viewModel.requestDeletion(of: rowIDs)
        XCTAssertEqual(viewModel.pendingDeletionRequest?.entryIDs.count, 3)
        XCTAssertEqual(service.entries.count, 4)

        viewModel.cancelDeletion()
        XCTAssertNil(viewModel.pendingDeletionRequest)
        XCTAssertEqual(service.entries.count, 4)

        viewModel.requestDeletion(of: rowIDs)
        viewModel.confirmDeletion()
        XCTAssertEqual(service.entries.map(\.original), ["Kustomize"])
        await waitForEntries(1)
        XCTAssertTrue(viewModel.selectedRowIDs.isEmpty)
    }

    func testDeleteKeyAsksBeforeDeletingOneEntry() throws {
        let rowIDs: Set = [try entryRowID("recieve")]
        viewModel.requestDeletion(of: rowIDs, alwaysConfirm: true)
        XCTAssertEqual(viewModel.pendingDeletionRequest?.entryIDs.count, 1)
        viewModel.cancelDeletion()
        XCTAssertEqual(service.entries.count, 5)

        viewModel.requestDeletion(of: rowIDs, alwaysConfirm: true)
        viewModel.confirmDeletion()
        XCTAssertEqual(service.entries.count, 4)
        XCTAssertFalse(service.entries.contains { $0.original == "recieve" })
    }

    func testManyEntriesAreDeletedWithOneSave() async throws {
        service.importEntries((0..<300).map {
            (type: .term, original: "Term\($0)", replacement: nil, caseSensitive: false, isEnabled: true)
        })
        await waitForEntries(305)
        var saves = 0
        service.deleteEntriesSaveOverride = { saves += 1 }

        viewModel.requestDeletion(of: allRowIDs)
        viewModel.confirmDeletion()

        XCTAssertEqual(saves, 1)
        XCTAssertTrue(service.entries.isEmpty)
    }

    func testFailedDeletionKeepsEveryEntryAndReportsTheError() throws {
        service.deleteEntriesSaveOverride = { throw NSError(domain: "DictionarySelectionTests", code: 1) }
        viewModel.requestDeletion(of: allRowIDs)
        viewModel.confirmDeletion()
        XCTAssertEqual(service.entries.count, 5)
        XCTAssertNotNil(viewModel.error)

        viewModel.clearError()
        viewModel.requestDeletion(of: [try entryRowID("recieve")])
        XCTAssertNotNil(viewModel.error)
        // A later save must not carry out the failed deletion.
        service.addEntry(type: .term, original: "Helm")
        XCTAssertEqual(service.entries.count, 6)
        XCTAssertTrue(service.entries.contains { $0.original == "recieve" })
    }

    func testEntriesOfActiveTermPacksStay() async throws {
        viewModel.activatePack(TermPack(
            id: "selection-pack", name: "Selection Pack", description: "Test pack", icon: "shippingbox",
            terms: ["PackTermA", "PackTermB"], corrections: [], version: "1.0.0", author: "Tests",
            localizedNames: nil, localizedDescriptions: nil
        ))
        await waitForEntries(7)

        viewModel.requestDeletion(of: allRowIDs)
        XCTAssertEqual(viewModel.pendingDeletionRequest?.entryIDs.count, 5)
        XCTAssertEqual(viewModel.pendingDeletionRequest?.keptPackEntryCount, 2)
        viewModel.confirmDeletion()
        XCTAssertEqual(Set(service.entries.map(\.original)), ["PackTermA", "PackTermB"])
        await waitForEntries(2)

        viewModel.requestDeletion(of: allRowIDs)
        XCTAssertEqual(viewModel.pendingDeletionRequest?.entryIDs, [])
        viewModel.confirmDeletion()
        XCTAssertEqual(service.entries.count, 2)
    }

    /// The view model takes over the service's entries on the next main queue turn.
    private func waitForEntries(_ count: Int) async {
        for _ in 0..<200 where viewModel.entries.count != count {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(viewModel.entries.count, count)
    }
}
