import Foundation
import os

typealias APIHandler = @Sendable (HTTPRequest) async -> HTTPResponse

enum APIAuthenticationRequirement: Sendable, Equatable {
    case disabled
    /// A missing or empty token rejects every protected request.
    case required(token: String?)
}

final class APIRouter: Sendable {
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

    func register(_ method: String, _ path: String, requiresToken: Bool = false, handler: @escaping APIHandler) {
        routes.withLock { routes in
            routes.append((method: method.uppercased(), path: path, requiresToken: requiresToken, handler: handler))
        }
    }

    func route(_ request: HTTPRequest) async -> HTTPResponse {
        // Only Remote Link may name a paired device; a local client that
        // sends the header is treated like any other local client.
        let request = Self.withoutRemoteDeviceHeader(request)
        if let rejection = Self.browserRequestRejection(
            request,
            carriesValidToken: carriesValidToken(request)
        ) {
            return .error(status: 403, message: rejection)
        }

        if request.method == "OPTIONS" {
            return HTTPResponse(status: 204, contentType: "text/plain", body: Data())
        }

        let registeredRoutes = routes.withLock { $0 }

        for route in registeredRoutes {
            if route.method == request.method && Self.pathMatches(route.path, request.path) {
                guard isAuthorized(request, requiresToken: route.requiresToken) else {
                    return .error(
                        status: 401,
                        message: "Missing or invalid API token",
                        headers: ["WWW-Authenticate": "Bearer"]
                    )
                }
                return await route.handler(request)
            }
        }

        return .error(status: 404, message: "Not found: \(request.method) \(request.path)")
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
        let registeredRoutes = routes.withLock { $0 }
        guard let route = registeredRoutes.first(where: {
            $0.method == request.method && Self.pathMatches($0.path, request.path)
        }) else {
            return .error(status: 404, message: "Not found: \(request.method) \(request.path)")
        }
        guard !route.requiresToken else {
            return .error(status: 403, message: "This operation requires the local API token")
        }
        return await route.handler(request)
    }

    /// Matches exact paths and single-segment `{parameter}` placeholders.
    static func pathMatches(_ routePath: String, _ requestPath: String) -> Bool {
        if routePath == requestPath { return true }
        let routeParts = routePath.split(separator: "/")
        let requestParts = requestPath.split(separator: "/")
        guard routeParts.count == requestParts.count else { return false }
        return zip(routeParts, requestParts).allSatisfy { routePart, requestPart in
            (routePart.hasPrefix("{") && routePart.hasSuffix("}")) || routePart == requestPart
        }
    }

    private func isAuthorized(_ request: HTTPRequest, requiresToken: Bool) -> Bool {
        let expectedToken: String?
        if requiresToken {
            if case .required(let token) = authenticationProvider() {
                expectedToken = token
            } else {
                expectedToken = tokenProvider()
            }
        } else {
            guard !isPublicRoute(request), case .required(let token) = authenticationProvider() else { return true }
            expectedToken = token
        }

        return Self.request(request, carriesToken: expectedToken)
    }

    /// Whether the request carries the local API token, whether or not the server requires it.
    private func carriesValidToken(_ request: HTTPRequest) -> Bool {
        let expectedToken: String?
        if case .required(let token) = authenticationProvider() {
            expectedToken = token
        } else {
            expectedToken = tokenProvider()
        }
        return Self.request(request, carriesToken: expectedToken)
    }

    private static func request(_ request: HTTPRequest, carriesToken expectedToken: String?) -> Bool {
        guard let expectedToken, !expectedToken.isEmpty,
              let providedToken = request.bearerToken ?? request.apiTokenHeader else {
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
        _ request: HTTPRequest,
        carriesValidToken: Bool = false
    ) -> String? {
        if let host = request.headers["host"], !isLoopbackHost(host) {
            return "Requests must be addressed to 127.0.0.1 or localhost"
        }

        let origin = request.headers["origin"]
        if let origin, !isAllowedOrigin(origin) {
            return "Requests from web pages on other sites are not allowed"
        }

        // Browsers treat localhost and 127.0.0.1 as different sites, so a
        // page on localhost also arrives as cross-site. Only a loopback
        // Origin vouches for it; navigations and embeds send none.
        if request.headers["sec-fetch-site"]?.lowercased() == "cross-site",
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

    private func isPublicRoute(_ request: HTTPRequest) -> Bool {
        request.method == "GET" && request.path == "/v1/status"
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

private extension HTTPRequest {
    var bearerToken: String? {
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

    var apiTokenHeader: String? {
        let token = headers["x-typewhisper-api-token"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return token?.isEmpty == false ? token : nil
    }
}

private extension String {
    func regionMatches(_ prefix: String, options: String.CompareOptions) -> Bool {
        range(of: prefix, options: options, range: startIndex..<endIndex, locale: nil)?.lowerBound == startIndex
    }
}
