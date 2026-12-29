import AppKit
import XCTest
@testable import TypeWhisper

/// Requests for dictated text that the app of the insertion key passes on.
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
            keyRepeat: { (0.5, 0.083) },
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
        time += 2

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

    /// Without Premium.
    func testTheUsualInsertionNeverWaitsForText() throws {
        answersWithText = false
        onEvents = { XCTFail("The request must not wait") }
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        time += 2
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
        time += 2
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
        time += 2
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
        time += 0.5
        service.answerRequest(on: pasteboard)
        time += 0.083
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(recordingID, sessionID)
        XCTAssertNil(processingID)
    }

    /// Times measured in Chrome with F13 held.
    func testAHeldKeyInABrowserDoesNotStopItsDictation() throws {
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        for pause in [0.404, 0.211, 0.115, 0.21, 0.114] {
            time += pause
            service.answerRequest(on: pasteboard)
        }

        XCTAssertEqual(recordingID, sessionID)
        XCTAssertNil(processingID)
    }

    /// Chromium browsers ask twice for one press.
    func testAPressThatAsksTwiceCountsOnce() async throws {
        let service = makeService()
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        time += 0.1
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(recordingID, sessionID)

        time += 2
        onEvents = { [unowned self] in
            time += 1
            XCTAssertTrue(service.deliver("Hello", outputFormat: nil, sessionID: sessionID))
            processingID = nil
        }
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Hello")
        time += 0.1
        service.answerRequest(on: pasteboard)
        XCTAssertNil(recordingID)

        time += 2
        try await Task.sleep(for: .milliseconds(100))
        service.answerRequest(on: pasteboard)
        XCTAssertNotNil(recordingID)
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

    /// The frontmost app was busy while the user held the shortcut.
    func testARequestAfterTheReleaseOfAReportedShortcutGetsItsText() throws {
        let service = makeServiceWithReportedShortcut()
        report(isDown: true)
        let sessionID = try XCTUnwrap(recordingID)
        clock += 1
        time += 1
        report(isDown: false)
        XCTAssertEqual(processingID, sessionID)
        // Releasing a modifier before the key reports two releases.
        hotkeys.onServiceHotkeyRelease?()
        onEvents = { [unowned self] in
            time += 0.01
            XCTAssertTrue(service.deliver("Held", outputFormat: nil, sessionID: sessionID))
            processingID = nil
        }
        service.answerRequest(on: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "Held")
    }

    // MARK: - Shortcut that only the service sees

    private var isKeyDown = false

    private func makeServiceWithUnreportedShortcut(
        _ hotkey: UnifiedHotkey, in slot: HotkeySlotType = .hybrid
    ) -> DictationTextService {
        hotkeys.suspendMonitoring()
        hotkeys.keyStateProvider = { [unowned self] in isKeyDown && $0 == hotkey.keyCode }
        hotkeys.modifierFlagsStateProvider = { [unowned self] in modifiers }
        hotkeys.setHotkeyForTesting(hotkey, for: slot)
        hotkeys.serviceHotkeyProvider = { $0.first }
        hotkeys.updateServiceHotkeyForTesting()
        return makeService()
    }

    /// Holds the key for `duration`, then delivers a text.
    private func hold(_ service: DictationTextService, for duration: TimeInterval) {
        isKeyDown = true
        onEvents = { [unowned self] in
            if let processingID {
                XCTAssertTrue(service.deliver("Held", outputFormat: nil, sessionID: processingID))
                self.processingID = nil
            } else {
                clock += duration
                time += duration
                isKeyDown = false
            }
        }
        service.answerRequest(on: pasteboard)
    }

    func testAHeldFunctionKeyAnswersAfterItsRelease() {
        let service = makeServiceWithUnreportedShortcut(shortcut)
        hold(service, for: 2)
        XCTAssertEqual(pasteboard.string(forType: .string), "Held")

        // Key repeat from the time the target app was waiting.
        for _ in 0..<100 {
            time += 0.01
            service.answerRequest(on: pasteboard)
        }
        XCTAssertNil(recordingID)
    }

    /// The user may keep the modifiers down after the key.
    func testAShortPressEndsWithTheKeyAndNotWithItsModifiers() {
        let service = makeServiceWithUnreportedShortcut(SetupWizardDefaultHotkey.directInsertionHotkey)
        modifiers = [.command, .shift]
        hold(service, for: 0.1)

        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertNotNil(recordingID)
        XCTAssertFalse(hotkeys.activeDictationAwaitsRelease)
    }

    /// The frontmost app was busy, and the user still holds the modifiers when it asks.
    func testARequestAfterTheReleaseOfTheKeyIsAShortPress() throws {
        let service = makeServiceWithUnreportedShortcut(SetupWizardDefaultHotkey.directInsertionHotkey)
        modifiers = [.command, .shift]
        hold(service, for: 2)
        XCTAssertEqual(pasteboard.string(forType: .string), "Held")

        clock += 1
        time += 1
        onEvents = { XCTFail("The request must not wait") }
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        XCTAssertFalse(hotkeys.activeDictationAwaitsRelease)

        clock += 1
        time += 1
        onEvents = { [unowned self] in
            XCTAssertTrue(service.deliver("Short", outputFormat: nil, sessionID: sessionID))
            processingID = nil
        }
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Short")
    }

    func testAReleasedModifierDoesNotEndTheHoldOfTheKey() {
        let service = makeServiceWithUnreportedShortcut(SetupWizardDefaultHotkey.directInsertionHotkey)
        modifiers = [.command, .shift]
        isKeyDown = true
        onEvents = { [unowned self] in
            if let processingID {
                XCTAssertTrue(service.deliver("Held", outputFormat: nil, sessionID: processingID))
                self.processingID = nil
            } else {
                // Command goes up after a time that alone would be a short press.
                let isFirstRelease = modifiers == [.command, .shift]
                clock += isFirstRelease ? 0.2 : 2
                time += isFirstRelease ? 0.2 : 2
                modifiers = [.shift]
                isKeyDown = isFirstRelease
            }
        }
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Held")
    }

    /// The shortcut was changed in System Settings, so TypeWhisper does not know its key.
    func testAHeldShortcutFromSystemSettingsStillAnswersAfterItsRelease() {
        let service = makeServiceWithUnreportedShortcut(SetupWizardDefaultHotkey.directInsertionHotkey)
        modifiers = [.command, .shift]
        hold(service, for: 2)
        pasteboard.clearContents()

        clock += 1
        time += 1
        modifiers = [.command, .option, .control]
        onEvents = { [unowned self] in
            if let processingID {
                XCTAssertTrue(service.deliver("Changed", outputFormat: nil, sessionID: processingID))
                self.processingID = nil
            } else {
                clock += 2
                time += 2
                modifiers = []
            }
        }
        service.answerRequest(on: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Changed")
    }

    func testASecondPressAfterTheKeyRepeatDelayIsNoRepeat() {
        let service = makeServiceWithUnreportedShortcut(shortcut)
        hold(service, for: 0.1)
        XCTAssertNotNil(recordingID)

        // The key repeat delay is 0.5 s, and the first press took 0.1 s.
        clock += 0.4
        time += 0.4
        hold(service, for: 0.1)
        XCTAssertNil(recordingID)
        XCTAssertEqual(pasteboard.string(forType: .string), "Held")
    }

    func testPushToTalkStopsAfterAShortPressToo() {
        let service = makeServiceWithUnreportedShortcut(shortcut, in: .pushToTalk)
        hold(service, for: 0.1)

        XCTAssertNil(recordingID)
        XCTAssertEqual(pasteboard.string(forType: .string), "Held")
    }

    func testPushToTalkRecordsUntilTheNextPressWhenItsReleaseCannotBeSeen() throws {
        let service = makeServiceWithUnreportedShortcut(shortcut, in: .pushToTalk)
        service.answerRequest(on: pasteboard)
        let sessionID = try XCTUnwrap(recordingID)
        clock += 2
        time += 2
        onEvents = { [unowned self] in
            XCTAssertTrue(service.deliver("Next press", outputFormat: nil, sessionID: sessionID))
            processingID = nil
        }
        service.answerRequest(on: pasteboard)
        XCTAssertNil(recordingID)
        XCTAssertEqual(pasteboard.string(forType: .string), "Next press")
    }

    func testToggleKeepsRecordingAfterALongPress() {
        let service = makeServiceWithUnreportedShortcut(shortcut, in: .toggle)
        hold(service, for: 2)

        XCTAssertNotNil(recordingID)
        XCTAssertNil(pasteboard.string(forType: .string))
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

    func testPausedShortcutsStartNoDictation() {
        hotkeys.dictationHotkeysPaused = true
        defer { hotkeys.dictationHotkeysPaused = false }
        makeService().answerRequest(on: pasteboard)

        XCTAssertNil(recordingID)
    }
}
