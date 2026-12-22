import Foundation
import os

typealias APIHandler = @Sendable (HTTPRequest) async -> HTTPResponse

enum APIAuthenticationRequirement: Sendable, Equatable {
    /// For routers built in tests. The app always requires the token.
    case disabled
    /// A missing or empty token rejects every protected request.
    case required(token: String?)
}

/// What the server does with a request once its headers are known.
enum APIRequestAdmission {
    /// Answer right away; the body is not read.
    case respond(HTTPResponse)
    /// Read a body of at most `limit` bytes, then route the request.
    case readBody(limit: Int)
}

final class APIRouter: Sendable {
    /// Body size for requests that carry no verified token, such as the
    /// public status route.
    static let unauthenticatedBodyLimit = 64 * 1024

    private typealias RouteEntry = (method: String, path: String, requiresToken: Bool, handler: APIHandler)

    private let routes = OSAllocatedUnfairLock<[RouteEntry]>(initialState: [])
    private let authenticationProvider: @Sendable () -> APIAuthenticationRequirement
    private let tokenProvider: @Sendable () -> String?

    init(
        authenticationProvider: @escaping @Sendable () -> APIAuthenticationRequirement = { .disabled },
        tokenProvider: @escaping @Sendable () -> String? = { nil }
    ) {
        self.authenticationProvider = authenticationProvider
        self.tokenProvider = tokenProvider
    }

    /// Registers a route. A last path segment in braces, as in
    /// `/v1/workflows/{id}`, matches any single non-empty segment, which the
    /// handler reads with `HTTPRequest.lastPathSegment`. An exact path wins
    /// over a placeholder.
    func register(_ method: String, _ path: String, requiresToken: Bool = false, handler: @escaping APIHandler) {
        routes.withLock { routes in
            routes.append((method: method.uppercased(), path: path, requiresToken: requiresToken, handler: handler))
        }
    }

    func route(_ request: HTTPRequest) async -> HTTPResponse {
        // Only Remote Link may name a paired device; a local client that
        // sends the header is treated like any other local client.
        let request = Self.withoutRemoteDeviceHeader(request)
        switch resolve(method: request.method, path: request.path, headers: request.headers) {
        case .respond(let response):
            return response
        case .handle(let handler, _):
            return await handler(request)
        }
    }

    /// Runs every check that needs only the headers: browser origin, route
    /// and token. The server calls this before it reads the body, so a
    /// request that will be refused cannot make it buffer an upload first.
    func admission(for head: HTTPRequestHead) -> APIRequestAdmission {
        switch resolve(method: head.method, path: head.path, headers: head.headers) {
        case .respond(let response):
            return .respond(response)
        case .handle(_, let bodyLimit):
            guard head.contentLength <= bodyLimit else {
                return .respond(.error(status: 413, message: "Payload too large"))
            }
            return .readBody(limit: bodyLimit)
        }
    }

    private enum Resolution {
        case respond(HTTPResponse)
        case handle(APIHandler, bodyLimit: Int)
    }

    private func resolve(method: String, path: String, headers: [String: String]) -> Resolution {
        if let rejection = Self.browserRequestRejection(
            headers: headers,
            carriesValidToken: carriesValidToken(headers)
        ) {
            return .respond(.error(status: 403, message: rejection))
        }

        if method == "OPTIONS" {
            return .respond(HTTPResponse(status: 204, contentType: "text/plain", body: Data()))
        }

        if let route = registeredRoute(method: method, path: path) {
            switch authorization(method: method, path: path, headers: headers, requiresToken: route.requiresToken) {
            case .denied:
                return .respond(.error(
                    status: 401,
                    message: "Missing or invalid API token",
                    headers: ["WWW-Authenticate": "Bearer"]
                ))
            case .tokenVerified:
                return .handle(route.handler, bodyLimit: HTTPRequestParser.maxBodySize)
            case .open:
                // Without a token requirement nothing was verified either,
                // but that only happens in routers built by tests.
                let bodyLimit = authenticationProvider() == .disabled
                    ? HTTPRequestParser.maxBodySize
                    : Self.unauthenticatedBodyLimit
                return .handle(route.handler, bodyLimit: bodyLimit)
            }
        }

        return .respond(.error(status: 404, message: "Not found: \(method) \(path)"))
    }

    /// Routes a request from a paired device whose Remote Link channel is
    /// already authenticated. The loopback browser checks and the local API
    /// token do not apply; `RemoteLinkServer` restricts the reachable routes.
    static func withoutRemoteDeviceHeader(_ request: HTTPRequest) -> HTTPRequest {
        guard request.headers[RemoteLinkServer.remoteDeviceHeader] != nil else { return request }
        var headers = request.headers
        headers[RemoteLinkServer.remoteDeviceHeader] = nil
        return HTTPRequest(
            method: request.method,
            path: request.path,
            queryParams: request.queryParams,
            headers: headers,
            body: request.body
        )
    }

    func routeTrusted(_ request: HTTPRequest) async -> HTTPResponse {
        guard let route = registeredRoute(method: request.method, path: request.path) else {
            return .error(status: 404, message: "Not found: \(request.method) \(request.path)")
        }
        guard !route.requiresToken else {
            return .error(status: 403, message: "This operation requires the local API token")
        }
        return await route.handler(request)
    }

    private func registeredRoute(method: String, path: String) -> RouteEntry? {
        let candidates = routes.withLock { $0 }.filter { $0.method == method }
        return candidates.first { $0.path == path }
            ?? candidates.first { Self.matchesPlaceholder(pattern: $0.path, path: path) }
    }

