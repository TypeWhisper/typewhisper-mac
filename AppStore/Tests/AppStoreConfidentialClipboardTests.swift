import AppKit
import XCTest
@testable import TypeWhisper

/// Workflows in this edition work on copied text only, so the clipboard is their only input.
@MainActor
final class AppStoreConfidentialClipboardTests: XCTestCase {
    func testWorkflowAsksForOtherCopiedText() async throws {
        let previousLanguage = UserDefaults.standard.object(forKey: UserDefaultsKeys.preferredAppLanguage)
        UserDefaults.standard.set("en", forKey: UserDefaultsKeys.preferredAppLanguage)
        defer { UserDefaults.standard.set(previousLanguage, forKey: UserDefaultsKeys.preferredAppLanguage) }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("AppStoreConfidentialClipboardTests-\(UUID().uuidString)")
        )
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("Invented sample text", forType: .string)
        pasteboard.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))

        let textInsertionService = TextInsertionService()
        textInsertionService.pasteboardProvider = { pasteboard }
        textInsertionService.captureActiveAppOverride = { ("Notes", nil, nil) }

        let handler = PromptPaletteHandler(
            textInsertionService: textInsertionService,
            workflowService: WorkflowService(appSupportDirectory: directory),
            historyService: HistoryService(appSupportDirectory: directory),
            recentTranscriptionStore: RecentTranscriptionStore(),
            promptProcessingService: PromptProcessingService(),
            soundService: SoundService(),
            accessibilityAnnouncementService: AccessibilityAnnouncementService()
        )
        let errorShown = expectation(description: "private clipboard error shown")
        var errorMessage: String?
        handler.onShowError = { message in
            errorMessage = message
            errorShown.fulfill()
        }
        handler.processWorkflowDirectly(
            workflow: Workflow(name: "Cleanup", template: .cleanedText, trigger: .manual()),
            currentState: .idle,
            soundFeedbackEnabled: false
        )
        await fulfillment(of: [errorShown], timeout: 5)

        XCTAssertEqual(
            errorMessage,
            "The clipboard content is private and is not used. Copy other text first."
        )
        XCTAssertFalse(handler.isVisible)
    }
}
