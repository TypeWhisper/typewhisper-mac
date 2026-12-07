import Foundation

struct HTTPRequest {
    let method: String
    let path: String
    let queryParams: [String: String]
    let headers: [String: String]
    let body: Data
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
}

enum HTTPRequestParser {
    static let maxBodySize = 256 * 1024 * 1024 // 256 MiB

    static func parse(_ data: Data) throws -> HTTPRequest {
        guard let headerEnd = data.findDoubleCRLF() else {
            throw HTTPParseError.incomplete
        }

        guard let headerString = String(data: data[data.startIndex..<headerEnd], encoding: .utf8) else {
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

        let bodyStart = headerEnd + 4 // skip \r\n\r\n
        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0

        guard contentLength <= maxBodySize else {
            throw HTTPParseError.bodyTooLarge
        }

        let totalExpected = bodyStart + contentLength
        guard data.count >= totalExpected else {
            throw HTTPParseError.incomplete
        }

        let body = contentLength > 0 ? data[bodyStart..<(bodyStart + contentLength)] : Data()

        return HTTPRequest(
            method: method,
            path: path,
            queryParams: queryParams,
            headers: headers,
            body: Data(body)
        )
    }

    /// The length of the whole request once its header has arrived, or nil before that.
    /// A receiver can wait for this many bytes instead of parsing the header for every chunk.
    static func expectedLength(of data: Data) -> Int? {
        guard let headerEnd = data.findDoubleCRLF(),
              let headerString = String(data: data[data.startIndex..<headerEnd], encoding: .utf8) else {
            return nil
        }
        let headers = headerFields(headerString.components(separatedBy: "\r\n").dropFirst())
        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
        guard contentLength <= maxBodySize else { return nil }
        return headerEnd + 4 + contentLength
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
    func findDoubleCRLF() -> Int? {
        let pattern: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A]
        guard count >= 4 else { return nil }
        for i in 0...(count - 4) {
            if self[startIndex + i] == pattern[0] &&
               self[startIndex + i + 1] == pattern[1] &&
               self[startIndex + i + 2] == pattern[2] &&
               self[startIndex + i + 3] == pattern[3] {
                return startIndex + i
            }
        }
        return nil
    }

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
