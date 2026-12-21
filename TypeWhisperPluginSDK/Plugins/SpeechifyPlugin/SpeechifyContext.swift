import AppKit
import ApplicationServices
import Foundation

/// What a dictation tells Speechify about the field it goes into, so Homer can
/// match capitalization and format: the app, the kind of field and the text
/// around the cursor.
struct SpeechifyCursorContext: Sendable, Equatable {
    var appName: String?
    /// `email`, `chat`, `search`, `code` or `document`; nil when unknown.
    var fieldType: String?
    var beforeCursor: String?
    var afterCursor: String?
}

/// What `input.context` tells Speechify about a dictation.
struct SpeechifyDictationContext: Sendable, Equatable {
    /// `dictionary` takes up to 200 terms; more end the dictation.
    static let maximumTermCount = 200
    /// `before_cursor` and `after_cursor` take up to 2,000 characters each.
    static let maximumCursorTextLength = 2_000
    /// `app_name` takes up to 200 characters.
    static let maximumAppNameLength = 200

    /// Dictionary terms, spelled as they should appear.
    var terms: [String] = []
    /// The field the dictation goes into; nil unless the user allowed it.
    var cursor: SpeechifyCursorContext?

    /// The `context` object, or nil when there is nothing to send.
    var json: [String: Any]? {
        var context: [String: Any] = [:]
        let terms = Array(terms.prefix(Self.maximumTermCount))
        if !terms.isEmpty {
            context["dictionary"] = terms
        }
        if let cursor {
            if let appName = cursor.appName?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
                context["app_name"] = String(appName.prefix(Self.maximumAppNameLength))
            }
            if let fieldType = cursor.fieldType {
                context["field_type"] = fieldType
            }
            if let before = cursor.beforeCursor, !before.isEmpty {
                context["before_cursor"] = before
            }
            if let after = cursor.afterCursor, !after.isEmpty {
                context["after_cursor"] = after
            }
        }
        return context.isEmpty ? nil : context
    }
}

#if !APPSTORE
/// Reads the cursor context of the focused field through the Accessibility API.
/// Called only for dictations that TypeWhisper allows it for, when the setting is
/// on. Password fields are never read.
enum SpeechifyContextReader {
    /// Each Accessibility request gives up after this long, so an app that does
    /// not answer cannot hold up the dictation.
    static let messagingTimeout: Float = 0.25
    /// A field with more text than this is read only around the cursor.
    static let maximumFullValueLength = 200_000

    static func read() -> SpeechifyCursorContext {
        guard AXIsProcessTrusted(), let element = focusedElement() else {
            let frontmost = NSWorkspace.shared.frontmostApplication
            return SpeechifyCursorContext(
                appName: frontmost?.localizedName,
                fieldType: fieldType(bundleId: frontmost?.bundleIdentifier, role: nil, subrole: nil)
            )
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              pid != ProcessInfo.processInfo.processIdentifier else {
            return SpeechifyCursorContext()
        }
        let app = NSRunningApplication(processIdentifier: pid)
        let role = stringAttribute(kAXRoleAttribute, of: element)
        var subroleValue: AnyObject?
        let subroleRead = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleValue)
        let subrole = subroleRead == .success ? subroleValue as? String : nil
        var context = SpeechifyCursorContext(
            appName: app?.localizedName,
            fieldType: fieldType(bundleId: app?.bundleIdentifier, role: role, subrole: subrole)
        )
        guard mayReadText(subroleRead: subroleRead, subrole: subrole, role: role),
              let selection = selectedRange(of: element) else {
            return context
        }
        let surrounding = surroundingText(of: element, selection: selection)
        context.beforeCursor = surrounding.before
        context.afterCursor = surrounding.after
        return context
    }

    /// Whether the field's text may be read: not in a password field, and not
    /// when the app did not say whether it is one (for example when it did not
    /// answer in time, or answered with something other than text). Password
    /// fields, native and in browsers, report the secure text field subrole. A
    /// field without a subrole is read only when it is a text area, which no
    /// password field is, since a home-made password field may have no subrole.
    static func mayReadText(subroleRead: AXError, subrole: String?, role: String?) -> Bool {
        switch subroleRead {
        case .success:
            guard let subrole else { return false }
            return subrole != kAXSecureTextFieldSubrole as String
        case .noValue, .attributeUnsupported:
            return role == kAXTextAreaRole as String
        default:
            return false
        }
    }

    // MARK: Field Type

