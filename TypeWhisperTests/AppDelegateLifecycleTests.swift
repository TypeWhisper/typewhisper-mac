import AppKit
import XCTest
@testable import TypeWhisper

@MainActor
final class AppDelegateLifecycleTests: XCTestCase {
    /// #1721: on macOS 15, SwiftUI quit the menu bar app when the last window was closed.
    func testClosingTheLastWindowKeepsTheMenuBarAppRunning() {
        let delegate: NSApplicationDelegate = AppDelegate()

        XCTAssertEqual(
            delegate.applicationShouldTerminateAfterLastWindowClosed?(NSApplication.shared),
            false
        )
    }

    /// With the cache, macOS keeps large blocks a dictation has freed with the idle app.
    func testInfoPlistTurnsOffTheCacheOfFreedLargeBlocks() throws {
        let environment = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String])

        XCTAssertEqual(environment, ["MallocLargeCache": "0"])
    }

    /// "Update All and Restart" and the language restart bring Settings back on the same page.
    /// The views of a closed window kept following every change and made each dictation more expensive.
    func testViewsOfAClosedWindowGoAwayUntilItOpensAgain() async throws {
        let content = ClosedWindowContent(delay: .milliseconds(20))

        content.windowClosed(unless: { true })
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(content.isShown, "Unsaved input must stay")

        content.windowClosed(unless: { false })
        content.windowOpened()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(content.isShown, "The window was opened again before the delay ended")

        content.windowClosed(unless: { false })
        for _ in 0..<100 where content.isShown {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(content.isShown)

        content.windowOpened()
        XCTAssertTrue(content.isShown)
    }

    func testRelaunchSettingsPageIsReadOnceByTheNextLaunch() throws {
        let suiteName = "RelaunchSettingsPageTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let restart = Date()

        for page in RelaunchSettingsPage.allCases {
            page.store(in: defaults, now: restart)
            XCTAssertEqual(RelaunchSettingsPage.consume(from: defaults, now: restart.addingTimeInterval(2)), page)
            XCTAssertNil(RelaunchSettingsPage.consume(from: defaults, now: restart.addingTimeInterval(3)))
        }

        RelaunchSettingsPage.integrations.store(in: defaults, now: restart)
        XCTAssertNil(RelaunchSettingsPage.consume(
            from: defaults,
            now: restart.addingTimeInterval(RelaunchSettingsPage.maximumAge + 1)
        ))
        XCTAssertNil(defaults.object(forKey: UserDefaultsKeys.relaunchSettingsPage))
    }

    /// Restart Now after a plugin update asks first only while the restart would stop work.
    func testRestartAsksFirstOnlyWhileWorkRuns() {
        XCTAssertFalse(RestartInterruption().stopsRunningWork)
        XCTAssertFalse(RestartInterruption(dictationState: .error("Microphone unavailable")).stopsRunningWork)

        let running = [
            RestartInterruption(dictationState: .recording),
            RestartInterruption(dictationState: .promptSelection("Text")),
            RestartInterruption(recorderState: .finalizing),
            RestartInterruption(recorderIsTranscribing: true),
            RestartInterruption(otherTranscriptionIsRunning: true),
            RestartInterruption(pluginInstallIsRunning: true),
        ]
        for interruption in running {
            XCTAssertTrue(interruption.stopsRunningWork, "\(interruption)")
        }
    }
}
