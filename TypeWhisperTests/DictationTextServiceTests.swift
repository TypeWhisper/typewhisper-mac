import AppKit
import os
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
    private var isShowingModalDialog = false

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
            uptime: { [unowned self] in time },
            isShowingModalDialog: { [unowned self] in isShowingModalDialog }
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

    /// The target app is blocked until it gets its answer. Text that takes longer than 30 s
    /// after the stop goes to the clipboard, also when the dictation never ends.
    func testARequestWaitsThirtySecondsForTheText() throws {
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        time += 300
        let stop = time
        onEvents = { [unowned self] in time += 0.5 }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(time - stop, 30)
        XCTAssertEqual(processingID, sessionID)
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertFalse(service.deliver("Late", outputFormat: nil, sessionID: sessionID))
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    func testTextJustBeforeTheLimitIsDeliveredOnce() throws {
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        onEvents = { [unowned self] in
            time += 29.5
            XCTAssertTrue(service.deliver("Just in time", outputFormat: nil, sessionID: sessionID))
        }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "Just in time")
        XCTAssertFalse(service.deliver("Just in time", outputFormat: nil, sessionID: sessionID))
    }

    func testTheLimitCountsFromTheReleaseOfAHeldShortcut() {
        let service = makeService()
        modifiers = [.command, .shift]
        onEvents = { [unowned self] in
            if let processingID {
                time += 25
                XCTAssertTrue(service.deliver("Held", outputFormat: nil, sessionID: processingID))
            } else {
                clock += 60
                time += 60
                modifiers = []
            }
        }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "Held")
    }

    /// The target app drops an answer after `NSTimeout`.
    func testAHeldShortcutNeverWaitsLongerThanTheWholeRequest() {
        let service = makeService()
        modifiers = [.command, .shift]
        onEvents = { [unowned self] in
            if processingID == nil {
                clock += 100
                time += 100
                modifiers = []
            } else {
                time += 0.5
            }
        }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(time, 110)
        XCTAssertNil(pasteboard.string(forType: .string))
    }

    /// Without modifiers only the timing tells a held key from two presses.
    func testAHeldKeyWithoutModifiersDoesNotStopItsDictation() throws {
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        time += NSEvent.keyRepeatDelay
        service.answerRequest(on: pasteboard)
        time += NSEvent.keyRepeatInterval
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(recordingID, sessionID)
        XCTAssertNil(processingID)
    }

    // MARK: - Shortcut that HotkeyService reports too

    private let shortcut = UnifiedHotkey(keyCode: 0x69, modifierFlags: 0, isFn: false)

    private func makeServiceWithReportedShortcut() -> DictationTextService {
        hotkeys.suspendMonitoring()
        hotkeys.setHotkeyForTesting(shortcut, for: .hybrid)
        hotkeys.serviceHotkeyProvider = { $0.first }
        hotkeys.updateServiceHotkeyForTesting()
        return makeService()
    }

    private func report(isDown: Bool) {
        hotkeys.processCarbonHotkeyForTesting(slotType: .hybrid, hotkey: shortcut, isPressed: isDown)
    }

    func testAPressReportedBeforeItsRequestCountsOnce() async throws {
        let service = makeServiceWithReportedShortcut()
        report(isDown: true)
        let sessionID = try XCTUnwrap(recordingID)
        onEvents = { [unowned self] in report(isDown: false) }
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(recordingID, sessionID)
        XCTAssertNil(pasteboard.string(forType: .string))

        clock += 1
        time += 1
        // Past the time in which HotkeyService drops a second report of the same press.
        try await Task.sleep(for: .milliseconds(200))
        report(isDown: true)
        XCTAssertEqual(processingID, sessionID)
        onEvents = { [unowned self] in
            XCTAssertTrue(service.deliver("Hello", outputFormat: nil, sessionID: sessionID))
            processingID = nil
        }
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Hello")
        XCTAssertNil(recordingID)
    }

    func testAPressReportedAfterItsRequestCountsOnce() throws {
        let service = makeServiceWithReportedShortcut()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        time += 0.02
        report(isDown: true)
        report(isDown: false)

        XCTAssertEqual(recordingID, sessionID)
        XCTAssertNil(processingID)
    }

    func testAReportedShortcutThatIsHeldAnswersAfterItsRelease() {
        let service = makeServiceWithReportedShortcut()
        report(isDown: true)
        onEvents = { [unowned self] in
            if let processingID {
                XCTAssertTrue(service.deliver("Held", outputFormat: nil, sessionID: processingID))
            } else {
                clock += 2
                report(isDown: false)
            }
        }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "Held")
    }

    func testACheckOfTheShortcutStartsNoDictation() {
        let service = makeService()
        service.takesCheckRequest = { true }
        service.answerRequest(on: pasteboard)
        XCTAssertNil(recordingID)
        service.takesCheckRequest = { false }
        service.answerRequest(on: pasteboard)
        XCTAssertNotNil(recordingID)
    }

    func testARequestDuringAModalDialogIsAnsweredWithNothingAtOnce() throws {
        onEvents = { XCTFail("The request must not wait") }
        let service = makeService()
        isShowingModalDialog = true
        service.answerRequest(on: pasteboard)
        XCTAssertNil(recordingID)
        XCTAssertNil(pasteboard.string(forType: .string))

        isShowingModalDialog = false
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        isShowingModalDialog = true
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(recordingID, sessionID)
    }

    /// AppKit receives requests in the default mode only.
    func testTheDefaultRunLoopModeIsServedDuringModalDialogs() {
        DictationTextService.receiveRequestsDuringModalDialogs()
        let isServed = OSAllocatedUnfairLock(initialState: false)
        RunLoop.main.perform(inModes: [.default]) { isServed.withLock { $0 = true } }
        let end = Date(timeIntervalSinceNow: 2)
        while !isServed.withLock({ $0 }), Date() < end {
            RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.2))
        }
        XCTAssertTrue(isServed.withLock { $0 })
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
        let shortcut = (service["NSKeyEquivalent"] as? [String: String])?["default"]
        #if APPSTORE
        // `SetupWizardDefaultHotkey.directInsertionHotkey`
        XCTAssertEqual(shortcut, "$@ ")
        #else
        // An uppercase letter would add Shift.
        XCTAssertEqual(shortcut, "^~@j")
        #endif
        XCTAssertEqual(service["NSTimeout"] as? String, "120000")
        XCTAssertNil(service["NSSendTypes"])
        // AppKit builds this selector from NSMessage.
        XCTAssertEqual(
            NSStringFromSelector(#selector(FinderTranscriptionService.dictate(_:userData:error:))),
            "dictate:userData:error:"
        )
    }
}
