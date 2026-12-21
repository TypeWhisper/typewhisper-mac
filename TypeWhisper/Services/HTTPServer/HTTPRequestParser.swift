import Foundation

struct HTTPRequest {
    let method: String
    let path: String
    let queryParams: [String: String]
    let headers: [String: String]
    let body: Data
}

extension HTTPRequest {
    init(head: HTTPRequestHead, body: Data) {
        self.init(method: head.method, path: head.path, queryParams: head.queryParams, headers: head.headers, body: body)
    }

    /// The value of a `{placeholder}` route such as `/v1/workflows/{id}`.
    var lastPathSegment: String {
        path.split(separator: "/").last.map(String.init) ?? ""
    }
}

/// Request line and headers, known before any of the body is read.
struct HTTPRequestHead {
    let method: String
    let path: String
    let queryParams: [String: String]
    let headers: [String: String]
    /// Declared body length, 0 without a Content-Length header.
    let contentLength: Int
}

struct MultipartPart {
    let name: String
    let filename: String?
    let contentType: String?
    let data: Data
}

enum HTTPParseError: Error, Equatable {
    case incomplete
    case malformed
    case bodyTooLarge
    case headersTooLarge
}

enum HTTPRequestParser {
    static let maxBodySize = 256 * 1024 * 1024 // 256 MiB

    static let maxHeaderSize = 64 * 1024 // 64 KiB

    private static let headerTerminator = Data("\r\n\r\n".utf8)

    /// Offset of the blank line that ends the headers, or nil while it has
    /// not arrived. `searchedBytes` is how much of `data` an earlier call
    /// already searched, so data that arrives in many pieces is not searched
    /// from the start each time. Throws once the headers exceed
    /// `maxHeaderSize`.
    static func headerEnd(in data: Data, searchedBytes: Int = 0) throws -> Int? {
        let limit = min(data.count, maxHeaderSize + headerTerminator.count)
        // The terminator may straddle the previous end of the data.
        let start = min(max(searchedBytes - (headerTerminator.count - 1), 0), limit)
        if let range = data.fastRange(of: headerTerminator, in: (data.startIndex + start)..<(data.startIndex + limit)) {
            return range.lowerBound - data.startIndex
        }
        guard data.count <= maxHeaderSize else { throw HTTPParseError.headersTooLarge }
        return nil
    }

    /// Parses the request line and headers, without the blank line after them.
    static func parseHead(_ data: Data) throws -> HTTPRequestHead {
        guard let headerString = String(data: data, encoding: .utf8) else {
            throw HTTPParseError.malformed
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw HTTPParseError.malformed }

        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { throw HTTPParseError.malformed }

        let method = String(parts[0])
        let rawPath = String(parts[1])

        let (path, queryParams) = parsePathAndQuery(rawPath)

        let headers = headerFields(lines.dropFirst())

        var contentLength = 0
        if let declared = headers["content-length"] {
            guard let length = Int(declared), length >= 0 else { throw HTTPParseError.malformed }
            contentLength = length
        }
        guard contentLength <= maxBodySize else {
            throw HTTPParseError.bodyTooLarge
        }

        return HTTPRequestHead(
            method: method,
            path: path,
            queryParams: queryParams,
            headers: headers,
            contentLength: contentLength
        )
    }

    /// Parses a request that is expected to be complete in `data`.
    static func parse(_ data: Data) throws -> HTTPRequest {
        guard let headerEnd = try headerEnd(in: data) else {
            throw HTTPParseError.incomplete
        }

        let head = try parseHead(data[data.startIndex..<(data.startIndex + headerEnd)])
        let bodyStart = data.startIndex + headerEnd + headerTerminator.count
        guard data.endIndex - bodyStart >= head.contentLength else {
            throw HTTPParseError.incomplete
        }

        return HTTPRequest(head: head, body: Data(data[bodyStart..<(bodyStart + head.contentLength)]))
    }

