import AppKit

/// The app of one insertion key. macOS reads the shortcut of a service from Info.plist, so
/// TypeWhisper brings one of these apps per key and starts only the one the user chose. It has
/// no interface, passes requests of the frontmost app on to TypeWhisper and quits with it.
@MainActor
final class InsertionKeyApp: NSObject, NSApplicationDelegate {
    private let appBundleID = InsertionKeyApp.info("TypeWhisperAppBundleIdentifier")
    private let appGroup = InsertionKeyApp.info("TypeWhisperAppGroup")
    private let key = InsertionKeyApp.info("TypeWhisperInsertionKey")
    private var observers: [NSObjectProtocol] = []

    private static func info(_ name: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: name) as? String ?? ""
    }

    func applicationWillFinishLaunching(_: Notification) {
        // NSPortName in Info.plist.
        NSRegisterServicesProvider(self, InsertionKeyApp.info("CFBundleExecutable"))
    }

    func applicationDidFinishLaunching(_: Notification) {
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Also after a crash of TypeWhisper.
            MainActor.assumeIsolated { self?.quitWithoutTypeWhisper() }
        })
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: InsertionKeyMessage.keyInUseNotification(appGroup: appGroup), object: nil, queue: .main
        ) { [weak self] notification in
            let keyInUse = notification.object as? String
            MainActor.assumeIsolated {
                guard let self, self.key != keyInUse else { return }
                exit(0)
            }
        })
        // macOS starts this app for its key while TypeWhisper is closed. The request arrives
        // right after the launch and gets an empty answer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated { self?.quitWithoutTypeWhisper() }
        }
    }

    private func quitWithoutTypeWhisper() {
        let isRunning = NSRunningApplication.runningApplications(withBundleIdentifier: appBundleID)
            .contains { !$0.isTerminated }
        if !isRunning { exit(0) }
    }

    /// The frontmost app waits until this returns. An empty pasteboard leaves its text alone.
    @objc(dictate:userData:error:)
    func dictate(
        _ pasteboard: NSPasteboard,
        userData _: String?,
        error _: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        let isCheck = pasteboard.types?.contains(InsertionKeyMessage.checkType) == true
        pasteboard.clearContents()
        if isCheck {
            pasteboard.setString(key, forType: .string)
            return
        }
        guard let port = CFMessagePortCreateRemote(nil, InsertionKeyMessage.portName(appGroup: appGroup)) else { return }
        var answer: Unmanaged<CFData>?
        // The run loop goes on in the default mode, so this app still quits with TypeWhisper.
        let status = CFMessagePortSendRequest(
            port,
            InsertionKeyMessage.dictate,
            Data(key.utf8) as CFData,
            2,
            // Longer than DictationTextService takes, shorter than NSTimeout.
            115,
            CFRunLoopMode.defaultMode.rawValue,
            &answer
        )
        guard status == kCFMessagePortSuccess, let data = answer?.takeRetainedValue() as Data? else { return }
        let items = InsertionKeyMessage.decode(data)
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }
}

MainActor.assumeIsolated {
    let delegate = InsertionKeyApp()
    NSApplication.shared.delegate = delegate
    withExtendedLifetime(delegate) { NSApplication.shared.run() }
}
