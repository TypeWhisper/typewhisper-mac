import AppKit
import XCTest
@testable import TypeWhisper

/// App Review rejects synthetic paste under guideline 2.4.5, so this edition only copies.
@MainActor
final class AppStoreClipboardOnlyTests: XCTestCase {
    func testDictationIsCopied() async throws {
        XCTAssertFalse(TextInsertionService.canEnableAutomaticPaste)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("AppStoreClipboardOnlyTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("earlier clipboard", forType: .string)
        let service = TextInsertionService()
        service.pasteboardProvider = { pasteboard }

        // False even on a Mac where an earlier version was allowed to post events.
        XCTAssertFalse(service.isAccessibilityGranted)

        let result = try await service.insertText("Hello", preserveClipboard: true, autoEnter: true)

        XCTAssertEqual(result, .copiedToClipboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Hello")
    }

    /// The stand-ins in AppStoreAccessibilityStubs.swift answer like a denied access.
    func testSharedCodeCannotReadOtherApps() {
        let service = TextInsertionService()
        service.accessibilityGrantedOverride = true

        XCTAssertNil(service.getFocusedTextElement())
        XCTAssertNil(service.focusedElementPosition())
        XCTAssertFalse(service.insertTextAt(element: TypeWhisper.AXUIElementCreateSystemWide(), text: "Hello"))
    }

    /// Otherwise a workflow saved with "When I say press enter" drops those words without pressing Enter.
    func testNoEnterModeIsAvailableWithoutAutomaticPaste() {
        XCTAssertEqual(WorkflowAutoEnterMode.allCases.filter(\.isAvailable), [.never])
    }

    /// Premium inserts directly through this macOS service, which this edition's own Info.plist declares.
    func testInfoPlistDeclaresTheDictationService() throws {
        let services = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]])
        let service = try XCTUnwrap(services.first { $0["NSMessage"] as? String == "dictate" })
        XCTAssertEqual((service["NSKeyEquivalent"] as? [String: String])?["default"], "$@ ")
        XCTAssertEqual(service["NSPortName"] as? String, Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
    }
}
