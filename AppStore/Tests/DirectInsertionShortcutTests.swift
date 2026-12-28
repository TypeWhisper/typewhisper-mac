import AppKit
import Combine
import XCTest
@testable import TypeWhisper

/// Who gets the dictation shortcut: TypeWhisper or, for direct insertion, the frontmost app.
@MainActor
final class DirectInsertionShortcutTests: XCTestCase {
    private let f13 = UnifiedHotkey(keyCode: 0x69, modifierFlags: 0, isFn: false)
    private let f14 = UnifiedHotkey(keyCode: 0x6B, modifierFlags: 0, isFn: false)
    private let fn = UnifiedHotkey(keyCode: 0, modifierFlags: 0, isFn: true)
    private let premium = CurrentValueSubject<Bool, Never>(true)
    private var hotkeys: HotkeyService!
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var time = Date(timeIntervalSince1970: 1_000_000)
    private var launchDate: Date?
    private var knownKeys: Set<String> = []
    private var startedKeys: [String] = []
    private var announcedKeys: [String?] = []
    private var checks = 0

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
            system: .init(
                startApp: { [unowned self] in startedKeys.append($0.id) },
                announceKeyInUse: { [unowned self] in announcedKeys.append($0?.id) },
                knowsService: { [unowned self] in
                    checks += 1
                    return knownKeys.contains($0.id)
                },
                frontmostAppLaunchDate: { [unowned self] in launchDate },
                now: { [unowned self] in time },
                sleep: { [unowned self] duration in
                    time += TimeInterval(duration.components.seconds) + 0.5
                    try await Task.sleep(for: .milliseconds(1))
                }
            )
        )
    }

    private func serviceHotkey(with hotkey: UnifiedHotkey) -> UnifiedHotkey? {
        hotkeys.setHotkeyForTesting(hotkey, for: .hybrid)
        hotkeys.updateServiceHotkeyForTesting()
        return hotkeys.serviceHotkey
    }

    private func wait(until condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<1000 where !condition() {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(condition(), line: line)
    }

    func testTheAppGetsTheKeyOnlyWhenItStartedAfterMacOSHadTheKey() async throws {
        let shortcut = makeShortcut()
        launchDate = time
        XCTAssertNil(serviceHotkey(with: f13))
        XCTAssertEqual(shortcut.status(for: [f13]), .preparing(f13))
        XCTAssertFalse(shortcut.frontmostAppNeedsRestart)
        try await wait { self.checks > 2 }
        XCTAssertEqual(startedKeys, ["F13"])

        knownKeys = ["F13"]
        try await wait { shortcut.status(for: [self.f13]) == .complete }
        XCTAssertNil(serviceHotkey(with: f13))
        XCTAssertTrue(shortcut.frontmostAppNeedsRestart)

        launchDate = time + 1
        XCTAssertEqual(serviceHotkey(with: f13), f13)
        XCTAssertFalse(shortcut.frontmostAppNeedsRestart)

        // macOS keeps the key, so it works at once after a restart of TypeWhisper.
        let restarted = makeShortcut()
        XCTAssertEqual(restarted.status(for: [f13]), .complete)
        XCTAssertEqual(serviceHotkey(with: f13), f13)
    }

    func testOnlyTheAppOfTheChosenKeyRuns() async throws {
        let shortcut = makeShortcut()
        knownKeys = ["F13", "F14"]
        _ = serviceHotkey(with: f13)
        try await wait { shortcut.status(for: [self.f13]) == .complete }
        _ = serviceHotkey(with: f14)
        XCTAssertEqual(shortcut.keyInUse?.id, "F14")
        try await wait { shortcut.status(for: [self.f14]) == .complete }
        XCTAssertEqual(startedKeys, ["F13", "F14"])
        XCTAssertEqual(shortcut.replacedKey?.id, "F13")

        _ = serviceHotkey(with: fn)
        XCTAssertEqual(announcedKeys, ["F13", "F14", nil])
        XCTAssertNil(shortcut.keyInUse)
        try await wait { shortcut.replacedKey?.id == "F14" }
        _ = serviceHotkey(with: f14)
        try await wait { shortcut.replacedKey == nil }
    }

    func testAKeyThatMacOSDoesNotLearnStaysWithTypeWhisper() async throws {
        let shortcut = makeShortcut()
        launchDate = .distantFuture
        _ = serviceHotkey(with: f13)
        let start = time
        try await wait { self.time.timeIntervalSince(start) > 120 }
        XCTAssertEqual(shortcut.status(for: [f13]), .preparing(f13))
        XCTAssertNil(serviceHotkey(with: f13))

        knownKeys = ["F13"]
        try await wait { shortcut.status(for: [self.f13]) == .complete }
        XCTAssertEqual(serviceHotkey(with: f13), f13)
    }

    func testAKeyThatMacOSForgotGoesBackToTypeWhisper() async throws {
        defaults.set(["F13": time], forKey: DirectInsertionShortcut.registrationsDefaultsKey)
        launchDate = .distantFuture
        let shortcut = makeShortcut()
        XCTAssertEqual(serviceHotkey(with: f13), f13)
        try await wait { shortcut.status(for: [self.f13]) == .preparing(self.f13) }
        XCTAssertNil(serviceHotkey(with: f13))
    }

    func testADictationDuringTheCheckDoesNotMakeAKeyNew() async throws {
        defaults.set(["F13": time], forKey: DirectInsertionShortcut.registrationsDefaultsKey)
        launchDate = time + 1
        knownKeys = ["F13"]
        XCTAssertTrue(hotkeys.serviceShortcutPressed())
        let shortcut = makeShortcut()
        XCTAssertEqual(serviceHotkey(with: f13), f13)
        let start = time
        try await wait { self.time.timeIntervalSince(start) > 60 }
        XCTAssertEqual(shortcut.status(for: [f13]), .complete)
        XCTAssertEqual(checks, 0)

        XCTAssertFalse(hotkeys.serviceShortcutPressed())
        try await wait { self.checks > 0 }
        XCTAssertFalse(shortcut.frontmostAppNeedsRestart)
        XCTAssertEqual(serviceHotkey(with: f13), f13)
    }

    func testAKeyThatWasReplacedAtOnceIsNeverStarted() async throws {
        let shortcut = makeShortcut()
        _ = serviceHotkey(with: f13)
        _ = serviceHotkey(with: f14)
        try await wait { !self.startedKeys.isEmpty }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(startedKeys, ["F14"])
        XCTAssertNil(shortcut.replacedKey)
    }

    func testAReplacedKeyThatStillRecordsIsNotNamed() async throws {
        let shortcut = makeShortcut()
        _ = serviceHotkey(with: f13)
        try await wait { self.startedKeys == ["F13"] }
        _ = serviceHotkey(with: f14)
        try await wait { shortcut.replacedKey?.id == "F13" }
        XCTAssertEqual(shortcut.replacedKey(for: [f14])?.id, "F13")
        XCTAssertNil(shortcut.replacedKey(for: [f14, f13]))
    }

    func testWithoutPremiumNoAppIsStarted() async throws {
        premium.send(false)
        launchDate = .distantFuture
        let shortcut = makeShortcut()
        XCTAssertNil(serviceHotkey(with: f13))
        for hotkey in [f13, fn] {
            XCTAssertEqual(shortcut.status(for: [hotkey]), .complete)
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(startedKeys, [])

        premium.send(true)
        knownKeys = ["F13"]
        try await wait { shortcut.status(for: [self.f13]) == .complete }
        XCTAssertEqual(startedKeys, ["F13"])
    }

    /// The shortcut of an earlier version keeps recording, whatever it is.
    func testAnotherShortcutIsNamedAndStaysWithTypeWhisper() {
        launchDate = .distantFuture
        let shortcut = makeShortcut()
        XCTAssertNil(serviceHotkey(with: fn))
        XCTAssertEqual(shortcut.status(for: [fn]), .unsupported(fn))
        XCTAssertEqual(shortcut.status(for: [fn, f13]), .preparing(f13))
        XCTAssertEqual(shortcut.status(for: []), .complete)
        XCTAssertEqual(startedKeys, [])
    }

    // MARK: - Keys

    func testShortcutsMatchTheirKeys() {
        XCTAssertEqual(InsertionKey.matching(f13)?.id, "F13")
        XCTAssertEqual(InsertionKey.matching(SetupWizardDefaultHotkey.directInsertionHotkey)?.id, "Shift-Command-Space")
        // Recorded by an earlier version.
        let f13WithFn = UnifiedHotkey(keyCode: 0x69, modifierFlags: NSEvent.ModifierFlags.function.rawValue, isFn: false)
        XCTAssertEqual(InsertionKey.matching(f13WithFn)?.id, "F13")

        for other in [
            fn,
            // Chrome does not pass it on, and Electron apps also insert a space.
            SetupWizardDefaultHotkey.optionSpaceHotkey,
            UnifiedHotkey(mouseButton: 3),
            UnifiedHotkey(keyCode: 0x69, modifierFlags: 0, isFn: false, isDoubleTap: true),
            UnifiedHotkey(keyCode: 0x69, modifierFlags: NSEvent.ModifierFlags.shift.rawValue, isFn: false),
            UnifiedHotkey(keyCode: 0x31, modifierFlags: 0, isFn: false),
        ] {
            XCTAssertNil(InsertionKey.matching(other))
        }
        for key in InsertionKey.all {
            XCTAssertEqual(InsertionKey.matching(key.hotkey), key)
            if key.hotkey.kind == .bareKey {
                XCTAssertEqual(HotkeyService.displayName(for: key.hotkey), key.id)
            }
        }
    }

    /// macOS and TypeWhisper only find the service of a key through these values.
    func testEachKeyBringsItsApp() throws {
        XCTAssertEqual(InsertionKey.all.count, 21)
        let main = Bundle.main
        XCTAssertFalse(
            (main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]] ?? [])
                .contains { $0["NSMessage"] as? String == "dictate" }
        )
        var identifiers: Set<String> = []
        for key in InsertionKey.all {
            let app = try XCTUnwrap(Bundle(url: key.appURL), key.id)
            let services = try XCTUnwrap(app.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]])
            XCTAssertEqual(services.count, 1)
            let service = try XCTUnwrap(services.first)
            XCTAssertEqual((service["NSMenuItem"] as? [String: String])?["default"], key.serviceName)
            XCTAssertEqual(service["NSPortName"] as? String, app.executableURL?.lastPathComponent)
            XCTAssertEqual(service["NSTimeout"] as? String, "120000")
            XCTAssertNil(service["NSSendTypes"])
            XCTAssertEqual(app.object(forInfoDictionaryKey: "TypeWhisperInsertionKey") as? String, key.id)
            XCTAssertEqual(
                app.object(forInfoDictionaryKey: "TypeWhisperAppGroup") as? String,
                main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String
            )
            for version in ["CFBundleVersion", "CFBundleShortVersionString"] {
                XCTAssertEqual(
                    app.object(forInfoDictionaryKey: version) as? String,
                    main.object(forInfoDictionaryKey: version) as? String
                )
            }
            XCTAssertEqual(app.object(forInfoDictionaryKey: "LSUIElement") as? Bool, true)
            identifiers.insert(try XCTUnwrap(app.bundleIdentifier))
        }
        XCTAssertEqual(identifiers.count, InsertionKey.all.count)
    }

    /// The user may choose another key while a dictation is transcribed.
    func testTheAppOfAReplacedKeyAnswersItsOpenRequestFirst() {
        var lifetime = InsertionKeyLifetime(key: "F13")
        lifetime.keyInUseChanged(to: "F13")
        XCTAssertFalse(lifetime.shouldQuit)

        lifetime.requestStarted()
        lifetime.keyInUseChanged(to: "F14")
        XCTAssertFalse(lifetime.shouldQuit)
        lifetime.requestAnswered()
        XCTAssertTrue(lifetime.shouldQuit)

        lifetime.keyInUseChanged(to: "F13")
        XCTAssertFalse(lifetime.shouldQuit)
        lifetime.keyInUseChanged(to: nil)
        XCTAssertTrue(lifetime.shouldQuit)
    }

    /// Otherwise the request of the first press after the launch would count as a second press.
    func testPressesAreObservedBeforeTheFirstRequest() {
        DirectInsertionShortcut.observePresses()
        XCTAssertNotNil(ServiceContainer.shared.hotkeyService.onServiceHotkeyPress)
    }

    func testTheAnswerKeepsAllFormats() throws {
        let source = NSPasteboard.withUniqueName()
        let target = NSPasteboard.withUniqueName()
        defer {
            source.releaseGlobally()
            target.releaseGlobally()
        }
        source.clearContents()
        XCTAssertNil(InsertionKeyMessage.encode(source))
        source.setString("Hello", forType: .string)
        source.setData(Data("<b>Hello</b>".utf8), forType: .html)

        target.clearContents()
        target.writeObjects(InsertionKeyMessage.decode(try XCTUnwrap(InsertionKeyMessage.encode(source))))
        XCTAssertEqual(target.string(forType: .string), "Hello")
        XCTAssertEqual(target.data(forType: .html), Data("<b>Hello</b>".utf8))
    }
}
