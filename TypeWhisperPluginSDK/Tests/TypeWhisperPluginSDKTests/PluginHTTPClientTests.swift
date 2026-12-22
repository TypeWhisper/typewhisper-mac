import Foundation
import XCTest
@_spi(Testing) @_spi(Host) @testable import TypeWhisperPluginSDK

final class PluginHTTPClientTests: XCTestCase {
    override func tearDown() {
        PluginHTTPClient.resetTestingHooks()
        super.tearDown()
    }

    func testHTTPClientReusesSharedSessionAcrossRequests() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.okResponse())])
        }

        _ = try await PluginHTTPClient.data(for: Self.request(path: "/first"))
        _ = try await PluginHTTPClient.data(for: Self.request(path: "/second"))

        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/first", "/second"])
    }

    func testPreparedConnectionGoesToTheServerOfTheLastCallWithoutItsContents() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.okResponse())])
        }
        var upload = Self.request(path: "/v1/audio/transcriptions?key=secret")
        upload.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        try await PluginHTTPClient.$connectionPurpose.withValue("transcription:test") {
            _ = try await PluginHTTPClient.data(for: upload)
        }
        let session = try XCTUnwrap(store.sessions.first)

        PluginHTTPClient.prepareConnection(for: "transcription:other")
        PluginHTTPClient.prepareConnection(for: "transcription:test")
        // A second dictation before the next upload does not connect again.
        PluginHTTPClient.prepareConnection(for: "transcription:test")
        try await waitUntil("the connection is prepared") { session.requestCount == 2 }
        _ = try await PluginHTTPClient.data(for: Self.request(path: "/untagged"))

        XCTAssertEqual(store.sessions.count, 1)
        let requests = session.requestedRequests
        XCTAssertEqual(requests.map { $0.httpMethod ?? "GET" }, ["POST", "HEAD", "POST"])
        XCTAssertEqual(requests[1].url?.absoluteString, "https://example.test/")
        XCTAssertNil(requests[1].httpBody)
        XCTAssertNil(requests[1].value(forHTTPHeaderField: "Authorization"))
    }

    func testConnectionThatNoLongerAnswersIsDroppedBeforeTheUpload() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: store.sessions.isEmpty
                ? [.success(Self.okResponse()), .failure(URLError(.timedOut))]
                : [.success(Self.okResponse())])
        }
        try await PluginHTTPClient.$connectionPurpose.withValue("transcription:test") {
            _ = try await PluginHTTPClient.data(for: Self.request(path: "/first"))
        }
        let staleSession = try XCTUnwrap(store.sessions.first)

        PluginHTTPClient.prepareConnection(for: "transcription:test")
        try await waitUntil("the stale session is dropped") { staleSession.isInvalidated }
        _ = try await PluginHTTPClient.data(for: Self.request(path: "/second"))

        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.sessions[1].requestedPaths, ["/second"])
    }

    func testOnlyServersReachedOverTLSArePrepared() throws {
        func origin(_ string: String) throws -> String? {
            PluginHTTPClient.preparableOrigin(of: try XCTUnwrap(URL(string: string)))?.absoluteString
        }

        XCTAssertEqual(try origin("https://user:secret@api.example.com/v1/chat?key=1#a"), "https://api.example.com/")
        XCTAssertEqual(try origin("https://api.example.com:8443/v1"), "https://api.example.com:8443/")
        XCTAssertNil(try origin("http://localhost:11434/v1"))
    }

    func testHTTPClientResetInvalidatesSharedSessionAndCreatesNewOne() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.okResponse())])
        }

        _ = try await PluginHTTPClient.data(for: Self.request(path: "/before-reset"))
        PluginHTTPClient.resetSharedSession(reason: "test reset")
        _ = try await PluginHTTPClient.data(for: Self.request(path: "/after-reset"))

        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertTrue(store.sessions[0].didInvalidate)
        XCTAssertEqual(store.sessions[0].requestedPaths, ["/before-reset"])
        XCTAssertEqual(store.sessions[1].requestedPaths, ["/after-reset"])
    }

    func testHTTPClientRetriesTransientURLErrorAfterResettingSession() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessions.isEmpty {
                return store.makeSession(outcomes: [.failure(URLError(.networkConnectionLost))])
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }

        let (data, response) = try await PluginHTTPClient.data(for: Self.request(path: "/retry"))

        XCTAssertEqual(String(data: data, encoding: .utf8), "ok")
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertTrue(store.sessions[0].didInvalidate)
        XCTAssertEqual(store.sessions[0].requestedPaths, ["/retry"])
        XCTAssertEqual(store.sessions[1].requestedPaths, ["/retry"])
    }

    func testCancelledRequestMovesTheNextRequestToAFreshSession() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(
                outcomes: [.success(Self.okResponse())],
                hangsUntilCancelled: store.sessions.isEmpty
            )
        }

        // Built outside the task: capturing the test class's metatype in the
        // closure trips the region-based isolation checker on Xcode 26.
        let previewRequest = Self.request(path: "/preview")
        let preview = Task { _ = try await PluginHTTPClient.data(for: previewRequest) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !store.firstSessionHasRequests, ContinuousClock.now < deadline {
            await Task.yield()
        }
        guard store.firstSessionHasRequests else {
            preview.cancel()
            return XCTFail("the preview request never started")
        }

        preview.cancel()
        let (data, _) = try await PluginHTTPClient.data(for: Self.request(path: "/final"))

        XCTAssertEqual(String(data: data, encoding: .utf8), "ok")
        XCTAssertEqual(store.sessions.count, 2)
        guard store.sessionCount == 2 else { return }
        XCTAssertEqual(store.sessions[0].requestedPaths, ["/preview"])
        XCTAssertEqual(store.sessions[1].requestedPaths, ["/final"])
        // The preview's session is invalidated once the preview has ended.
        let previewResult = await preview.result
        XCTAssertThrowsError(try previewResult.get())
        XCTAssertTrue(store.sessions[0].didInvalidate)
    }

    func testRequestInACancelledTaskStartsBeforeItsSessionIsInvalidated() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            // What a URLSession answers for a task that is already cancelled.
            store.makeSession(outcomes: [.failure(URLError(.cancelled))])
        }

        // A request started after the dictation's stop cancelled its preview task.
        let request = Self.request(path: "/after-stop")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await PluginHTTPClient.data(for: request)
        }
        let result = await cancelled.result

        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(store.sessionCount, 1)
        XCTAssertEqual(store.sessions[0].requestedPaths, ["/after-stop"])
        XCTAssertFalse(store.sessions[0].startedAfterInvalidation)
        XCTAssertTrue(store.sessions[0].didInvalidate)
    }

    func testDedicatedRequestInACancelledTaskStartsBeforeItsSessionIsInvalidated() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { configuration in
            store.makeSession(outcomes: [.failure(URLError(.cancelled))], configuration: configuration)
        }

        let request = Self.request(path: "/long-after-stop")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            // Above the shared session's 600 s, so the request gets its own session.
            _ = try await PluginHTTPClient.data(for: request, resourceTimeout: 1_650)
        }
        let result = await cancelled.result

        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(store.sessionCount, 1)
        XCTAssertEqual(store.configurations.map(\.timeoutIntervalForResource), [1_650])
        XCTAssertFalse(store.sessions[0].startedAfterInvalidation)
        XCTAssertTrue(store.sessions[0].didInvalidate)
    }

    func testResetWhileARequestRunsInvalidatesTheSessionWhenTheRequestEnds() async throws {
        let store = MockHTTPSessionStore()
        let invalidatedDuringRequest = LockedFlag()
        PluginHTTPClient.configureForTesting { _ in
            guard store.sessionCount == 0 else {
                return store.makeSession(outcomes: [.success(Self.okResponse())])
            }
            return store.makeSession(
                outcomes: [.success(Self.okResponse())],
                beforeResponding: {
                    PluginHTTPClient.resetSharedSession(reason: "macOS wake")
                    invalidatedDuringRequest.value = store.sessions[0].didInvalidate
                }
            )
        }

        _ = try await PluginHTTPClient.data(for: Self.request(path: "/during-wake"))
        _ = try await PluginHTTPClient.data(for: Self.request(path: "/after-wake"))

        XCTAssertFalse(invalidatedDuringRequest.value)
        XCTAssertEqual(store.sessionCount, 2)
        XCTAssertTrue(store.sessions[0].didInvalidate)
        XCTAssertEqual(store.sessions[1].requestedPaths, ["/after-wake"])
        XCTAssertFalse(store.sessions[1].didInvalidate)
    }

    func testCompletedRequestsKeepTheSharedSession() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.okResponse())])
        }

        let firstRequest = Self.request(path: "/first")
        let first = Task { _ = try await PluginHTTPClient.data(for: firstRequest) }
        try await first.value
        first.cancel()
        _ = try await PluginHTTPClient.data(for: Self.request(path: "/second"))

        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertFalse(store.sessions[0].didInvalidate)
    }

    func testRequestStartedOnAnInvalidatedSessionRetriesOnAFreshOne() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessionCount == 0 {
                // Another request's cancellation resets the shared session between
                // this request borrowing it and its task starting.
                return store.makeSession(
                    outcomes: [.failure(URLError(.cancelled))],
                    beforeResponding: { PluginHTTPClient.resetSharedSession(reason: "other request cancelled") }
                )
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }

        let (data, _) = try await PluginHTTPClient.data(
            for: Self.request(path: "/borrowed"),
            retry: .disabled
        )

        XCTAssertEqual(String(data: data, encoding: .utf8), "ok")
        XCTAssertEqual(store.sessionCount, 2)
    }

    func testRestartAfterAnInvalidatedSessionKeepsTheFirstTransportRetry() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            switch store.sessionCount {
            case 0:
                return store.makeSession(
                    outcomes: [.failure(URLError(.cancelled))],
                    beforeResponding: { PluginHTTPClient.resetSharedSession(reason: "other request cancelled") }
                )
            case 1:
                return store.makeSession(outcomes: [.failure(URLError(.networkConnectionLost))])
            default:
                return store.makeSession(outcomes: [.success(Self.okResponse())])
            }
        }

        let (data, _) = try await PluginHTTPClient.data(for: Self.request(path: "/post"), retry: .disabled)

        XCTAssertEqual(String(data: data, encoding: .utf8), "ok")
        XCTAssertEqual(store.sessionCount, 3)
    }

    func testCancelledPostOnTheSharedSessionIsNotSentAgain() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.failure(URLError(.cancelled))])
        }

        do {
            _ = try await PluginHTTPClient.data(for: Self.request(path: "/post"), retry: .disabled)
            XCTFail("expected the cancellation to be thrown")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }
        XCTAssertEqual(store.sessionCount, 1)
    }

    func testHTTPClientResourceTimeoutAllowsLongRunningRequests() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { configuration in
            store.makeSession(outcomes: [.success(Self.okResponse())], configuration: configuration)
        }

        var request = Self.request(path: "/long-running")
        request.timeoutInterval = 600

        _ = try await PluginHTTPClient.data(for: request)

        XCTAssertEqual(store.configurations.first?.timeoutIntervalForRequest, 30)
        XCTAssertEqual(store.configurations.first?.timeoutIntervalForResource, 600)
        XCTAssertEqual(store.sessions.first?.requestedRequests.first?.timeoutInterval, 600)
    }

    func testHTTPClientDisablesNetworkForScreenshotAutomation() {
        XCTAssertFalse(
            PluginHTTPClient.networkAccessAllowed(arguments: ["TypeWhisper", "--store-screenshots"])
        )
        XCTAssertTrue(
            PluginHTTPClient.networkAccessAllowed(arguments: ["TypeWhisper", "--ui-testing"])
        )
    }

    func testDirectClientNetworkGateFailsClosedForScreenshotAutomation() throws {
        XCTAssertThrowsError(
            try PluginHTTPClient.ensureNetworkAccessIsAllowed(
                arguments: ["TypeWhisper", "--store-screenshots"]
            )
        ) { error in
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }

        XCTAssertNoThrow(
            try PluginHTTPClient.ensureNetworkAccessIsAllowed(
                arguments: ["TypeWhisper", "--ui-testing"]
            )
        )
    }

    // MARK: - Transient HTTP STATUS retry
    //
    // Before this ladder existed the client retried only THROWN URLErrors. A
    // delivered response carrying 503, or Cloudflare's 522, never threw, so it was
    // handed straight back to the plugin and failed the dictation outright.

    func testRetriesRetryableStatusThenSucceeds() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(522)),
                .success(Self.okResponse()),
            ])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })

        let (data, response) = try await PluginHTTPClient.data(for: Self.request(path: "/flaky"))

        XCTAssertEqual(String(data: data, encoding: .utf8), "ok")
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/flaky", "/flaky"])
        let delays = await recorder.delays
        XCTAssertEqual(delays, [.milliseconds(500)])
    }

    func testCloudflare522IsRetried() async throws {
        // The 2026-09-03 incident shape: Cloudflare in front of a transcription API
        // answering 522 while the origin was unreachable.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(522)),
                .success(Self.okResponse()),
            ])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/522"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sessions.first?.requestedPaths.count, 2)
    }

    func testDoesNotRetryNonRetryableStatus() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(400)),
                .success(Self.okResponse()),
            ])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/bad"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/bad"])
    }

    func testDoesNotRetryHeaderless429() async throws {
        // No header means the origin told us nothing actionable, and the plugins above
        // already map 429 to a quota or rate-limit error. A quota will not clear inside
        // this budget.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(429)),
                .success(Self.okResponse()),
            ])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/429"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 429)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/429"])
        let delays = await recorder.delays
        XCTAssertTrue(delays.isEmpty, "a headerless rate limit must reach the plugin at once")
    }

    func testRetries429ExactlyOnceWhenRetryAfterSaysWhen() async throws {
        // A provider throttling a burst sends Retry-After with a small value. Honouring
        // it once is actionable; laddering is not, so the grace is single-shot.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(429, retryAfter: "2")),
                .success(Self.statusResponse(429, retryAfter: "2")),
                .success(Self.okResponse()),
            ])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/429ra"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 429,
                       "the grace is one retry, so the second 429 is returned")
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/429ra", "/429ra"])
        let delays = await recorder.delays
        XCTAssertEqual(delays, [.seconds(2)])
    }

    func testOversizedRetryAfterIsIgnoredRatherThanCrashing() async throws {
        // Regression. Double("999999999999999999999999") is finite and non-negative, so
        // an isFinite guard passes it, and Duration.seconds then TRAPS on overflow,
        // killing the process. Reachable from any provider's proxy, mid-dictation.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(522, retryAfter: "999999999999999999999999")),
                .success(Self.okResponse()),
            ])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) }, jitterFraction: { 1.0 })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/huge-ra"))

        // Survives, ignores the unusable header, and falls back to the ordinary ladder.
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let delays = await recorder.delays
        XCTAssertEqual(delays, [.milliseconds(500)])
    }

    func testGatewayStatusesAreRetriedOnlyForIdempotentMethods() async throws {
        // 504 and Cloudflare 524 do NOT establish that the origin skipped the work, so
        // repeating a POST could duplicate it.
        let post = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            post.makeSession(outcomes: [.success(Self.statusResponse(504)), .success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        var postRequest = Self.request(path: "/504")
        postRequest.httpMethod = "POST"
        let (_, postResponse) = try await PluginHTTPClient.data(for: postRequest)
        XCTAssertEqual((postResponse as? HTTPURLResponse)?.statusCode, 504)
        XCTAssertEqual(post.sessions.first?.requestedPaths, ["/504"])

        PluginHTTPClient.resetTestingHooks()
        let get = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            get.makeSession(outcomes: [.success(Self.statusResponse(504)), .success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        var getRequest = Self.request(path: "/504")
        getRequest.httpMethod = "GET"
        let (_, getResponse) = try await PluginHTTPClient.data(for: getRequest)
        XCTAssertEqual((getResponse as? HTTPURLResponse)?.statusCode, 200,
                       "a GET is safe to repeat, so it rides the ladder")
        XCTAssertEqual(get.sessions.first?.requestedPaths, ["/504", "/504"])
    }

    func testDisabledPolicySkipsTheLadder() async throws {
        // Opt-out for pollers, self-retrying callers, and teardown.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.statusResponse(522)), .success(Self.okResponse())])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })

        let (_, response) = try await PluginHTTPClient.data(
            for: Self.request(path: "/opted-out"), retry: .disabled
        )

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 522)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/opted-out"])
        let delays = await recorder.delays
        XCTAssertTrue(delays.isEmpty)
    }

    func testSentOnceSkipsTheLadderOnADedicatedSession() async throws {
        // A long upload a provider may bill after a 522 must not be sent twice.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { configuration in
            store.makeSession(
                outcomes: [.success(Self.statusResponse(522)), .success(Self.okResponse())],
                configuration: configuration
            )
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })
        var request = Self.request(path: "/long-upload")
        request.httpMethod = "POST"

        let (_, response) = try await PluginHTTPClient.dataSentOnce(for: request, resourceTimeout: 1_650)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 522)
        XCTAssertEqual(store.configurations.map(\.timeoutIntervalForResource), [1_650])
        XCTAssertEqual(store.sessions.flatMap(\.requestedPaths), ["/long-upload"])
        let delays = await recorder.delays
        XCTAssertTrue(delays.isEmpty)
    }

    func testSentOnceDoesNotSendAgainAfterATimeoutOnTheSharedSession() async throws {
        // A transcription POST that timed out may already be running at the provider.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.failure(URLError(.timedOut)), .success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        var request = Self.request(path: "/transcribe")
        request.httpMethod = "POST"

        do {
            _ = try await PluginHTTPClient.dataSentOnce(for: request, resourceTimeout: nil)
            XCTFail("a request sent once must not be sent again after a timeout")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(store.sessions.flatMap(\.requestedPaths), ["/transcribe"])
    }

    func testSentOnceStillRetriesWhenNothingWasSent() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessions.isEmpty {
                return store.makeSession(outcomes: [.failure(URLError(.cannotConnectToHost))])
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        var request = Self.request(path: "/transcribe")
        request.httpMethod = "POST"

        let (_, response) = try await PluginHTTPClient.dataSentOnce(for: request, resourceTimeout: nil)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sessions.flatMap(\.requestedPaths), ["/transcribe", "/transcribe"])
    }

    func testFailingOverAfterTimeoutDoesNotSendAgainAndDropsTheStalledSession() async throws {
        // #1769: a cleanup request on a stalled connection timed out after 30 s and was
        // sent again at once, so the dictation waited 54 s and the next provider never ran.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessions.isEmpty {
                return store.makeSession(outcomes: [.failure(URLError(.timedOut))])
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })

        do {
            _ = try await PluginHTTPClient.dataFailingOverAfterTimeout(for: Self.request(path: "/chat"), resourceTimeout: 30)
            XCTFail("a request that fails over must not be sent again after a timeout")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(store.sessions.flatMap(\.requestedPaths), ["/chat"])
        XCTAssertTrue(store.sessions[0].didInvalidate, "the next request must not reuse the stalled connection")
    }

    func testFailingOverAfterTimeoutStillRetriesAStaleConnection() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessions.isEmpty {
                return store.makeSession(outcomes: [.failure(URLError(.networkConnectionLost))])
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })

        let (_, response) = try await PluginHTTPClient.dataFailingOverAfterTimeout(for: Self.request(path: "/chat"), resourceTimeout: 30)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sessions.flatMap(\.requestedPaths), ["/chat", "/chat"])
    }

    func testChatHelperDoesNotSendAgainAfterATimeout() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessions.isEmpty {
                return store.makeSession(outcomes: [.failure(URLError(.timedOut))])
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        let helper = PluginOpenAIChatHelper(baseURL: "https://example.test")

        do {
            _ = try await helper.process(apiKey: "test-key", model: "m", systemPrompt: "s", userText: "u")
            XCTFail("a timed-out chat request must reach the caller's fallback, not be sent again")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(store.sessions.flatMap(\.requestedPaths), ["/v1/chat/completions"])
    }

    func testTimeoutStillGetsTheCompatibilityImmediateRetry() async throws {
        // This asserted the OPPOSITE until CodeRabbit caught it. Narrowing the
        // immediate retry to stale-pool codes ALTERED pre-existing behaviour rather
        // than adding to it, and it meant one timeout aborted the very poll loops that
        // opt out with `.disabled`. Any transient error still gets one immediate retry
        // after the session reset, exactly as before the ladder existed.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessions.isEmpty {
                return store.makeSession(outcomes: [.failure(URLError(.timedOut))])
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/slow"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let delays = await recorder.delays
        XCTAssertTrue(delays.isEmpty, "the compatibility retry is immediate, not backed off")
    }

    func testDisabledPolicyStillGetsTheCompatibilityTransportRetry() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessions.isEmpty {
                return store.makeSession(outcomes: [.failure(URLError(.timedOut))])
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })

        let (_, response) = try await PluginHTTPClient.data(
            for: Self.request(path: "/opted-out-transient"), retry: .disabled
        )

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200,
                       "an opted-out poll loop must survive a transient error as it did before")
    }

    func testLadderedTransportRetriesAreIdempotentOnly() async throws {
        // A POST can time out AFTER the origin processed it, so it gets the single
        // compatibility retry and no ladder.
        let post = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            post.makeSession(outcomes: [.failure(URLError(.timedOut))])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        var postRequest = Self.request(path: "/post-timeout")
        postRequest.httpMethod = "POST"
        do {
            _ = try await PluginHTTPClient.data(for: postRequest)
            XCTFail("a POST must not ride the transport ladder")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(post.sessions.flatMap(\.requestedPaths).count, 2,
                       "initial attempt plus the one compatibility retry")

        PluginHTTPClient.resetTestingHooks()
        let get = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            get.makeSession(outcomes: [.failure(URLError(.timedOut))])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        var getRequest = Self.request(path: "/get-timeout")
        getRequest.httpMethod = "GET"
        do {
            _ = try await PluginHTTPClient.data(for: getRequest)
            XCTFail("expected exhaustion")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(get.sessions.flatMap(\.requestedPaths).count,
                       PluginHTTPClient.retryMaxAttempts,
                       "a GET is safe to repeat, so it uses the whole ladder")
    }

    func testLongUploadsGetMoreTimeThanTheSharedSession() {
        // Up to 600 s the upload stays on the shared session.
        XCTAssertEqual(PluginHTTPClient.resourceTimeout(forUploadOf: 200_000), 600)
        XCTAssertEqual(PluginHTTPClient.resourceTimeout(forUploadOf: 9_600_000), 600)
        // The transfer at 256 kbit/s plus five minutes to connect and answer.
        // Two hours are about 43 MB as 48 kbit/s AAC and 230 MB as WAV.
        XCTAssertEqual(PluginHTTPClient.resourceTimeout(forUploadOf: 43_200_000), 1_650)
        XCTAssertEqual(PluginHTTPClient.resourceTimeout(forUploadOf: 230_400_000), 7_500)
    }

    func testDedicatedSessionRetriesAFailedConnection() async throws {
        // Nothing reached the provider, so a long upload tries again on a fresh
        // session with the same long timeout.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { configuration in
            if store.sessionCount == 0 {
                return store.makeSession(outcomes: [.failure(URLError(.cannotConnectToHost))], configuration: configuration)
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())], configuration: configuration)
        }

        let (_, response) = try await PluginHTTPClient.data(
            for: Self.request(path: "/large-upload"),
            resourceTimeout: 1_650
        )

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertTrue(store.sessions.allSatisfy(\.didInvalidate))
        XCTAssertEqual(store.configurations.map(\.timeoutIntervalForResource), [1_650, 1_650])
    }

    func testDedicatedSessionDoesNotRepeatAPostThatLostItsConnection() async throws {
        // The provider may already have created the job; a second POST could
        // create and bill another one.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { configuration in
            store.makeSession(outcomes: [.failure(URLError(.networkConnectionLost))], configuration: configuration)
        }
        var request = Self.request(path: "/jobs")
        request.httpBody = Data(count: 30_000_000)

        do {
            _ = try await PluginHTTPClient.data(for: request, resourceTimeout: 1_650)
            XCTFail("expected the lost connection")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
            XCTAssertTrue(error.localizedDescription.contains("30.0 MB"))
        }
        XCTAssertEqual(store.sessions.count, 1)
    }

    func testDedicatedSessionDoesNotRepeatARequestThatTimedOut() async throws {
        // After a timeout of up to hours the provider may still be transcribing;
        // sending the POST again would duplicate the work and double the wait.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { configuration in
            store.makeSession(outcomes: [.failure(URLError(.timedOut))], configuration: configuration)
        }

        do {
            _ = try await PluginHTTPClient.data(for: Self.request(path: "/long-transcription"), resourceTimeout: 1_650)
            XCTFail("expected the timeout")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        XCTAssertEqual(store.sessions.count, 1)
    }

    func testDedicatedSessionRetriesAStatusTheOriginNeverSaw() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { configuration in
            if store.sessionCount == 0 {
                return store.makeSession(outcomes: [.success(Self.statusResponse(522))], configuration: configuration)
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())], configuration: configuration)
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })

        let (_, response) = try await PluginHTTPClient.data(
            for: Self.request(path: "/large-upload"),
            resourceTimeout: 1_650
        )

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sessions.count, 2)
    }

    func testLostConnectionDuringALargeUploadNamesTheUploadSize() async throws {
        // A proxy enforcing an upload cap closes the connection mid-body, so
        // the 413 never arrives and URLSession reports -1005 (#1538).
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.failure(URLError(.networkConnectionLost))])
        }
        var request = Self.request(path: "/large-upload")
        request.httpBody = Data(count: 30_000_000)

        do {
            _ = try await PluginHTTPClient.data(for: request)
            XCTFail("expected the lost connection")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
            XCTAssertEqual(
                error.localizedDescription,
                "The connection was lost while uploading 30.0 MB. The provider may not accept uploads of this size."
            )
        }
        XCTAssertEqual(store.sessions.flatMap(\.requestedPaths).count, 2,
                       "the compatibility retry still runs")
    }

    func testLostConnectionDuringASmallUploadKeepsTheSystemMessage() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.failure(URLError(.networkConnectionLost))])
        }

        do {
            _ = try await PluginHTTPClient.data(for: Self.request(path: "/small-upload"))
            XCTFail("expected the lost connection")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
            XCTAssertEqual(error.localizedDescription, URLError(.networkConnectionLost).localizedDescription)
        }
    }

    func testDoesNotRetry503OnANonIdempotentRequest() async throws {
        // Conceded after two independent reviewers pointed at the same exposure:
        // AssemblyAIPlugin.submitTranscription POSTs job creation through the default
        // policy, so a 503 returned after the job was created would resubmit it.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.statusResponse(503)), .success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        var post = Self.request(path: "/503")
        post.httpMethod = "POST"

        let (_, response) = try await PluginHTTPClient.data(for: post)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/503"])
    }

    func testRetries503OnAnIdempotentRequest() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.statusResponse(503)), .success(Self.okResponse())])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
        var get = Self.request(path: "/503")
        get.httpMethod = "GET"

        let (_, response) = try await PluginHTTPClient.data(for: get)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/503", "/503"])
    }

    func testDoesNotRetryServerError500() async throws {
        // Deliberate exclusion: this client is shared by plugins that POST
        // side-effecting requests, and a 500 can mean the origin accepted the work
        // and then failed partway.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(500)),
                .success(Self.okResponse()),
            ])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/500"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 500)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/500"])
    }

    func testReturnsLastResponseWhenAttemptsAreExhausted() async throws {
        // Exhaustion RETURNS the real response rather than throwing, so the caller
        // still sees the status and body and renders its own error.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.statusResponse(522))])
        }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/always-503"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 522)
        XCTAssertEqual(store.sessions.first?.requestedPaths.count, PluginHTTPClient.retryMaxAttempts)
    }

    func testBackoffScheduleDoublesAcrossTheWholeLadder() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.statusResponse(522))])
        }
        let recorder = DelayRecorder()
        // jitterFraction 1.0 gives the un-jittered upper bound, which is the readable
        // thing to assert; full jitter draws uniformly below each of these.
        PluginHTTPClient.configureRetryForTesting(
            sleeper: { await recorder.record($0) },
            jitterFraction: { 1.0 }
        )

        _ = try await PluginHTTPClient.data(for: Self.request(path: "/ladder"))

        let delays = await recorder.delays
        XCTAssertEqual(
            delays,
            [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
        )
    }

    func testBackoffIsCappedAtMaxDelayBeyondTheLadder() async throws {
        // The ladder that `retryMaxAttempts` permits tops out at exactly
        // `retryMaxDelay`, so the cap is a no-op for every delay the loop actually
        // takes and the schedule test above cannot exercise it. Mutation testing
        // caught that: deleting `min(..., retryMaxDelay)` left the whole suite green.
        // This asserts the cap directly, at an attempt the current bound never
        // reaches, so the cap stays honest if that bound is ever raised.
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in }, jitterFraction: { 1.0 })
        let deadline = ContinuousClock.now + .seconds(600)

        let capped = PluginHTTPClient.backoffDelay(forAttempt: 10, deadline: deadline, retryAfter: nil)

        // Uncapped this would be 0.5s * 2^10 = 512s.
        XCTAssertEqual(capped, PluginHTTPClient.retryMaxDelay)
    }

    func testHonoursRetryAfterHeaderWithinBudget() async throws {
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(522, retryAfter: "3")),
                .success(Self.okResponse()),
            ])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/503-retry-after"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let delays = await recorder.delays
        XCTAssertEqual(delays, [.seconds(3)], "Retry-After must win over the ladder")
    }

    func testRetryAfterDecisionClassifiesAboveCeilingAsRefusal() {
        // Unit-level pin on the classifier itself: a well-formed delta-seconds one second past
        // the one-day ceiling is a refusal, not an absent header. This is what distinguishes the
        // fix from the old behaviour at the decision boundary, independent of the retry loop.
        let response = Self.statusResponse(503, retryAfter: "86401").1 as! HTTPURLResponse
        XCTAssertEqual(PluginHTTPClient.retryAfterDecision(from: response), .refusal)
    }

    func testValidRetryAfterAboveCeilingRefusesRatherThanRetryingFast() async throws {
        // Regression for the clamp bug. A well-formed Retry-After of 86401 (one second past the
        // one-day ceiling) is a refusal, not a delay. The old code collapsed it into the same nil
        // as an absent header, so a retryable status fell through to the ordinary ladder and
        // retried with the same backoff an absent header would produce, when a Retry-After that
        // large is a refusal that should stop the retries.
        //
        // The request MUST be a GET: this test exercises the isRetryableStatus ladder, and a 503
        // is retryable only for idempotent methods. With the default POST it would return without
        // retrying regardless of the fix, so the test would pass either way and pin nothing.
        // With a GET, the pre-fix code retries once at ~0.5s (two requests, one sleep); the fixed
        // code refuses (one request, no sleep). The 25s deadline is not the limiter here: a single
        // 0.5s retry fits it, so what stops the retry is the refusal, not the budget.
        var request = Self.request(path: "/refusal")
        request.httpMethod = "GET"
        request.httpBody = nil

        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [
                .success(Self.statusResponse(503, retryAfter: "86401")),
                .success(Self.okResponse()),
            ])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) }, jitterFraction: { 1.0 })

        let (_, response) = try await PluginHTTPClient.data(for: request)

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503, "must not retry past a refusal")
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/refusal"], "exactly one request")
        let delays = await recorder.delays
        XCTAssertTrue(delays.isEmpty, "must not sleep, and must not fall through to the ordinary ladder")
    }

    func testStopsWhenRetryAfterExceedsRemainingBudget() async throws {
        // Sleeping past the deadline is worse than giving up: the user is waiting.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            store.makeSession(outcomes: [.success(Self.statusResponse(522, retryAfter: "600"))])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/503-long"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 522)
        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/503-long"])
        let delays = await recorder.delays
        XCTAssertTrue(delays.isEmpty, "must not sleep at all when Retry-After overshoots")
    }

    func testFirstTransportRetryStaysImmediate() async throws {
        // Preserves the pre-existing behaviour: the usual cause is a stale pooled
        // connection, which the session reset has just fixed, so sleeping would only
        // add latency.
        let store = MockHTTPSessionStore()
        PluginHTTPClient.configureForTesting { _ in
            if store.sessions.isEmpty {
                return store.makeSession(outcomes: [.failure(URLError(.networkConnectionLost))])
            }
            return store.makeSession(outcomes: [.success(Self.okResponse())])
        }
        let recorder = DelayRecorder()
        PluginHTTPClient.configureRetryForTesting(sleeper: { await recorder.record($0) })

        let (_, response) = try await PluginHTTPClient.data(for: Self.request(path: "/transient"))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let delays = await recorder.delays
        XCTAssertTrue(delays.isEmpty, "the first transport retry must not back off")
    }

    private static func statusResponse(_ code: Int, retryAfter: String? = nil) -> (Data, URLResponse) {
        let url = URL(string: "https://example.test/status")!
        var headers: [String: String] = [:]
        if let retryAfter {
            headers["Retry-After"] = retryAfter
        }
        let response = HTTPURLResponse(
            url: url, statusCode: code, httpVersion: nil, headerFields: headers
        )!
        return (Data("status-\(code)".utf8), response)
    }

    /// Throws when the condition does not come true, so the test ends instead of hanging.
    private func waitUntil(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting until \(description)")
                throw CancellationError()
            }
            await Task.yield()
        }
    }

    private static func request(path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://example.test\(path)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.httpBody = Data("payload".utf8)
        return request
    }

    private static func okResponse() -> (Data, URLResponse) {
        let url = URL(string: "https://example.test/ok")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data("ok".utf8), response)
    }
}

