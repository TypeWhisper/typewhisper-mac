import SwiftData
import XCTest
@testable import TypeWhisper

final class SnippetServiceTests: XCTestCase {
    @MainActor
    func testTriggersDoNotSplitExtendedGraphemes() throws {
        for caseSensitive in [false, true] {
            for (trigger, input) in [("\u{301}", "e\u{301}"), ("👩🏽", "👩🏽‍💻"), ("👩", "👩🏽‍💻")] {
                let directory = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(directory) }
                let service = SnippetService(appSupportDirectory: directory)
                service.addSnippet(trigger: trigger, replacement: "expanded", caseSensitive: caseSensitive)

                XCTAssertEqual(service.applySnippets(to: input), input)
                XCTAssertEqual(service.snippets.first?.usageCount, 0)
            }
        }
    }

    @MainActor
    func testRejectedMatchDoesNotSkipOverlappingValidSymbolTrigger() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        service.addSnippet(trigger: "++", replacement: "expanded")

        XCTAssertEqual(service.applySnippets(to: "a+++ ++++"), "a+expanded expandedexpanded")
        XCTAssertEqual(service.snippets.first?.usageCount, 1)
    }

    @MainActor
    func testCanonicallyEquivalentTriggersMatchWithoutNormalizingSurroundingText() throws {
        for caseSensitive in [false, true] {
            for (trigger, input) in [("é", "e\u{301}"), ("e\u{301}", "é")] {
                let directory = try TestSupport.makeTemporaryDirectory()
                defer { TestSupport.remove(directory) }
                let service = SnippetService(appSupportDirectory: directory)
                service.addSnippet(trigger: trigger, replacement: "expanded", caseSensitive: caseSensitive)
                let prefix = "cafe\u{301} "

                let output = service.applySnippets(to: prefix + input)
                XCTAssertEqual(Array(output.utf8), Array((prefix + "expanded").utf8))
                XCTAssertEqual(service.snippets.first?.usageCount, 1)
            }
        }
    }

    @MainActor
    func testEmojiGraphemesSeparateTriggersFromWords() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        service.addSnippet(trigger: "sig", replacement: "expanded")

        for emoji in ["❤️", "☕️", "1️⃣", "👩🏽‍💻"] {
            XCTAssertEqual(service.applySnippets(to: "a\(emoji)sig\(emoji)b"), "a\(emoji)expanded\(emoji)b")
        }
        XCTAssertEqual(service.snippets.first?.usageCount, 4)
    }

    @MainActor
    func testTriggersDoNotMatchInsideWords() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        service.addSnippet(trigger: "sig", replacement: "Best regards")

        let input = "design signal SIGnature 1sig sig2 _sig sig_ äSIG sigé sig\u{0301} 中文sig"
        XCTAssertEqual(service.applySnippets(to: input, deferUsageCountSave: true), input)
        XCTAssertEqual(service.snippets.first?.usageCount, 0)
        service.saveDeferredUsageCounts()
        XCTAssertEqual(SnippetService(appSupportDirectory: directory).snippets.first?.usageCount, 0)
    }

    @MainActor
    func testStandaloneTriggersMatchAtTextEdgesWhitespaceAndPunctuation() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        service.addSnippet(trigger: "btw", replacement: "by the way")

        XCTAssertEqual(
            service.applySnippets(to: "btw, (BTW)!\nbtw\t🙂btw🙂 btw"),
            "by the way, (by the way)!\nby the way\t🙂by the way🙂 by the way"
        )
        XCTAssertEqual(service.snippets.first?.usageCount, 1)
    }

    @MainActor
    func testCaseSensitiveTriggersStillRequireWordBoundaries() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        service.addSnippet(trigger: "SIG", replacement: "Best regards", caseSensitive: true)

        XCTAssertEqual(
            service.applySnippets(to: "DESIGN SIGnature sig SIG."),
            "DESIGN SIGnature sig Best regards."
        )
        XCTAssertEqual(service.snippets.first?.usageCount, 1)
    }

    @MainActor
    func testMultiwordTriggersRequireBoundariesAroundTheWholePhrase() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        service.addSnippet(trigger: "my sig", replacement: "Best regards")

        XCTAssertEqual(
            service.applySnippets(to: "amy sig; my signal; (MY SIG)"),
            "amy sig; my signal; (Best regards)"
        )
    }

    @MainActor
    func testSymbolTriggersAreLiteralAndWorkAtTextEdges() throws {
        for trigger in ["/sig", "c++", "[sig]", ".*"] {
            let directory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(directory) }
            let service = SnippetService(appSupportDirectory: directory)
            service.addSnippet(trigger: trigger, replacement: "expanded")

            XCTAssertEqual(service.applySnippets(to: trigger), "expanded", trigger)
            XCTAssertEqual(service.applySnippets(to: "(\(trigger))"), "(expanded)", trigger)
            let embedded = "a\(trigger) \(trigger)b"
            XCTAssertEqual(service.applySnippets(to: embedded), embedded, trigger)
            XCTAssertEqual(service.snippets.first?.usageCount, 2, trigger)
        }
    }

    @MainActor
    func testReplacementPreservesDollarSignsBackslashesAndPlaceholders() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        service.addSnippet(trigger: "sig", replacement: #"$0 $1 C:\notes {year}"#)
        let year = Calendar.current.component(.year, from: Date())

        XCTAssertEqual(service.applySnippets(to: "🙂sig sig"), "🙂$0 $1 C:\\notes \(year) $0 $1 C:\\notes \(year)")
    }

    @MainActor
    func testEmptyAndDisabledTriggersDoNotMatchOrCountUsage() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        service.addSnippet(trigger: "", replacement: "empty")
        service.addSnippet(trigger: "sig", replacement: "Best regards")
        service.toggleSnippet(try XCTUnwrap(service.snippets.first { $0.trigger == "sig" }))

        XCTAssertEqual(service.applySnippets(to: "sig"), "sig")
        XCTAssertEqual(service.applySnippets(to: ""), "")
        XCTAssertTrue(service.snippets.allSatisfy { $0.usageCount == 0 })
    }

    @MainActor
    func testSnippetsReplaceCaseInsensitiveTriggersAndTrackUsage() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = SnippetService(appSupportDirectory: appSupportDirectory)
        service.addSnippet(trigger: "sig", replacement: "Best regards", caseSensitive: false)

        let output = service.applySnippets(to: "SIG")

        XCTAssertEqual(output, "Best regards")
        XCTAssertEqual(service.enabledSnippetsCount, 1)
        XCTAssertEqual(service.snippets.first?.usageCount, 1)
    }

    @MainActor
    func testDeferredUsageCountsAreSavedOnlyWhenRequested() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = SnippetService(appSupportDirectory: appSupportDirectory)
        service.addSnippet(trigger: "sig", replacement: "Best regards", caseSensitive: false)

        XCTAssertEqual(service.applySnippets(to: "sig", deferUsageCountSave: true), "Best regards")
        XCTAssertEqual(service.applySnippets(to: "sig", deferUsageCountSave: true), "Best regards")
        XCTAssertEqual(service.snippets.first?.usageCount, 2)
        XCTAssertEqual(SnippetService(appSupportDirectory: appSupportDirectory).snippets.first?.usageCount, 0)

        service.saveDeferredUsageCounts()

        XCTAssertEqual(SnippetService(appSupportDirectory: appSupportDirectory).snippets.first?.usageCount, 2)
    }

    @MainActor
    func testSyncedTagsSurviveALocalEditAndARestart() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        let synced = UserDataSyncSnippet(
            trigger: ";sig", replacement: "Regards", caseSensitive: false, isEnabled: true,
            tags: ["work", "email"], createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 10)
        )
        try service.applyUserDataSyncMutations([.upsertSnippet(synced)])

        let snippet = try XCTUnwrap(service.snippets.first)
        service.updateSnippet(snippet, trigger: ";sig", replacement: "Thanks", caseSensitive: false)

        let reopened = SnippetService(appSupportDirectory: directory).userDataSyncSnippets()
        XCTAssertEqual(reopened.map(\.replacement), ["Thanks"])
        XCTAssertEqual(reopened.map(\.tags), [["work", "email"]])
    }

    @MainActor
    func testSyncMutationBatchMatchesApplyingEachMutationAlone() throws {
        // The batch looks snippets up through an index built once per call (#2072).
        func snippet(_ trigger: String, _ replacement: String = "Regards", updatedAt: TimeInterval = 10) -> UserDataSyncSnippet {
            UserDataSyncSnippet(
                trigger: trigger, replacement: replacement, caseSensitive: false, isEnabled: true,
                createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: updatedAt)
            )
        }
        let mutations: [UserDataSyncMutation] = [
            .upsertSnippet(snippet(";SIG-3", "Thanks", updatedAt: 20)),
            .deleteSnippet(itemID: UserDataSyncIdentity.snippetItemID(trigger: ";sig-5")),
            .upsertSnippet(snippet(";new", updatedAt: 20)),
            .deleteSnippet(itemID: UserDataSyncIdentity.snippetItemID(trigger: ";missing")),
        ]
        func apply(batched: Bool) throws -> [UserDataSyncSnippet] {
            let directory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(directory) }
            let service = SnippetService(appSupportDirectory: directory)
            try service.applyUserDataSyncMutations((0..<20).map { .upsertSnippet(snippet(";sig-\($0)")) })
            if batched {
                try service.applyUserDataSyncMutations(mutations)
            } else {
                for mutation in mutations { try service.applyUserDataSyncMutations([mutation]) }
            }
            return service.userDataSyncSnippets().sorted { $0.trigger < $1.trigger }
        }

        let batched = try apply(batched: true)

        XCTAssertEqual(batched, try apply(batched: false))
        XCTAssertEqual(batched.count, 20)
        XCTAssertEqual(batched.first { $0.trigger == ";SIG-3" }?.replacement, "Thanks")
        XCTAssertTrue(batched.contains { $0.trigger == ";new" })
        XCTAssertFalse(batched.contains { $0.trigger == ";sig-5" })
    }

    @MainActor
    func testTagRestorationOnlyFillsAnUnchangedTaglessCopy() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = SnippetService(appSupportDirectory: directory)
        func snippet(_ trigger: String, tags: [String] = []) -> UserDataSyncSnippet {
            UserDataSyncSnippet(
                trigger: trigger, replacement: "Regards", caseSensitive: false, isEnabled: true,
                tags: tags, createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 10)
            )
        }
        try service.applyUserDataSyncMutations([.upsertSnippet(snippet(";sig")), .upsertSnippet(snippet(";edited"))])
        let edited = try XCTUnwrap(service.snippets.first { $0.trigger == ";edited" })
        service.updateSnippet(edited, trigger: ";edited", replacement: "Changed", caseSensitive: false)

        try service.applyUserDataSyncMutations([
            .restoreSnippetTags(snippet(";sig", tags: ["work"])),
            .restoreSnippetTags(snippet(";edited", tags: ["work"]))
        ])

        let tags = Dictionary(uniqueKeysWithValues: service.userDataSyncSnippets().map { ($0.trigger, $0.tags) })
        XCTAssertEqual(tags, [";sig": ["work"], ";edited": []])
    }

    @MainActor
    func testExistingSnippetStoreMigratesWithoutLosingSnippets() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let originalID = UUID()
        try autoreleasepool {
            let (_, context) = try SwiftDataStoreFactory.create(
                for: [SnippetSchemaBeforeTags.Snippet.self],
                storeName: "snippets",
                in: directory
            )
            context.insert(SnippetSchemaBeforeTags.Snippet(id: originalID))
            try context.save()
        }

        let service = SnippetService(appSupportDirectory: directory)
        let snippet = try XCTUnwrap(service.snippets.first)
        XCTAssertEqual(snippet.id, originalID)
        XCTAssertEqual(snippet.usageCount, 3)
        XCTAssertEqual(snippet.tags, [])
        XCTAssertEqual(service.applySnippets(to: "sig"), "Best regards")
    }
}

/// The persisted model before tag support, to exercise real lightweight migration.
private enum SnippetSchemaBeforeTags {
    @Model
    final class Snippet {
        var id: UUID
        var trigger: String
        var replacement: String
        var caseSensitive: Bool
        var isEnabled: Bool
        var createdAt: Date
        var updatedAt: Date?
        var usageCount: Int

        init(id: UUID) {
            let now = Date()
            self.id = id
            trigger = "sig"
            replacement = "Best regards"
            caseSensitive = false
            isEnabled = true
            createdAt = now
            updatedAt = now
            usageCount = 3
        }
    }
}
