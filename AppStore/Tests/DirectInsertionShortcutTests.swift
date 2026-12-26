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
    private var isDelivered = false
    private var testCount = 0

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
            isDelivered: { [unowned self] _ in
                testCount += 1
                return isDelivered
            }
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
        XCTAssertEqual(testCount, 0)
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

    func testAnotherShortcutIsLeftToTheAppOnlyAfterItWasFound() {
        let shortcut = makeShortcut()
        XCTAssertNil(serviceHotkey(with: f13))
        XCTAssertEqual(shortcut.status(for: [f13]), .needsSystemSettings(f13))

        shortcut.check(f13)
        XCTAssertTrue(shortcut.testFailed)
        XCTAssertNil(serviceHotkey(with: f13))

        isDelivered = true
        shortcut.check(f13)
        XCTAssertFalse(shortcut.testFailed)
        XCTAssertEqual(serviceHotkey(with: f13), f13)
        XCTAssertEqual(shortcut.status(for: [f13]), .complete)
        // A service has one shortcut, so the bundled one is gone.
        XCTAssertEqual(shortcut.status(for: [bundled]), .needsSystemSettings(bundled))
        // It survives a restart.
        XCTAssertEqual(makeShortcut().status(for: [f13]), .complete)
    }

    func testShortcutsMacOSDoesNotAcceptAreNamed() {
        let shortcut = makeShortcut()
        XCTAssertEqual(shortcut.status(for: [fn]), .unsupported(fn))
        XCTAssertEqual(shortcut.status(for: [fn, f13]), .needsSystemSettings(f13))
        XCTAssertEqual(shortcut.status(for: [fn, bundled]), .complete)
        XCTAssertEqual(shortcut.status(for: []), .complete)
    }
}
