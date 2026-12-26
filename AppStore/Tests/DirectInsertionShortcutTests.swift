import AppKit
import Combine
import XCTest
@testable import TypeWhisper

/// Who gets the dictation shortcut: TypeWhisper or, for direct insertion, the frontmost app.
@MainActor
final class DirectInsertionShortcutTests: XCTestCase {
    private let bundled = DirectInsertionShortcut.bundledHotkey
    private let f13 = UnifiedHotkey(keyCode: 0x69, modifierFlags: 0, isFn: false)
    private let fn = UnifiedHotkey(keyCode: 0, modifierFlags: 0, isFn: true)
    private let premium = CurrentValueSubject<Bool, Never>(true)
    private var hotkeys: HotkeyService!
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var canListen = true
    private var isKeyDown = false
    private var monitoringChanges: [Bool] = []

    override func setUp() async throws {
        suiteName = "DirectInsertionShortcutTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        hotkeys = HotkeyService()
        hotkeys.suspendMonitoring()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        hotkeys = nil
    }

    private func makeShortcut() -> DirectInsertionShortcut {
        DirectInsertionShortcut(
            hotkeyService: hotkeys,
            premiumAccess: premium.eraseToAnyPublisher(),
            defaults: defaults,
            canListenToEvents: { [unowned self] in canListen },
            isKeyDown: { [unowned self] _ in isKeyDown },
            setMonitoring: { [unowned self] _, isOn in monitoringChanges.append(isOn) }
        )
    }

    private func serviceHotkey(with hotkey: UnifiedHotkey) -> UnifiedHotkey? {
        hotkeys.setHotkeyForTesting(hotkey, for: .hybrid)
        hotkeys.updateServiceHotkeyForTesting()
        return hotkeys.serviceHotkey
    }

    func testTheBundledShortcutNeedsNoStep() {
        let shortcut = makeShortcut()
        XCTAssertEqual(serviceHotkey(with: bundled), bundled)
        XCTAssertEqual(shortcut.status(for: [bundled]), .complete)
        canListen = false
        XCTAssertEqual(shortcut.status(for: [bundled]), .textFieldsOnly)
    }

    func testWithoutPremiumTypeWhisperKeepsTheShortcutAndAsksForNothing() {
        let shortcut = makeShortcut()
        premium.send(false)
        canListen = false
        XCTAssertNil(serviceHotkey(with: bundled))
        XCTAssertEqual(shortcut.status(for: [bundled]), .complete)
        XCTAssertEqual(shortcut.status(for: [f13]), .complete)
        XCTAssertEqual(shortcut.status(for: [fn]), .complete)

        premium.send(true)
        XCTAssertEqual(serviceHotkey(with: bundled), bundled)
    }

    func testAnotherShortcutIsLeftToTheAppOnlyAfterItsPressArrived() async throws {
        let shortcut = makeShortcut()
        XCTAssertNil(serviceHotkey(with: f13))
        XCTAssertEqual(shortcut.status(for: [f13]), .needsSystemSettings(f13))
        XCTAssertFalse(shortcut.takesCheckRequest())

        shortcut.beginCheck(of: f13)
        XCTAssertEqual(monitoringChanges, [false])
        shortcut.keyPressed(keyCode: f13.keyCode, modifiers: .function)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(shortcut.checkFailed)
        XCTAssertNil(serviceHotkey(with: f13))

        // The service still has its old shortcut.
        shortcut.keyPressed(keyCode: bundled.keyCode, modifiers: NSEvent.ModifierFlags(rawValue: bundled.modifierFlags))
        XCTAssertTrue(shortcut.takesCheckRequest())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(serviceHotkey(with: f13))

        isKeyDown = true
        shortcut.keyPressed(keyCode: f13.keyCode, modifiers: .function)
        XCTAssertTrue(shortcut.takesCheckRequest())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(shortcut.checkFailed)
        // Key repeat of the check must not start a dictation.
        XCTAssertTrue(shortcut.takesCheckRequest())
        XCTAssertEqual(monitoringChanges, [false])

        isKeyDown = false
        for _ in 0..<200 where monitoringChanges.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(monitoringChanges, [false, true])
        XCTAssertFalse(shortcut.takesCheckRequest())
        XCTAssertEqual(serviceHotkey(with: f13), f13)
        XCTAssertEqual(shortcut.status(for: [f13]), .complete)
        // A service has one shortcut, so the bundled one is gone.
        XCTAssertEqual(shortcut.status(for: [bundled]), .needsSystemSettings(bundled))
        // It survives a restart.
        XCTAssertEqual(makeShortcut().status(for: [f13]), .complete)
    }

    /// TypeWhisper would take the key before System Settings sees it.
    func testTheShortcutIsReleasedOnlyWhileSystemSettingsIsInFront() async throws {
        let shortcut = makeShortcut()
        var starts = 0
        hotkeys.dictationHotkeysPaused = false
        hotkeys.onDictationStart = { _ in starts += 1 }
        hotkeys.setHotkeyForTesting(f13, for: .hybrid)

        shortcut.beginSteps(for: f13)
        shortcut.appActivated("com.apple.systempreferences", enteringHotkey: f13)
        hotkeys.processCarbonHotkeyForTesting(slotType: .hybrid, hotkey: f13, isPressed: true)
        hotkeys.processCarbonHotkeyForTesting(slotType: .hybrid, hotkey: f13, isPressed: false)
        XCTAssertEqual(starts, 0)

        shortcut.appActivated("com.apple.TextEdit", enteringHotkey: f13)
        XCTAssertNil(hotkeys.releasedHotkey)

        shortcut.appActivated("com.apple.systempreferences", enteringHotkey: f13)
        shortcut.endSteps(for: bundled)
        XCTAssertEqual(hotkeys.releasedHotkey, f13)
        shortcut.endSteps(for: f13)
        XCTAssertNil(hotkeys.releasedHotkey)
        // Past the time in which HotkeyService drops a second report of the same press.
        try await Task.sleep(for: .milliseconds(200))
        hotkeys.processCarbonHotkeyForTesting(slotType: .hybrid, hotkey: f13, isPressed: true)
        XCTAssertEqual(starts, 1)
    }

    func testShortcutsMacOSDoesNotAcceptAreNamed() {
        let shortcut = makeShortcut()
        XCTAssertEqual(shortcut.status(for: [fn]), .unsupported(fn))
        XCTAssertEqual(shortcut.status(for: [fn, f13]), .needsSystemSettings(f13))
        XCTAssertEqual(shortcut.status(for: [fn, bundled]), .complete)
        XCTAssertEqual(shortcut.status(for: []), .complete)
    }
}
