import Foundation
import Network
import XCTest
@testable import TypeWhisper

final class HTTPRequestParserTests: XCTestCase {
    func testMaxBodySizeIs256MiB() {
        XCTAssertEqual(HTTPRequestParser.maxBodySize, 256 * 1024 * 1024)
    }

    func testServerReassemblesBodyReceivedInManyChunks() async throws {
        let router = APIRouter()
        router.register("POST", "/echo") { request in
            HTTPResponse(status: 200, contentType: "application/octet-stream", body: request.body)
        }
        let server = HTTPServer(router: router)
        let ready = expectation(description: "Loopback API listening")
        server.onStateChange = { if $0 { ready.fulfill() } }
        let port = UInt16.random(in: 49_152...65_535)
        try server.start(port: port)
        defer { server.stopAndCancelActiveRequests() }
        await fulfillment(of: [ready], timeout: 5)

        // The server receives at most 64 KiB per read, so this arrives in many chunks.
        let body = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/echo")!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 10
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, body)
    }

    func testServerReadsHeaderSplitAcrossChunksAndBodyAfterIt() async throws {
        let (server, port) = try await startEchoServer()
        defer { server.stopAndCancelActiveRequests() }

        let body = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let header = Data("POST /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        let split = header.count / 2
        let answer = try await exchange(
            port: port,
            pieces: [header.prefix(split), header.dropFirst(split) + body.prefix(10), body.dropFirst(10)]
        )

        XCTAssertTrue(answer.starts(with: Data("HTTP/1.1 200".utf8)))
        XCTAssertEqual(answer.suffix(body.count), body)
    }

    func testServerAnswersIncompleteRequestWhenTheBodyStopsEarly() async throws {
        let (server, port) = try await startEchoServer()
        defer { server.stopAndCancelActiveRequests() }

        let header = Data("POST /echo HTTP/1.1\r\nContent-Length: 1000\r\n\r\n".utf8)
        let answer = try await exchange(port: port, pieces: [header, Data(repeating: 1, count: 400)], finishSending: true)
        let text = String(decoding: answer, as: UTF8.self)

        XCTAssertTrue(text.hasPrefix("HTTP/1.1 400"), text)
        XCTAssertTrue(text.contains("Incomplete request"), text)
    }

    func testServerRejectsOversizedContentLengthBeforeTheBody() async throws {
        let (server, port) = try await startEchoServer()
        defer { server.stopAndCancelActiveRequests() }

        let header = Data("POST /echo HTTP/1.1\r\nContent-Length: \(HTTPRequestParser.maxBodySize + 1)\r\n\r\n".utf8)
        let answer = try await exchange(port: port, pieces: [header])
        let text = String(decoding: answer, as: UTF8.self)

        XCTAssertTrue(text.hasPrefix("HTTP/1.1 413"), text)
    }

    func testExpectedLengthIsNilUntilTheHeaderEnds() {
        let partialHeader = Data("POST /v1/transcribe HTTP/1.1\r\nContent-Length: 10\r\n".utf8)

        XCTAssertNil(HTTPRequestParser.expectedLength(of: partialHeader))
    }

    func testExpectedLengthCountsHeaderAndBody() {
        let header = "POST /v1/transcribe HTTP/1.1\r\ncontent-length:  10 \r\n\r\n"
        let partialRequest = Data((header + "abc").utf8)

        XCTAssertEqual(HTTPRequestParser.expectedLength(of: partialRequest), header.utf8.count + 10)
    }

    func testExpectedLengthWithoutContentLengthEndsAfterTheHeader() {
        let header = "GET /v1/status HTTP/1.1\r\nHost: localhost\r\n\r\n"

        XCTAssertEqual(HTTPRequestParser.expectedLength(of: Data(header.utf8)), header.utf8.count)
    }

    func testExpectedLengthIsNilForOversizedBodies() {
        let header = "POST /v1/transcribe HTTP/1.1\r\nContent-Length: \(HTTPRequestParser.maxBodySize + 1)\r\n\r\n"

        XCTAssertNil(HTTPRequestParser.expectedLength(of: Data(header.utf8)))
    }

    func testParseExtractsHeadersQueryAndBody() throws {
        let body = Data("hello".utf8)
        let requestData = Data("""
        POST /v1/status?lang=de HTTP/1.1\r
        Host: localhost\r
        Content-Type: text/plain\r
        Content-Length: 5\r
        \r
        hello
        """.utf8)

        let request = try HTTPRequestParser.parse(requestData)

        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/status")
        XCTAssertEqual(request.queryParams["lang"], "de")
        XCTAssertEqual(request.headers["content-type"], "text/plain")
        XCTAssertEqual(request.body, body)
    }

    func testParseMultipartReadsFilePartAndField() {
        let boundary = "Boundary-123"
        let multipart = Data("""
        --\(boundary)\r
        Content-Disposition: form-data; name="language"\r
        \r
        en\r
        --\(boundary)\r
        Content-Disposition: form-data; name="file"; filename="audio.wav"\r
        Content-Type: audio/wav\r
        \r
        WAVDATA\r
        --\(boundary)--\r
        """.utf8)

        let parts = HTTPRequestParser.parseMultipart(body: multipart, boundary: boundary)

        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.first?.name, "language")
        XCTAssertEqual(String(data: parts.first?.data ?? Data(), encoding: .utf8), "en")
        XCTAssertEqual(parts.last?.filename, "audio.wav")
    }

    func testParseMultipartSkipsBoundaryLookalikesInFileContent() {
        let boundary = "Boundary-123"
        // Delimiter prefixes that break off at different bytes.
        let content = Data("--Boundary-12\r\n--Boundary-124-\r\n--Boundary-1-".utf8)
        var multipart = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n\r\n".utf8)
        multipart.append(content)
        multipart.append(Data("\r\n--\(boundary)--".utf8))

        let parts = HTTPRequestParser.parseMultipart(body: multipart, boundary: boundary)

        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts.first?.data, content)
    }

    func testParseMultipartReadsLargeBinaryFilePart() {
        let boundary = "Boundary-123"
        // Pseudo-random bytes, so the delimiter's first byte "-" occurs often in the file.
        var state: UInt32 = 0x1234_5678
        let content = Data((0..<300_000).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        })
        var multipart = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n\r\n".utf8)
        multipart.append(content)
        multipart.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nde\r\n--\(boundary)--\r\n".utf8))

        let parts = HTTPRequestParser.parseMultipart(body: multipart, boundary: boundary)

        XCTAssertEqual(parts.map(\.name), ["file", "language"])
        XCTAssertEqual(parts.first?.data, content)
        XCTAssertEqual(parts.last?.data, Data("de".utf8))
    }

    func testParseMultipartFindsNoPartsWithoutBoundary() {
        XCTAssertTrue(HTTPRequestParser.parseMultipart(body: Data("--Boundary-12".utf8), boundary: "Boundary-123").isEmpty)
        XCTAssertTrue(HTTPRequestParser.parseMultipart(body: Data(), boundary: "Boundary-123").isEmpty)
    }

    func testParseRejectsOversizedBodies() {
        let requestData = Data(
            (
                "POST /v1/transcribe HTTP/1.1\r\n" +
                "Content-Length: \(HTTPRequestParser.maxBodySize + 1)\r\n" +
                "\r\n"
            ).utf8
        )

        XCTAssertThrowsError(try HTTPRequestParser.parse(requestData)) { error in
            XCTAssertEqual(error as? HTTPParseError, .bodyTooLarge)
        }
    }

    private func startEchoServer() async throws -> (HTTPServer, UInt16) {
        let router = APIRouter()
        router.register("POST", "/echo") { request in
            HTTPResponse(status: 200, contentType: "application/octet-stream", body: request.body)
        }
        let server = HTTPServer(router: router)
        let ready = expectation(description: "Loopback API listening")
        server.onStateChange = { if $0 { ready.fulfill() } }
        let port = UInt16.random(in: 49_152...65_535)
        try server.start(port: port)
        await fulfillment(of: [ready], timeout: 5)
        return (server, port)
    }

    /// Sends `pieces` over one connection with a pause after each, so the server reads
    /// them as separate chunks, and returns everything the server answers.
    ///
    /// A server that stops answering would leave `receive` waiting forever. After 10 s the
    /// exchange fails and cancels the connection, which completes the pending send or receive.
    private func exchange(port: UInt16, pieces: [Data], finishSending: Bool = false) async throws -> Data {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.start(queue: DispatchQueue(label: "HTTPRequestParserTests.client"))
        defer { connection.cancel() }
        let deadline = DispatchWorkItem {
            XCTFail("The server did not finish answering within 10 s")
            connection.cancel()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(10), execute: deadline)
        defer { deadline.cancel() }

        for piece in pieces {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                connection.send(content: piece, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        if finishSending {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        }

        var answer = Data()
        while true {
            let (content, isDone) = await withCheckedContinuation { (continuation: CheckedContinuation<(Data?, Bool), Never>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, error in
                    continuation.resume(returning: (content, isComplete || error != nil))
                }
            }
            if let content {
                answer.append(content)
            }
            if isDone || content == nil {
                break
            }
        }
        return answer
    }
}
