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

    func testImportedMicrophoneBindingIsNotArmedButOrdinaryF5StillWorks() async throws {
        let defaults = UserDefaults.standard
        let keys = HotkeySlotType.allCases.flatMap { [$0.defaultsKey, $0.hotkeysDefaultsKey] }
        let originals = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, originals) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        keys.forEach { defaults.removeObject(forKey: $0) }
        let microphone = UnifiedHotkey(keyCode: 0xB0, modifierFlags: 0, isFn: false)
        let f5 = UnifiedHotkey(keyCode: 0x60, modifierFlags: 0, isFn: false)
        let saved = try JSONEncoder().encode([microphone, f5])
        defaults.set(saved, forKey: HotkeySlotType.toggle.hotkeysDefaultsKey)
        let service = HotkeyService()
        defer { service.suspendMonitoring() }
        service.loadHotkeysForTesting()
        XCTAssertEqual(service.hotkeys(for: .toggle), [f5])
        // An imported configuration must not activate a direct-edition feature;
        // it must also not destroy the valid original configuration on disk.
        XCTAssertEqual(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: HotkeySlotType.toggle.hotkeysDefaultsKey))), [microphone, f5])
        var starts = 0
        service.onDictationStart = { _ in starts += 1 }

        for flags: CGEventFlags in [[], .maskSecondaryFn] {
            for down in [true, false] {
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0xB0, keyDown: down))
                event.flags = flags
                XCTAssertFalse(service.decideEventTapEventForTesting(event))
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
        }
        XCTAssertEqual(starts, 0)
        try await report(service, keyCode: 0x60, isDown: true, flags: .maskSecondaryFn)
        try await report(service, keyCode: 0x60, isDown: false, flags: .maskSecondaryFn)
        XCTAssertEqual(starts, 1)
    }

    func testEditingGlobalVisibleShortcutsKeepsImportedMicrophone() throws {
        let defaults = UserDefaults.standard
        let key = HotkeySlotType.toggle.hotkeysDefaultsKey
        let keys = HotkeySlotType.allCases.flatMap { [$0.defaultsKey, $0.hotkeysDefaultsKey] }
        let originals = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, originals) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        keys.forEach { defaults.removeObject(forKey: $0) }
        let microphone = UnifiedHotkey(keyCode: 0xB0, modifierFlags: 0, isFn: false)
        let f5 = UnifiedHotkey(keyCode: 0x60, modifierFlags: 0, isFn: false)
        let other = UnifiedHotkey(keyCode: 0x31, modifierFlags: 0, isFn: false)
        let imported = try JSONEncoder().encode([microphone, f5])
        defaults.set(imported, forKey: key)
        let service = HotkeyService()
        service.accessibilityTrustedProvider = { false }
        defer { service.suspendMonitoring() }
        service.loadHotkeysForTesting()
        XCTAssertEqual(service.hotkeys(for: .toggle), [f5])
        let saved = try XCTUnwrap(defaults.data(forKey: key))

        // An unrelated edit and assigning the already selected visible key do
        // not rewrite the hidden direct-edition shortcut.
        service.updateHotkey(UnifiedHotkey(keyCode: 0x7A, modifierFlags: 0, isFn: false), for: .pushToTalk)
        service.updateHotkey(f5, for: .toggle)
        XCTAssertEqual(defaults.data(forKey: key), saved)
        service.replaceHotkey(f5, with: other, for: .toggle)
        XCTAssertEqual(Set(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: key)))), Set([microphone, other]))
        XCTAssertEqual(service.hotkeys(for: .toggle), [other])

        service.clearHotkey(for: .toggle)
        XCTAssertEqual(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: key))), [microphone])
        service.loadHotkeysForTesting()
        XCTAssertTrue(service.hotkeys(for: .toggle).isEmpty)
        // Explicit re-import remains authoritative: the app must not resurrect
        // a microphone binding from a previous in-memory configuration.
        defaults.set(try JSONEncoder().encode([f5]), forKey: key)
        service.loadHotkeysForTesting()
        XCTAssertEqual(service.hotkeys(for: .toggle), [f5])
        XCTAssertEqual(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: key))), [f5])
    }

    func testEditingGlobalShortcutKeepsLegacyImportedMicrophone() throws {
        let defaults = UserDefaults.standard
        let slot = HotkeySlotType.toggle
        let keys = [slot.defaultsKey, slot.hotkeysDefaultsKey]
        let originals = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, originals) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let microphone = UnifiedHotkey(keyCode: 0xB0, modifierFlags: 0, isFn: false)
        let f5 = UnifiedHotkey(keyCode: 0x60, modifierFlags: 0, isFn: false)
        defaults.removeObject(forKey: slot.hotkeysDefaultsKey)
        defaults.set(try JSONEncoder().encode(microphone), forKey: slot.defaultsKey)
        let service = HotkeyService()
        service.accessibilityTrustedProvider = { false }
        defer { service.suspendMonitoring() }
        service.updateHotkey(f5, for: slot)
        XCTAssertEqual(Set(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: slot.hotkeysDefaultsKey)))), Set([microphone, f5]))
        XCTAssertEqual(service.hotkeys(for: slot), [f5])
    }

    func testEditingOtherModuleShortcutDoesNotRemoveImportedMicrophone() throws {
        let defaults = UserDefaults.standard
        let first = "test.module.importedMicrophone"
        let second = "test.module.otherShortcut"
        let keys = [first, second].map { HotkeyService.moduleActionDefaultsKey(for: $0) }
        let originals = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, originals) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        let microphone = UnifiedHotkey(keyCode: 0xB0, modifierFlags: 0, isFn: false)
        let f5 = UnifiedHotkey(keyCode: 0x60, modifierFlags: 0, isFn: false)
        let other = UnifiedHotkey(keyCode: 0x31, modifierFlags: 0, isFn: false)
        let imported = [microphone, f5]
        defaults.set(try JSONEncoder().encode(imported), forKey: keys[0])
        defaults.removeObject(forKey: keys[1])
        let service = HotkeyService()
        service.accessibilityTrustedProvider = { false }
        defer { service.suspendMonitoring() }
        service.registerModuleHotkeyActions([first, second])

        XCTAssertEqual(service.hotkeys(forModuleAction: first), [f5])
        service.setHotkeys([other], forModuleAction: second)
        XCTAssertEqual(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: keys[0]))), imported)
        XCTAssertEqual(service.hotkeys(forModuleAction: second), [other])

        // Assigning a conflicting supported key still transfers it to the new
        // action. The unarmed import belongs to neither action's editable keys.
        service.setHotkeys([f5], forModuleAction: second)
        XCTAssertEqual(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: keys[0]))), [microphone])
        XCTAssertTrue(service.hotkeys(forModuleAction: first).isEmpty)
        XCTAssertEqual(service.hotkeys(forModuleAction: second), [f5])
    }

    func testClearingArmedModuleShortcutsKeepsImportedMicrophone() throws {
        let defaults = UserDefaults.standard
        let id = "test.module.combinedShortcuts"
        let key = HotkeyService.moduleActionDefaultsKey(for: id)
        let original = defaults.object(forKey: key)
        defer {
            if let original { defaults.set(original, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        let microphone = UnifiedHotkey(keyCode: 0xB0, modifierFlags: 0, isFn: false)
        let f5 = UnifiedHotkey(keyCode: 0x60, modifierFlags: 0, isFn: false)
        defaults.set(try JSONEncoder().encode([microphone, f5]), forKey: key)
        let service = HotkeyService()
        service.accessibilityTrustedProvider = { false }
        defer { service.suspendMonitoring() }
        service.registerModuleHotkeyActions([id])
        XCTAssertEqual(service.hotkeys(for: .moduleAction), [f5])

        // The global shortcut editor can remove a module action's visible key.
        service.clearHotkey(for: .moduleAction)
        XCTAssertEqual(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: key))), [microphone])
        XCTAssertTrue(service.hotkeys(for: .moduleAction).isEmpty)

        // Editing that module itself must also leave its unarmed import alone.
        service.setHotkeys([f5], forModuleAction: id)
        XCTAssertTrue(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: key))).contains(microphone))
        XCTAssertEqual(service.hotkeys(forModuleAction: id), [f5])
        service.setHotkeys([], forModuleAction: id)
        XCTAssertEqual(try JSONDecoder().decode([UnifiedHotkey].self, from: XCTUnwrap(
            defaults.data(forKey: key))), [microphone])
        XCTAssertTrue(service.hotkeys(for: .moduleAction).isEmpty)
    }

    func testInvalidMicrophoneBindingCannotMatchEvenIfInjectedDirectly() async throws {
        let service = HotkeyService()
        service.suspendMonitoring()
        let microphone = UnifiedHotkey(keyCode: 0xB0, modifierFlags: 0, isFn: false)
        service.setHotkeyForTesting(microphone, for: .toggle)
        service.onDictationStart = { _ in XCTFail("The App Store edition must not handle an unsupported binding") }
        service.onDictationStop = { XCTFail("There must be no matching release") }
        for source: HotkeyService.HotkeyEventSource in [.monitor, .eventTap] {
            for pressed in [true, false] {
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0xB0, keyDown: pressed))
                event.flags = .maskSecondaryFn
                XCTAssertFalse(service.processEventForTesting(try XCTUnwrap(NSEvent(cgEvent: event)), source: source))
            }
        }
        service.processCarbonHotkeyForTesting(slotType: .toggle, hotkey: microphone, isPressed: true)
        service.processCarbonHotkeyForTesting(slotType: .toggle, hotkey: microphone, isPressed: false)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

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
