import AppKit

/// The app of one insertion key. macOS reads the shortcut of a service from Info.plist, so
/// TypeWhisper brings one of these apps per key and starts only the one the user chose. It has
/// no interface, passes requests of the frontmost app on to TypeWhisper and quits with it.
@MainActor
final class InsertionKeyApp: NSObject, NSApplicationDelegate {
    private let appGroup = InsertionKeyApp.info("TypeWhisperAppGroup")
    private let key = InsertionKeyApp.info("TypeWhisperInsertionKey")
    private var keyInUseObserver: NSObjectProtocol?
    private var port: CFMessagePort?
    private lazy var lifetime = InsertionKeyLifetime(key: key)

    private static func info(_ name: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: name) as? String ?? ""
    }

    func applicationWillFinishLaunching(_: Notification) {
        // NSPortName in Info.plist.
        NSRegisterServicesProvider(self, InsertionKeyApp.info("CFBundleExecutable"))
    }

    func applicationDidFinishLaunching(_: Notification) {
        keyInUseObserver = DistributedNotificationCenter.default().addObserver(
            forName: InsertionKeyMessage.keyInUseNotification(appGroup: appGroup), object: nil, queue: .main
        ) { [weak self] notification in
            let keyInUse = notification.object as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lifetime.keyInUseChanged(to: keyInUse)
                if self.lifetime.shouldQuit { exit(0) }
            }
        }
        guard typeWhisper == nil else { return }
        // macOS starts this app for its key while TypeWhisper is closed. The request arrives
        // right after the launch and gets an empty answer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated {
                if self?.typeWhisper == nil { exit(0) }
            }
        }
    }

    /// The port of the running TypeWhisper. It becomes invalid when TypeWhisper quits or crashes,
    /// and this app quits too. NSWorkspace does not report the end of an app as long as an app it
    /// has started runs.
    private var typeWhisper: CFMessagePort? {
        if let port { return port }
        guard let port = CFMessagePortCreateRemote(nil, InsertionKeyMessage.portName(appGroup: appGroup)) else {
            return nil
        }
        self.port = port
        CFMessagePortSetInvalidationCallBack(port) { _, _ in
            // Leaves time for the empty answer to an open request.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(0) }
        }
        return port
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
        guard let typeWhisper else { return }
        lifetime.requestStarted()
        defer {
            lifetime.requestAnswered()
            // Leaves time for the answer to reach the frontmost app.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                MainActor.assumeIsolated {
                    if self?.lifetime.shouldQuit == true { exit(0) }
                }
            }
        }
        var answer: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(
            typeWhisper,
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
