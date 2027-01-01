import Foundation

/// Services whose join links TypeWhisper opens. Separate from `MeetingProvider`, which
/// lists the calls Meeting Automation can detect: a link can be opened without that.
enum MeetingJoinService: String, Sendable, CaseIterable {
    case zoom
    case teams
    case googleMeet
    case webex
    case faceTime
    case konturTalk
    case goTo
    case ringCentral
    case whereby
    case jitsi
    case slack

    var displayName: String {
        switch self {
        case .zoom: "Zoom"
        case .teams: "Microsoft Teams"
        case .googleMeet: "Google Meet"
        case .webex: "Webex"
        case .faceTime: "FaceTime"
        case .konturTalk: "Kontur Talk"
        case .goTo: "GoTo Meeting"
        case .ringCentral: "RingCentral"
        case .whereby: "Whereby"
        case .jitsi: "Jitsi Meet"
        case .slack: "Slack"
        }
    }
}

/// A link that opens a call. Only `MeetingJoinLinkParser` makes one, so everything that
/// opens `url` opens an https address of a known service.
struct MeetingJoinLink: Equatable, Sendable, CalendarDataRedacting {
    let service: MeetingJoinService
    /// Carries what the call needs, such as its passcode.
    let url: URL
    /// Tells two calls apart, without passcode and tracking data.
    let identity: String

    fileprivate init(service: MeetingJoinService, url: URL, identity: String) {
        self.service = service
        self.url = url
        self.identity = identity
    }
}

/// Finds the link that joins a calendar event's call.
///
/// Anyone who can send an invitation writes its text, so a link counts only when its host
/// and path belong to a known service's join page. The address is built again from the
/// checked parts and always uses https. App links (`zoommtg:`, `msteams:`) become the web
/// address of the same call, which hands over to the installed app. `facetime:` links are
/// left out, because opening one calls somebody at once.
struct MeetingJoinLinkParser: Sendable {
    private static let maximumLength = 4_096

    // A host without a scheme counts only when nothing before it makes it part of another
    // address, such as `not-zoom.us/j/1` or `name@zoom.us/j/1`.
    private static let candidateExpression = try? NSRegularExpression(
        pattern: #"(?i)(?:https?://|zoommtg:|msteams:)[^\s<>"']+|(?<![a-z0-9.@/\\_=%&?#:+-])(?:[a-z0-9-]+\.)*(?:zoom\.us|zoomgov\.com|teams\.microsoft\.com|teams\.live\.com|meet\.google\.com|webex\.com)/[^\s<>"']+"#
    )

    /// The event's own link comes before its location, the location before its notes, and
    /// within a text the first link wins: invitations put the call above other links.
    func joinLink(eventURL: URL?, location: String?, notes: String?) -> MeetingJoinLink? {
        // A URL field is taken as it is, because a passcode can end in any character.
        if let eventURL, let link = joinLink(for: eventURL.absoluteString) { return link }
        for text in [eventURL?.absoluteString, location, notes].compactMap({ $0 }) {
            if let link = joinLink(inText: text) { return link }
        }
        return nil
    }

    func joinLink(inText text: String) -> MeetingJoinLink? {
        guard let expression = Self.candidateExpression else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in expression.matches(in: text, range: range) {
            guard let range = Range(match.range, in: text) else { continue }
            var candidate = text[range]
            if standsAlone(range, in: text), let link = joinLink(for: String(candidate)) { return link }
            while let last = candidate.last, ".,;:!?)]}>*".contains(last) { candidate.removeLast() }
            if let link = joinLink(for: String(candidate)) { return link }
        }
        return nil
    }

    /// Alone on its line or in brackets or quotes, the link ends where the writer ended it.
    /// Within a sentence, punctuation after it belongs to the sentence.
    private func standsAlone(_ range: Range<String.Index>, in text: String) -> Bool {
        let line = text.lineRange(for: range)
        let before = text[line.lowerBound..<range.lowerBound].last
        let after = text[range.upperBound..<line.upperBound].first
        switch (before, after) {
        case ("<", ">"), ("\"", "\""), ("'", "'"): return true
        default:
            return text[line].trimmingCharacters(in: .whitespacesAndNewlines) == text[range]
        }
    }