private final class MockHTTPSessionStore: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var sessions: [MockHTTPSession] = []
    private(set) var configurations: [URLSessionConfiguration] = []

    var sessionCount: Int {
        lock.withLock { sessions.count }
    }

    var firstSessionHasRequests: Bool {
        lock.withLock { sessions.first }?.hasRequests ?? false
    }

    func makeSession(
        outcomes: [Result<(Data, URLResponse), Error>],
        configuration: URLSessionConfiguration? = nil,
        hangsUntilCancelled: Bool = false,
        beforeResponding: (@Sendable () -> Void)? = nil
    ) -> MockHTTPSession {
        let session = MockHTTPSession(
            outcomes: outcomes,
            hangsUntilCancelled: hangsUntilCancelled,
            beforeResponding: beforeResponding
        )
        lock.withLock {
            sessions.append(session)
            if let configuration {
                configurations.append(configuration)
            }
        }
        return session
    }
}

private final class MockHTTPSession: PluginHTTPClientSession, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [Result<(Data, URLResponse), Error>]
    private(set) var requestedPaths: [String] = []
    private(set) var requestedRequests: [URLRequest] = []
    private(set) var didInvalidate = false
    /// A `URLSession` raises an Objective-C exception here, which ends the app.
    private(set) var startedAfterInvalidation = false
    private let hangsUntilCancelled: Bool
    private let beforeResponding: (@Sendable () -> Void)?

    init(
        outcomes: [Result<(Data, URLResponse), Error>],
        hangsUntilCancelled: Bool = false,
        beforeResponding: (@Sendable () -> Void)? = nil
    ) {
        self.outcomes = outcomes
        self.hangsUntilCancelled = hangsUntilCancelled
        self.beforeResponding = beforeResponding
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let outcome = lock.withLock {
            if didInvalidate {
                startedAfterInvalidation = true
            }
            requestedRequests.append(request)
            requestedPaths.append(request.url?.path ?? "")
            if outcomes.count > 1 {
                return outcomes.removeFirst()
            }
            return outcomes.first ?? .failure(URLError(.badServerResponse))
        }

        if hangsUntilCancelled {
            try await Task.sleep(for: .seconds(60))
        }
        beforeResponding?()
        return try outcome.get()
    }

    var hasRequests: Bool {
        lock.withLock { !requestedPaths.isEmpty }
    }

    var requestCount: Int {
        lock.withLock { requestedPaths.count }
    }

    var isInvalidated: Bool {
        lock.withLock { didInvalidate }
    }

    func finishTasksAndInvalidate() {
        lock.withLock {
            didInvalidate = true
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = false

    var value: Bool {
        get { lock.withLock { storedValue } }
        set { lock.withLock { storedValue = newValue } }
    }
}

private actor DelayRecorder {
    private(set) var delays: [Duration] = []

    func record(_ delay: Duration) {
        delays.append(delay)
    }
}