    private static let emailApps: Set<String> = [
        "com.apple.mail", "com.microsoft.Outlook", "com.readdle.smartemail-Mac", "com.mimestream.Mimestream",
        "it.bloop.airmail2", "com.superhuman.electron", "org.mozilla.thunderbird", "com.freron.MailMate",
        "com.canarymail.mac",
    ]
    private static let chatApps: Set<String> = [
        "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "ru.keepcoder.Telegram",
        "org.telegram.desktop", "net.whatsapp.WhatsApp", "desktop.WhatsApp", "com.microsoft.teams2",
        "com.microsoft.teams", "org.whispersystems.signal-desktop", "im.riot.app", "com.facebook.archon",
        "us.zoom.xos",
    ]
    private static let codeApps: Set<String> = [
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",
        "dev.zed.Zed", "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "com.panic.Nova", "com.sublimetext.4", "com.exafunction.windsurf",
    ]
    private static let documentApps: Set<String> = [
        "com.apple.iWork.Pages", "com.microsoft.Word", "com.apple.TextEdit", "com.apple.Notes", "md.obsidian",
        "net.shinyfrog.bear", "notion.id", "com.ulyssesapp.mac", "pro.writer.mac", "com.literatureandlatte.scrivener3",
        "com.google.drivefs",
    ]

    /// The field type Speechify takes for the app and the focused element.
    static func fieldType(bundleId: String?, role: String?, subrole: String?) -> String? {
        if subrole == kAXSearchFieldSubrole as String {
            return "search"
        }
        guard let bundleId else { return nil }
        if emailApps.contains(bundleId) { return "email" }
        if chatApps.contains(bundleId) { return "chat" }
        if codeApps.contains(bundleId) || bundleId.hasPrefix("com.jetbrains.") { return "code" }
        if documentApps.contains(bundleId) { return "document" }
        return nil
    }

    // MARK: Text Around the Cursor

    /// Up to 2,000 UTF-16 code units before and after the selection, cut at whole
    /// characters. A selection itself is left out, because dictation replaces it.
    static func surroundingText(in value: String, selection: NSRange, limit: Int = SpeechifyDictationContext.maximumCursorTextLength) -> (before: String?, after: String?) {
        let text = value as NSString
        let location = min(max(selection.location, 0), text.length)
        let end = min(location + max(selection.length, 0), text.length)

        var before: String?
        if location > 0 {
            var range = NSRange(location: max(0, location - limit), length: location - max(0, location - limit))
            range = trimmedToComposedCharacters(range, in: text)
            before = range.length > 0 ? text.substring(with: range) : nil
        }
        var after: String?
        if end < text.length {
            var range = NSRange(location: end, length: min(limit, text.length - end))
            range = trimmedToComposedCharacters(range, in: text)
            after = range.length > 0 ? text.substring(with: range) : nil
        }
        return (before, after)
    }

    /// `range` without a character that it cuts in half at either end.
    private static func trimmedToComposedCharacters(_ range: NSRange, in text: NSString) -> NSRange {
        guard range.length > 0 else { return range }
        var start = range.location
        var end = NSMaxRange(range)
        if start > 0, start < text.length {
            let composed = text.rangeOfComposedCharacterSequence(at: start)
            if composed.location < start { start = NSMaxRange(composed) }
        }
        if end > 0, end < text.length {
            let composed = text.rangeOfComposedCharacterSequence(at: end - 1)
            if NSMaxRange(composed) > end { end = composed.location }
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func surroundingText(of element: AXUIElement, selection: NSRange) -> (before: String?, after: String?) {
        let limit = SpeechifyDictationContext.maximumCursorTextLength
        // A window of text around the cursor, so a long document is not read whole.
        if let count = intAttribute(kAXNumberOfCharactersAttribute, of: element) {
            let windowStart = max(0, selection.location - limit - 2)
            let windowEnd = min(count, selection.location + max(selection.length, 0) + limit + 2)
            if windowEnd > windowStart,
               let window = string(for: NSRange(location: windowStart, length: windowEnd - windowStart), of: element) {
                let local = NSRange(location: selection.location - windowStart, length: selection.length)
                return surroundingText(in: window, selection: local, limit: limit)
            }
        }
        guard let value = stringAttribute(kAXValueAttribute, of: element),
              (value as NSString).length <= maximumFullValueLength else {
            return (nil, nil)
        }
        return surroundingText(in: value, selection: selection, limit: limit)
    }

    // MARK: Accessibility

    private static func focusedElement() -> AXUIElement? {
        // The system-wide element keeps its timeout: a timeout set there applies to
        // every Accessibility request of TypeWhisper. The focused app gets its own.
        let systemWide = AXUIElementCreateSystemWide()
        var application: AnyObject?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &application) == .success,
              let application, CFGetTypeID(application) == AXUIElementGetTypeID() else {
            return nil
        }
        let app = application as! AXUIElement
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return nil
        }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return element
    }

    private static func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func intAttribute(_ attribute: String, of element: AXUIElement) -> Int? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.intValue
    }

    private static func selectedRange(of element: AXUIElement) -> NSRange? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private static func string(for range: NSRange, of element: AXUIElement) -> String? {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeValue,
            &value
        ) == .success else {
            return nil
        }
        return value as? String
    }
}
#endif
