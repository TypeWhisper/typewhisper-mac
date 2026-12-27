#if APPSTORE
import AppKit

/// A dictation shortcut that can insert text directly. The app brings one small app per key in
/// Contents/Library/InsertionKeys, because macOS reads the shortcut of a service from the
/// Info.plist of its app. The list is AppStore/InsertionKeys/InsertionKeys.json.
struct InsertionKey: Decodable, Equatable, Identifiable {
    let id: String
    let keyCode: UInt16
    let modifiers: [String]
    /// False for keys that macOS or an external display may use itself. They still work when
    /// the user can record them.
    let offered: Bool

    static let all: [InsertionKey] = {
        guard let url = Bundle.main.url(forResource: "InsertionKeys", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([InsertionKey].self, from: data)) ?? []
    }()

    @MainActor static func matching(_ hotkey: UnifiedHotkey) -> InsertionKey? {
        guard !hotkey.isDoubleTap else { return nil }
        switch hotkey.kind {
        case .bareKey, .keyWithModifiers: break
        case .fn, .modifierOnly, .modifierCombo, .mouseButton: return nil
        }
        // Earlier versions recorded function keys with the Fn flag that macOS sets on them.
        let ignored: NSEvent.ModifierFlags = HotkeyRecorderView.functionKeyCodes.contains(hotkey.keyCode)
            ? .function : []
        let flags = NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags).subtracting(ignored)
        return all.first { $0.keyCode == hotkey.keyCode && $0.modifierFlags == flags }
    }

    var hotkey: UnifiedHotkey {
        UnifiedHotkey(keyCode: keyCode, modifierFlags: modifierFlags.rawValue, isFn: false)
    }

    private var modifierFlags: NSEvent.ModifierFlags {
        modifiers.reduce(into: []) { flags, name in
            switch name {
            case "command": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "option": flags.insert(.option)
            case "control": flags.insert(.control)
            default: assertionFailure("Unknown modifier \(name)")
            }
        }
    }

    private static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "TypeWhisper"

    /// `NSMenuItem` in the Info.plist of the key's app.
    var serviceName: String { "Dictate with \(Self.appName) (\(id))" }

    var appURL: URL {
        Bundle.main.bundleURL.appendingPathComponent(
            "Contents/Library/InsertionKeys/\(Self.appName) \(id).app", isDirectory: true
        )
    }
}

/// Receives the requests that the app of the insertion key passes on.
@MainActor
enum InsertionKeyRequests {
    private static var port: CFMessagePort?
    private static var answer: ((String, NSPasteboard) -> Void)?

    /// `answer` gets the key's ID and the pasteboard for the text.
    static func receive(appGroup: String, answer: @escaping (String, NSPasteboard) -> Void) {
        guard port == nil else { return }
        self.answer = answer
        let callback: CFMessagePortCallBack = { _, message, data, _ in
            guard message == InsertionKeyMessage.dictate, let data = data as Data? else { return nil }
            // The source is on the main run loop.
            let reply = MainActor.assumeIsolated { InsertionKeyRequests.reply(to: String(decoding: data, as: UTF8.self)) }
            return reply.map { Unmanaged.passRetained($0 as CFData) }
        }
        port = CFMessagePortCreateLocal(nil, InsertionKeyMessage.portName(appGroup: appGroup), callback, nil, nil)
        guard let port, let source = CFMessagePortCreateRunLoopSource(nil, port, 0) else { return }
        // Also while a modal dialog is open, or the frontmost app would wait until it closes.
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private static func reply(to key: String) -> Data? {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        answer?(key, pasteboard)
        return InsertionKeyMessage.encode(pasteboard)
    }
}
#endif