    private func joinLink(for candidate: String, isUnwrapped: Bool = false) -> MeetingJoinLink? {
        // Notes copied from HTML keep `&amp;`.
        var value = candidate
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "&amp;", with: "&")
        // Browsers read a backslash as a slash, Foundation does not.
        guard !value.isEmpty, value.utf8.count <= Self.maximumLength, !value.contains("\\") else { return nil }
        if value.range(of: #"^[a-z][a-z0-9+.-]*:"#, options: [.regularExpression, .caseInsensitive]) == nil {
            value = "https://" + value
        }
        guard let components = URLComponents(string: value),
              components.user == nil, components.password == nil else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "http", "https":
            guard let host = components.host?.lowercased(),
                  components.port == nil || components.port == 443 else {
                return nil
            }
            if !isUnwrapped, let target = wrappedTarget(components, host: host) {
                return joinLink(for: target, isUnwrapped: true)
            }
            return webLink(components, host: host)
        case "zoommtg":
            return zoomAppLink(components)
        case "msteams":
            let host = components.host?.lowercased() ?? ""
            guard host.isEmpty || host == "teams.microsoft.com" else { return nil }
            return webLink(components, host: "teams.microsoft.com")
        default:
            return nil
        }
    }

    // MARK: - Services

    private func webLink(_ components: URLComponents, host: String) -> MeetingJoinLink? {
        var path = components.percentEncodedPath
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        // A browser resolves these, so another page would open than the one checked here.
        guard !path.split(separator: "/").contains(where: { [".", ".."].contains($0.removingPercentEncoding) }) else {
            return nil
        }

        func link(
            _ service: MeetingJoinService,
            identity: String? = nil,
            keepsFragment: Bool = false
        ) -> MeetingJoinLink? {
            var result = URLComponents()
            result.scheme = "https"
            result.host = host
            result.percentEncodedPath = path
            result.percentEncodedQuery = components.percentEncodedQuery
            if keepsFragment { result.percentEncodedFragment = components.percentEncodedFragment }
            guard let url = result.url else { return nil }
            return MeetingJoinLink(
                service: service,
                url: url,
                identity: "\(service.rawValue):\(identity ?? (host + path).lowercased())"
            )
        }
        func matches(_ pattern: String) -> Bool {
            path.range(of: "^(?:\(pattern))$", options: [.regularExpression, .caseInsensitive]) != nil
        }

        if isZoomHost(host) {
            // The same meeting number is the same call on every regional host.
            if matches(#"/[jsw]/[0-9]{9,12}(/[a-z0-9._-]+)?|/wc/join/[0-9]{9,12}|/wc/[0-9]{9,12}/(join|start)"#) {
                let number = path.split(separator: "/").first { $0.allSatisfy(\.isNumber) }
                return link(.zoom, identity: number.map(String.init))
            }
            return matches(#"/my/[a-z0-9._-]+"#) ? link(.zoom) : nil
        }

        switch host {
        case "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft",
             "teams.microsoft.us", "gov.teams.microsoft.us", "dod.teams.microsoft.us":
            return matches(#"/l/meetup-join/19(:|%3a)[a-z0-9%:@._~-]+/[0-9]+|/meet/[0-9]+"#) ? link(.teams) : nil

        case "meet.google.com":
            guard matches(#"/(meet/)?[a-z]{3}-[a-z]{4}-[a-z]{3}|/lookup/[a-z0-9_-]+"#) else { return nil }
            return link(.googleMeet, identity: path.lowercased().replacingOccurrences(of: "/meet/", with: "/"))

        case "facetime.apple.com":
            // The fragment is the invitation; without it the page has no call to join.
            guard matches("/join"), let fragment = components.percentEncodedFragment, !fragment.isEmpty else {
                return nil
            }
            return link(.faceTime, identity: fragment, keepsFragment: true)

        case "global.gotomeeting.com":
            return matches(#"/join/[0-9]{9}"#) ? link(.goTo) : nil
        case "meet.goto.com":
            return matches(#"/[0-9]{9}|/[a-z0-9._-]+/[a-z0-9._-]+"#) ? link(.goTo) : nil
        case "app.goto.com":
            return matches(#"/meeting/[0-9]{9}"#) ? link(.goTo) : nil

        case "v.ringcentral.com":
            return matches(#"/join/[0-9]+"#) ? link(.ringCentral) : nil

        case "meet.jit.si":
            return matches(#"/[a-z0-9._%-]+"#) && !path.lowercased().hasPrefix("/static") ? link(.jitsi) : nil

        case "app.slack.com":
            return matches(#"/huddle/[a-z0-9]+/[a-z0-9]+"#) ? link(.slack) : nil

        default:
            break
        }

        if host.hasSuffix(".webex.com") {
            // Each invitee gets a personal MTID, which is all that tells these calls apart.
            if matches(#"/([a-z0-9._-]+/)+(j|g)\.php"#),
               let ticket = components.queryItems?.first(where: { $0.name.lowercased() == "mtid" })?.value,
               !ticket.isEmpty {
                return link(.webex, identity: "\(host)/\(ticket)")
            }
            return matches(
                #"/(meet|join)/[a-z0-9._-]+|/wbxmjs/joinservice/sites/[a-z0-9._-]+/meeting/[a-z0-9./_-]+|/webappng/sites/[a-z0-9._-]+/(meeting|webinar)/[a-z0-9./_-]+"#
            ) ? link(.webex) : nil
        }
        if isWherebyRoom(host: host, path: path) { return link(.whereby) }
        if host.hasSuffix(".ktalk.ru"), let url = components.url,
           MeetingLinkParser().parse(url: url)?.provider == .konturTalk {
            return link(.konturTalk)
        }
        return nil
    }

    private func isZoomHost(_ host: String) -> Bool {
        isHost(host, in: "zoom.us") || isHost(host, in: "zoomgov.com")
    }

    private func zoomAppLink(_ components: URLComponents) -> MeetingJoinLink? {
        let host = components.host?.lowercased() ?? "zoom.us"
        guard isZoomHost(host) else { return nil }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name.lowercased() == name }?.value
        }
        guard let number = value("confno"),
              number.range(of: #"^[0-9]{9,12}$"#, options: .regularExpression) != nil else {
            return nil
        }
        var web = URLComponents()
        web.path = "/j/\(number)"
        if let passcode = value("pwd"), !passcode.isEmpty {
            web.queryItems = [URLQueryItem(name: "pwd", value: passcode)]
        }
        return webLink(web, host: host)
    }

    /// Exchange and Google replace links in invitations with their own checking address.
    /// Its target has to pass the same rules.
    private func wrappedTarget(_ components: URLComponents, host: String) -> String? {
        let names: Set<String>
        if host.hasSuffix(".safelinks.protection.outlook.com") {
            names = ["url"]
        } else if host == "www.google.com", components.path == "/url" {
            names = ["q", "url"]
        } else {
            return nil
        }
        return components.queryItems?.first { names.contains($0.name.lowercased()) }?.value
    }

    private static let wherebyPages: Set<String> = [
        "information", "user", "pricing", "blog", "about", "contact", "org", "login", "signup",
    ]

    private func isWherebyRoom(host: String, path: String) -> Bool {
        guard host == "whereby.com"
                || host.hasSuffix(".whereby.com") && !["www", "docs", "api", "status"].contains(host.dropLast(12)) else {
            return false
        }
        guard path.range(of: #"^/[a-z0-9_-]+$"#, options: [.regularExpression, .caseInsensitive]) != nil else {
            return false
        }
        return host != "whereby.com" || !Self.wherebyPages.contains(path.dropFirst().lowercased())
    }

    private func isHost(_ host: String, in domain: String) -> Bool {
        host == domain || host.hasSuffix("." + domain)
    }
}
