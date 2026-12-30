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

    func testListenOnlyCallbackPassesEscapeAndReturnWhileMainIsBusy() async throws {
        let service = HotkeyService()
        service.isCancellationAvailable = true
        service.submitOnEnterSessionID = UUID()
        let cancel = expectation(description: "Escape reaches the cancellation handler")
        service.onCancelPressed = { cancel.fulfill() }
        service.onSubmitDictationPressed = { _ in XCTFail("A listen-only tap must never submit") }
        for key: CGKeyCode in [0x24, 0x35] {
            let input = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true))
            input.flags = []
            let start = DispatchTime.now().uptimeNanoseconds
            XCTAssertFalse(service.decideEventTapEventForTesting(input))
            XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start, 50_000_000)
        }
        await fulfillment(of: [cancel], timeout: 1)
    }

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

    /// Letting go of Option before Space makes the event tap report two releases, but Carbon only
    /// one. The extra one must not cancel a later release that the event tap misses.
    func testExtraEventTapReleaseDoesNotCancelALaterCarbonRelease() async throws {
        let service = HotkeyService()
        service.suspendMonitoring()
        service.setHotkeyForTesting(hotkey, for: .pushToTalk)
        var actions: [String] = []
        service.onDictationStart = { _ in actions.append("start") }
        service.onDictationStop = { actions.append("stop") }

        try await releaseModifierFirst(service)
        reportThroughCarbon(service, slotType: .pushToTalk)
        XCTAssertEqual(actions, ["start", "stop"])

        // Secure Input is on: only Carbon reports the next press.
        try await waitPastDedupWindow()
        reportThroughCarbon(service, slotType: .pushToTalk)
        XCTAssertEqual(actions, ["start", "stop", "start", "stop"])

        // Secure Input starts during a press: only Carbon reports its release.
        try await waitPastDedupWindow()
        try await releaseModifierFirst(service)
        reportThroughCarbon(service, slotType: .pushToTalk)
        try await waitPastDedupWindow()
        try await report(service, keyCode: 0x31, isDown: true, flags: .maskAlternate)
        try await waitPastDedupWindow()
        reportThroughCarbon(service, slotType: .pushToTalk)
        XCTAssertEqual(actions.suffix(4), ["start", "stop", "start", "stop"])
    }

    private func releaseModifierFirst(_ service: HotkeyService) async throws {
        try await report(service, keyCode: 0x31, isDown: true, flags: .maskAlternate)
        try await report(service, keyCode: 0x3A, isDown: false, type: .flagsChanged)
        try await waitPastDedupWindow()
        try await report(service, keyCode: 0x31, isDown: false)
    }

    private func pressAndRelease(_ service: HotkeyService) async throws {
        try await report(service, keyCode: 0x31, isDown: true, flags: .maskAlternate)
        try await report(service, keyCode: 0x31, isDown: false, flags: .maskAlternate)
    }

    private func report(
        _ service: HotkeyService,
        keyCode: CGKeyCode,
        isDown: Bool,
        flags: CGEventFlags = [],
        type: CGEventType? = nil
    ) async throws {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: isDown))
        if let type { event.type = type }
        event.flags = flags
        service.processEventForTesting(try XCTUnwrap(NSEvent(cgEvent: event)), source: .eventTap)
        // The event tap runs its actions in later main queue blocks.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func reportThroughCarbon(_ service: HotkeyService, slotType: HotkeySlotType = .hybrid) {
        service.processCarbonHotkeyForTesting(slotType: slotType, hotkey: hotkey, isPressed: true)
        service.processCarbonHotkeyForTesting(slotType: slotType, hotkey: hotkey, isPressed: false)
    }

    private func waitPastDedupWindow() async throws {
        try await Task.sleep(for: .milliseconds(200))
    }
}