    private static func matchesPlaceholder(pattern: String, path: String) -> Bool {
        guard pattern.hasSuffix("}"), let placeholder = pattern.range(of: "/{", options: .backwards) else { return false }
        let prefix = pattern[..<placeholder.lowerBound] + "/"
        guard path.hasPrefix(prefix) else { return false }
        let segment = path.dropFirst(prefix.count)
        return !segment.isEmpty && !segment.contains("/")
    }

    private enum Authorization {
        case denied
        case tokenVerified
        /// The route needs no token.
        case open
    }

    private func authorization(
        method: String,
        path: String,
        headers: [String: String],
        requiresToken: Bool
    ) -> Authorization {
        let expectedToken: String?
        if requiresToken {
            if case .required(let token) = authenticationProvider() {
                expectedToken = token
            } else {
                expectedToken = tokenProvider()
            }
        } else {
            guard !Self.isPublicRoute(method: method, path: path),
                  case .required(let token) = authenticationProvider() else { return .open }
            expectedToken = token
        }

        return Self.headers(headers, carryToken: expectedToken) ? .tokenVerified : .denied
    }

    /// Whether the request carries the local API token, whether or not the server requires it.
    private func carriesValidToken(_ headers: [String: String]) -> Bool {
        let expectedToken: String?
        if case .required(let token) = authenticationProvider() {
            expectedToken = token
        } else {
            expectedToken = tokenProvider()
        }
        return Self.headers(headers, carryToken: expectedToken)
    }

    private static func headers(_ headers: [String: String], carryToken expectedToken: String?) -> Bool {
        guard let expectedToken, !expectedToken.isEmpty,
              let providedToken = bearerToken(in: headers) ?? apiTokenHeader(in: headers) else {
            return false
        }

        return constantTimeEquals(providedToken, expectedToken)
    }

    /// The API serves local tools, which either send no browser headers or
    /// talk to 127.0.0.1 directly. Web pages from other sites, including
    /// DNS-rebinding attempts that point a foreign host name at 127.0.0.1,
    /// are refused even when no API token is required.
    ///
    /// Safari marks every request of a web extension as cross-site and sends
    /// GET requests without an Origin. A request that carries the API token
    /// passes that check: a web page does not know the token, and it cannot add
    /// the header to a cross-site request without a preflight, which sends the
    /// page's Origin and is refused.
    static func browserRequestRejection(
        headers: [String: String],
        carriesValidToken: Bool = false
    ) -> String? {
        if let host = headers["host"], !isLoopbackHost(host) {
            return "Requests must be addressed to 127.0.0.1 or localhost"
        }

        let origin = headers["origin"]
        if let origin, !isAllowedOrigin(origin) {
            return "Requests from web pages on other sites are not allowed"
        }

        // Browsers treat localhost and 127.0.0.1 as different sites, so a
        // page on localhost also arrives as cross-site. Only a loopback
        // Origin vouches for it; navigations and embeds send none.
        if headers["sec-fetch-site"]?.lowercased() == "cross-site",
           !carriesValidToken,
           !(origin.map(isLoopbackWebOrigin) ?? false) {
            return "Requests from web pages on other sites are not allowed"
        }

        return nil
    }

    private static func isLoopbackHost(_ hostHeader: String) -> Bool {
        let value = hostHeader.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("["), let closingBracket = value.firstIndex(of: "]") {
            return isLoopbackHostName(String(value[value.index(after: value.startIndex)..<closingBracket]))
        }
        let hostName = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return isLoopbackHostName(String(hostName))
    }

    private static func isLoopbackHostName(_ name: String) -> Bool {
        ["127.0.0.1", "localhost", "::1"].contains(name.lowercased())
    }

    /// Pages served from this Mac and non-web origins such as browser
    /// extensions are allowed. Opaque "null" origins come from sandboxed
    /// frames and local files, which any site can create.
    private static func isAllowedOrigin(_ origin: String) -> Bool {
        guard let components = URLComponents(string: origin.trimmingCharacters(in: .whitespaces)),
              let scheme = components.scheme?.lowercased() else {
            return false
        }

        guard scheme == "http" || scheme == "https" else { return true }
        return isLoopbackWebOrigin(origin)
    }

    private static func isLoopbackWebOrigin(_ origin: String) -> Bool {
        guard let components = URLComponents(string: origin.trimmingCharacters(in: .whitespaces)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host else {
            return false
        }
        return isLoopbackHostName(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }

    private static func isPublicRoute(method: String, path: String) -> Bool {
        method == "GET" && path == "/v1/status"
    }

    private static func bearerToken(in headers: [String: String]) -> String? {
        guard let authorization = headers["authorization"]?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }

        let prefix = "Bearer "
        guard authorization.regionMatches(prefix, options: .caseInsensitive) else {
            return nil
        }

        let token = authorization.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    private static func apiTokenHeader(in headers: [String: String]) -> String? {
        let token = headers["x-typewhisper-api-token"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return token?.isEmpty == false ? token : nil
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        var difference = lhsBytes.count ^ rhsBytes.count
        let maxCount = max(lhsBytes.count, rhsBytes.count)

        for index in 0..<maxCount {
            let lhsByte = index < lhsBytes.count ? lhsBytes[index] : 0
            let rhsByte = index < rhsBytes.count ? rhsBytes[index] : 0
            difference |= Int(lhsByte ^ rhsByte)
        }

        return difference == 0
    }
}

private extension String {
    func regionMatches(_ prefix: String, options: String.CompareOptions) -> Bool {
        range(of: prefix, options: options, range: startIndex..<endIndex, locale: nil)?.lowerBound == startIndex
    }
}
