import AppKit
import XCTest
@testable import TypeWhisper

/// With Input Monitoring, the listen-only event tap and Carbon both report a shortcut such as
/// Option-Space. Carbon's copy waits for the main thread, which starting a dictation can block.
@MainActor
final class AppStoreHotkeyDuplicateTests: XCTestCase {
    private let hotkey = UnifiedHotkey(
        keyCode: 0x31,
        modifierFlags: NSEvent.ModifierFlags.option.rawValue,
        isFn: false
    )

    func testLateCarbonCopyNeitherStopsNorStartsADictation() async throws {
        let service = HotkeyService()
        service.suspendMonitoring()
        service.setHotkeyForTesting(hotkey, for: .hybrid)
        var actions: [String] = []
        service.onDictationStart = { _ in actions.append("start") }
        service.onDictationStop = { actions.append("stop") }

        try await pressAndRelease(service)
        try await waitPastDedupWindow()
        reportThroughCarbon(service)
        XCTAssertEqual(actions, ["start"])

        try await waitPastDedupWindow()
        try await pressAndRelease(service)
        try await waitPastDedupWindow()
        reportThroughCarbon(service)
        XCTAssertEqual(actions, ["start", "stop"])
    }

    /// Secure Input hides the keys from the event tap, but not from Carbon.
    func testCarbonStillWorksWhenTheEventTapReportsNothing() async throws {
        let service = HotkeyService()
        service.suspendMonitoring()
        service.setHotkeyForTesting(hotkey, for: .hybrid)
        var actions: [String] = []
        service.onDictationStart = { _ in actions.append("start") }
        service.onDictationStop = { actions.append("stop") }

        try await pressAndRelease(service)
        reportThroughCarbon(service)
        try await waitPastDedupWindow()
        reportThroughCarbon(service)

        XCTAssertEqual(actions, ["start", "stop"])
    }

    private func pressAndRelease(_ service: HotkeyService) async throws {
        for isDown in [true, false] {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0x31, keyDown: isDown))
            event.flags = .maskAlternate
            service.processEventForTesting(try XCTUnwrap(NSEvent(cgEvent: event)), source: .eventTap)
        }
        // The event tap runs its actions in later main queue blocks.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func reportThroughCarbon(_ service: HotkeyService) {
        service.processCarbonHotkeyForTesting(slotType: .hybrid, hotkey: hotkey, isPressed: true)
        service.processCarbonHotkeyForTesting(slotType: .hybrid, hotkey: hotkey, isPressed: false)
    }

    private func waitPastDedupWindow() async throws {
        try await Task.sleep(for: .milliseconds(200))
    }
}