    static func parseMultipart(body: Data, boundary: String) -> [MultipartPart] {
        let boundaryData = Data("--\(boundary)".utf8)
        let endBoundary = Data("--\(boundary)--".utf8)
        let crlf = Data("\r\n".utf8)
        let doubleCRLF = Data("\r\n\r\n".utf8)

        var parts: [MultipartPart] = []
        var searchStart = 0

        while searchStart < body.count {
            guard let boundaryRange = body.fastRange(of: boundaryData, in: searchStart..<body.count) else { break }

            let afterBoundary = boundaryRange.upperBound
            guard afterBoundary + 2 <= body.count else { break }

            // Check for end boundary
            if body[boundaryRange.lowerBound..<min(boundaryRange.lowerBound + endBoundary.count, body.count)] == endBoundary {
                break
            }

            // Skip past CRLF after boundary
            let partStart = afterBoundary + crlf.count
            guard partStart < body.count else { break }

            // Find header/body separator
            guard let headerEnd = body.fastRange(of: doubleCRLF, in: partStart..<body.count) else { break }

            let headerData = body[partStart..<headerEnd.lowerBound]
            let partBodyStart = headerEnd.upperBound

            // Find next boundary
            let nextBoundaryRange = body.fastRange(of: boundaryData, in: partBodyStart..<body.count)
            let partBodyEnd = (nextBoundaryRange?.lowerBound ?? body.count) - crlf.count

            guard partBodyEnd >= partBodyStart else {
                searchStart = nextBoundaryRange?.lowerBound ?? body.count
                continue
            }

            let partBody = Data(body[partBodyStart..<partBodyEnd])

            // Parse part headers
            if let headers = parsePartHeaders(headerData) {
                parts.append(MultipartPart(name: headers.name, filename: headers.filename, contentType: headers.contentType, data: partBody))
            }

            searchStart = nextBoundaryRange?.lowerBound ?? body.count
        }

        return parts
    }

    private static func headerFields(_ lines: ArraySlice<String>) -> [String: String] {
        var headers: [String: String] = [:]
        for line in lines {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        return headers
    }

    private static func parsePathAndQuery(_ raw: String) -> (String, [String: String]) {
        guard let qIndex = raw.firstIndex(of: "?") else {
            return (raw, [:])
        }
        let path = String(raw[raw.startIndex..<qIndex])
        let queryString = String(raw[raw.index(after: qIndex)...])
        var params: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let value = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                params[key] = value
            }
        }
        return (path, params)
    }

    private static func parsePartHeaders(_ data: Data) -> (name: String, filename: String?, contentType: String?)? {
        guard let headerStr = String(data: data, encoding: .utf8) else { return nil }

        var name = ""
        var filename: String?
        var contentType: String?

        for line in headerStr.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-disposition:") {
                name = extractParam(line, key: "name") ?? ""
                filename = extractParam(line, key: "filename")
            } else if lower.hasPrefix("content-type:") {
                contentType = line.components(separatedBy: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
            }
        }

        return (name, filename, contentType)
    }

    private static func extractParam(_ header: String, key: String) -> String? {
        let pattern = "\(key)=\""
        guard let start = header.range(of: pattern)?.upperBound else { return nil }
        guard let end = header[start...].firstIndex(of: "\"") else { return nil }
        return String(header[start..<end])
    }
}

private extension Data {
    /// Like `range(of:in:)`, but finds candidates for the first byte with memchr,
    /// which scans a large upload about four times faster than Foundation's search.
    func fastRange(of pattern: Data, in range: Range<Int>) -> Range<Int>? {
        precondition(range.lowerBound >= startIndex && range.upperBound <= endIndex)
        guard !pattern.isEmpty, range.count >= pattern.count else { return nil }
        return withUnsafeBytes { bytes in
            pattern.withUnsafeBytes { patternBytes in
                let base = bytes.baseAddress!
                let firstByte = Int32(patternBytes[0])
                var offset = range.lowerBound - startIndex
                let lastStart = range.upperBound - startIndex - patternBytes.count
                while offset <= lastStart {
                    guard let candidate = memchr(base + offset, firstByte, lastStart - offset + 1) else { return nil }
                    let position = base.distance(to: UnsafeRawPointer(candidate))
                    if memcmp(candidate, patternBytes.baseAddress!, patternBytes.count) == 0 {
                        return (startIndex + position)..<(startIndex + position + patternBytes.count)
                    }
                    offset = position + 1
                }
                return nil
            }
        }
    }
}
