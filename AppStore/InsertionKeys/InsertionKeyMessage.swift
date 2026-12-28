import AppKit

/// What the app of an insertion key and TypeWhisper send each other. Compiled into both.
///
/// macOS allows a `CFMessagePort` between two sandboxed apps when its name starts with an app
/// group both belong to.
enum InsertionKeyMessage {
    /// The frontmost app asks for text. Data: the key's ID. Answer: `encode(_:)`, or no data.
    static let dictate: Int32 = 1

    /// TypeWhisper's check whether macOS knows the service, answered without asking TypeWhisper.
    static let checkType = NSPasteboard.PasteboardType("com.typewhisper.insertion-key-check")

    static func portName(appGroup: String) -> CFString {
        "\(appGroup).insertion-key" as CFString
    }

    /// Posted by TypeWhisper with the ID of the key in use as its object. All others quit.
    static func keyInUseNotification(appGroup: String) -> Notification.Name {
        Notification.Name("\(appGroup).insertion-key-in-use")
    }

    static func encode(_ pasteboard: NSPasteboard) -> Data? {
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.reduce(into: [String: Data]()) { $0[$1.rawValue] = item.data(forType: $1) }
        }.filter { !$0.isEmpty }
        guard !items.isEmpty else { return nil }
        return try? PropertyListEncoder().encode(items)
    }

    static func decode(_ data: Data) -> [NSPasteboardItem] {
        let items = (try? PropertyListDecoder().decode([[String: Data]].self, from: data)) ?? []
        return items.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types {
                item.setData(data, forType: NSPasteboard.PasteboardType(type))
            }
            return item
        }
    }
}

/// When the app of a key has to quit because the user chose another key. A request that is still
/// open brings the text of its dictation first.
struct InsertionKeyLifetime {
    let key: String
    private var isReplaced = false
    private var isAnswering = false

    init(key: String) {
        self.key = key
    }

    var shouldQuit: Bool { isReplaced && !isAnswering }

    mutating func keyInUseChanged(to keyInUse: String?) {
        isReplaced = key != keyInUse
    }

    mutating func requestStarted() { isAnswering = true }
    mutating func requestAnswered() { isAnswering = false }
}
