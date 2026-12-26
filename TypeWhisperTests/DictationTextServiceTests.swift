import AppKit
import XCTest
@testable import TypeWhisper

/// The macOS service that inserts dictated text without Accessibility.
@MainActor
final class DictationTextServiceTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    private var hotkeys: HotkeyService!
    private var recordingID: UUID?
    private var processingID: UUID?
    private var answersWithText = true
    private var modifiers: NSEvent.ModifierFlags = []
    private var time: TimeInterval = 0
    private var onEvents: () -> Void = {}
    private var clock = Date()

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("DictationTextServiceTests-\(UUID().uuidString)"))
        pasteboard.setString("selected text", forType: .string)
        hotkeys = HotkeyService()
        hotkeys.dictationHotkeysPaused = false
        hotkeys.now = { [unowned self] in clock }
        hotkeys.onDictationStart = { [unowned self] _ in recordingID = UUID() }
        hotkeys.onDictationStop = { [unowned self] in
            processingID = recordingID
            recordingID = nil
        }
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
        hotkeys = nil
    }

    private func makeService() -> DictationTextService {
        DictationTextService(
            hotkeyService: hotkeys,
            recordingSessionID: { [unowned self] in recordingID },
            isProcessing: { [unowned self] in processingID == $0 },
            answersWithText: { [unowned self] in answersWithText },
            pressedModifiers: { [unowned self] in modifiers },
            processEvents: { [unowned self] in onEvents() },
            uptime: { [unowned self] in time }
        )
    }

    /// The target app ignores the keyboard while it waits, so a toggled dictation must not keep
    /// its request open.
    func testShortPressAnswersWithNothingAndTheNextPressWithTheText() throws {
        let service = makeService()
        service.answerRequest(on: pasteboard)

        XCTAssertNil(pasteboard.string(forType: .string))
        let sessionID = try XCTUnwrap(recordingID)
        XCTAssertTrue(hotkeys.activeDictationCanBecomeToggle)

        onEvents = { [unowned self] in
            XCTAssertFalse(service.deliver("Another dictation", outputFormat: nil, sessionID: UUID()))
            XCTAssertTrue(service.deliver("Hello", outputFormat: nil, sessionID: sessionID))
            processingID = nil
        }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "Hello")
        XCTAssertFalse(service.deliver("Hello", outputFormat: nil, sessionID: sessionID))
    }

    func testHeldShortcutAnswersWithTheTextAfterItsRelease() {
        let service = makeService()
        // The shortcut may have been changed in System Settings.
        modifiers = [.command, .shift]
        onEvents = { [unowned self] in
            if let processingID {
                XCTAssertTrue(service.deliver("Held", outputFormat: nil, sessionID: processingID))
            } else {
                // Longer than the press that keeps recording.
                clock += 2
                modifiers = []
            }
        }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "Held")
    }

    /// Without Premium in the App Store edition, or with Accessibility in the direct one.
    func testTheUsualInsertionNeverWaitsForText() throws {
        answersWithText = false
        onEvents = { XCTFail("The request must not wait") }
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(processingID, sessionID)
        XCTAssertFalse(service.deliver("Hello", outputFormat: nil, sessionID: sessionID))
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    func testTheUsualInsertionStillStopsOnTheReleaseOfAHeldShortcut() async throws {
        answersWithText = false
        modifiers = [.command, .control]
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        // Key repeat asks again and must not stop the dictation.
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(recordingID, sessionID)

        clock += 2
        modifiers = []
        for _ in 0..<200 where processingID == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(processingID, sessionID)
    }

    func testAStopShortcutThatStaysHeldStartsNoNewDictation() throws {
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        modifiers = [.command, .control]
        onEvents = { [unowned self] in
            XCTAssertTrue(service.deliver("Hello", outputFormat: nil, sessionID: sessionID))
            processingID = nil
        }
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Hello")

        service.answerRequest(on: pasteboard)
        XCTAssertNil(recordingID)
        modifiers = []
    }

    /// The target app drops an answer after `NSTimeout`, so the text must go to the clipboard.
    func testLateTextIsNotDelivered() throws {
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        onEvents = { [unowned self] in time += 60 }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(processingID, sessionID)
        XCTAssertFalse(service.deliver("Late", outputFormat: nil, sessionID: sessionID))
    }

    func testPausedShortcutsStartNoDictation() {
        hotkeys.dictationHotkeysPaused = true
        defer { hotkeys.dictationHotkeysPaused = false }
        makeService().answerRequest(on: pasteboard)

        XCTAssertNil(recordingID)
    }

    /// The service only reaches the app through these Info.plist entries.
    func testInfoPlistDeclaresTheService() throws {
        let services = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]])
        let service = try XCTUnwrap(services.first { $0["NSMessage"] as? String == "dictate" })
        // An uppercase letter would add Shift, and shortcuts without Command do not reach every app.
        XCTAssertEqual((service["NSKeyEquivalent"] as? [String: String])?["default"], "^~@j")
        XCTAssertEqual(service["NSTimeout"] as? String, "120000")
        XCTAssertNil(service["NSSendTypes"])
        // AppKit builds this selector from NSMessage.
        XCTAssertEqual(
            NSStringFromSelector(#selector(FinderTranscriptionService.dictate(_:userData:error:))),
            "dictate:userData:error:"
        )
    }
}
