import CryptoKit
import Security
import XCTest
@_spi(Testing) import TypeWhisperPluginSDK
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import OpenAIPlugin
import os

final class OpenAIChatGPTLoginTests: XCTestCase {
    private static let planScopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"

    override func tearDown() {
        PluginHTTPClientTestHarness.reset()
        super.tearDown()
    }

    // MARK: Sign-in

    func testFirstSignInRegistersTypeWhisperAndLaterOnesReuseIt() async throws {
        let openAI = FakeOpenAI()
        let host = try PluginTestHostServices()
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        XCTAssertEqual(account.status, .signedOut)

        try await account.signIn(with: nil, openURL: openAI.browser)

        let first = try XCTUnwrap(openAI.authorizations.first)
        XCTAssertEqual(first.url.absoluteString.components(separatedBy: "?")[0], "https://auth.openai.com/api/accounts/authorize")
        XCTAssertEqual(first.items["client_id"], "dynamic_agent_client")
        XCTAssertEqual(first.items["agent_name_hint"], "TypeWhisper")
        XCTAssertEqual(first.items["scope"], Self.planScopes)
        XCTAssertEqual(first.items["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(first.items["code_challenge_method"], "S256")
        XCTAssertNil(first.items["id_token_hint"])
        XCTAssertNil(first.items["prompt"])
        let hostID = try XCTUnwrap(first.items["ext_agent_host_id"])
        XCTAssertNotNil(hostID.range(of: "^urn:uuid:[0-9a-f-]{36}$", options: .regularExpression), hostID)
        let redirectURI = try XCTUnwrap(first.items["redirect_uri"])
        XCTAssertNotNil(redirectURI.range(of: #"^http://127\.0\.0\.1:\d+/auth/callback$"#, options: .regularExpression), redirectURI)

        let exchange = try XCTUnwrap(openAI.tokenRequests.first)
        XCTAssertEqual(exchange["grant_type"], "authorization_code")
        XCTAssertEqual(exchange["client_id"], "oaiapp_1")
        XCTAssertEqual(exchange["code"], "code+1")
        XCTAssertEqual(exchange["redirect_uri"], redirectURI)
        XCTAssertEqual(exchange["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(exchange["code_verifier"].map(FakeOpenAI.challenge(for:)), first.items["code_challenge"])

        XCTAssertEqual(account.status, .connected)
        XCTAssertEqual(account.activeRegistration?.email, "user+1@example.com")
        XCTAssertGreaterThan(host.capabilitiesChangedCount, 0)
        let isRevoked = try await account.signOut()
        XCTAssertTrue(isRevoked)
        XCTAssertEqual(openAI.revocations, [["token": "refresh-1", "token_type_hint": "refresh_token", "client_id": "oaiapp_1"]])
        let afterSignOut = try Self.stored(in: host)
        XCTAssertNil(afterSignOut.credentials)
        XCTAssertEqual(afterSignOut.registrations.map(\.clientID), ["oaiapp_1"])
        XCTAssertNil(afterSignOut.registrations.first?.idToken)

        // After a restart, the same account signs in with its registration.
        let restarted = OpenAIChatGPTAccount()
        restarted.activate(host: host)
        XCTAssertEqual(restarted.status, .signedOut)
        try await restarted.signIn(with: restarted.registrations.first, openURL: openAI.browser)
        let second = try XCTUnwrap(openAI.authorizations.last)
        XCTAssertEqual(second.items["client_id"], "oaiapp_1")
        XCTAssertEqual(second.items["ext_agent_host_id"], hostID)
        XCTAssertEqual(second.items["login_hint"], "user+1@example.com")
        XCTAssertNil(second.items["agent_name_hint"])
        XCTAssertNil(second.items["id_token_hint"])
        XCTAssertNotEqual(second.items["state"], first.items["state"])
        XCTAssertNotEqual(second.items["nonce"], first.items["nonce"])
        XCTAssertEqual(restarted.status, .connected)
        XCTAssertEqual(restarted.registrations.count, 1)
    }

    func testAnotherAccountKeepsTheFirstRegistration() async throws {
        let openAI = FakeOpenAI()
        let host = try PluginTestHostServices()
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        try await account.signIn(with: nil, openURL: openAI.browser)

        openAI.configure { $0.clientID = "oaiapp_2"; $0.subject = "user-2"; $0.email = "two@example.com" }
        try await account.signIn(with: nil, openURL: openAI.browser)
        XCTAssertEqual(account.registrations.map(\.clientID), ["oaiapp_2", "oaiapp_1"])
        XCTAssertEqual(account.activeRegistration?.clientID, "oaiapp_2")

        XCTAssertEqual(account.registrations.map(\.name), ["two@example.com", "user+1@example.com"])

        // The user picks the second account although the first one was chosen in TypeWhisper.
        openAI.configure { $0.callbackClientID = .omitted }
        do {
            try await account.signIn(with: account.registrations.last, openURL: openAI.browser)
            XCTFail("Expected the other account to be rejected")
        } catch OpenAIChatGPTError.differentAccount {}
        XCTAssertEqual(account.activeRegistration?.clientID, "oaiapp_2")
        XCTAssertEqual(account.status, .connected)
    }

    func testSignInRejectsWhatWasNotIssuedForIt() async throws {
        let cases: [(name: String, change: (inout FakeOpenAI.Behavior) -> Void)] = [
            ("nonce", { $0.claims["nonce"] = "other" }),
            ("audience", { $0.claims["aud"] = "oaiapp_other" }),
            ("several audiences", { $0.claims["aud"] = ["oaiapp_1", "oaiapp_other"] }),
            ("issuer", { $0.claims["iss"] = "https://auth.example.com" }),
            ("expiry", { $0.claims["exp"] = Date().addingTimeInterval(-120).timeIntervalSince1970 }),
            ("signature", { $0.signsWithOtherKey = true }),
            ("algorithm", { $0.algorithm = "none" }),
            ("no client ID", { $0.callbackClientID = .omitted }),
            ("placeholder client ID", { $0.callbackClientID = .value("dynamic_agent_client") }),
            ("callback issuer", { $0.callbackIssuer = "https://auth.example.com" }),
            ("used code", { $0.tokenError = (400, #"{"error":"invalid_grant"}"#) }),
        ]
        for (name, change) in cases {
            let openAI = FakeOpenAI()
            openAI.configure(change)
            let host = try PluginTestHostServices()
            let account = OpenAIChatGPTAccount()
            account.activate(host: host)
            do {
                try await account.signIn(with: nil, openURL: openAI.browser)
                XCTFail("Expected the sign-in to fail: \(name)")
            } catch OpenAIChatGPTError.signInFailed {}
            XCTAssertEqual(account.status, .signedOut, name)
            XCTAssertNil(try Self.stored(in: host).credentials, name)
            XCTAssertEqual(account.registrations, [], name)
        }
    }

    func testUnfinishedRegistrationIsContinued() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.tokenError = (503, "") }
        let host = try PluginTestHostServices()
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        func signIn(expecting expected: OpenAIChatGPTError?) async throws {
            do {
                try await account.signIn(with: nil, openURL: openAI.browser)
                XCTAssertNil(expected)
            } catch let error as OpenAIChatGPTError {
                XCTAssertEqual(error, expected)
            }
        }

        try await signIn(expecting: .temporarilyUnavailable)
        XCTAssertEqual(try Self.stored(in: host).pendingClientID, "oaiapp_1")

        // OpenAI removed the registration, so the next attempt starts a new one.
        openAI.configure { $0.tokenError = (401, #"{"error":"invalid_client"}"#) }
        try await signIn(expecting: .signInFailed)
        XCTAssertEqual(openAI.authorizations.last?.items["client_id"], "oaiapp_1")
        XCTAssertNil(openAI.authorizations.last?.items["agent_name_hint"])
        XCTAssertNil(try Self.stored(in: host).pendingClientID)

        openAI.configure { $0.tokenError = nil }
        try await signIn(expecting: nil)
        XCTAssertEqual(openAI.authorizations.last?.items["client_id"], "dynamic_agent_client")
        XCTAssertNil(try Self.stored(in: host).pendingClientID)
        XCTAssertEqual(account.status, .connected)
    }

    func testDeclinedConnectionAndDeclinedPlanUsage() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.callbackError = "access_denied" }
        let account = OpenAIChatGPTAccount()
        account.activate(host: try PluginTestHostServices())
        do {
            try await account.signIn(with: nil, openURL: openAI.browser)
            XCTFail("Expected the declined sign-in to fail")
        } catch OpenAIChatGPTError.accessDenied {}
        XCTAssertTrue(openAI.tokenRequests.isEmpty)

        // Signed in, but without permission to use the plan.
        openAI.configure { $0.callbackError = nil; $0.scope = "openid profile email" }
        try await account.signIn(with: nil, openURL: openAI.browser)
        XCTAssertEqual(account.status, .planUsageNotAllowed)
        do {
            _ = try await account.accessToken()
            XCTFail("Expected no token without the permission")
        } catch OpenAIChatGPTError.planUsageNotAllowed {}

        openAI.configure { $0.scope = Self.planScopes }
        try await account.signIn(with: account.activeRegistration, asksForConsent: true, openURL: openAI.browser)
        let items = try XCTUnwrap(openAI.authorizations.last?.items)
        XCTAssertEqual(items["prompt"], "consent")
        XCTAssertEqual(items["client_id"], "oaiapp_1")
        XCTAssertEqual(items["scope"], Self.planScopes)
        XCTAssertNotNil(items["id_token_hint"])
        XCTAssertEqual(account.status, .connected)
    }

    func testCancelledSignInEnds() async throws {
        let openAI = FakeOpenAI()
        let account = OpenAIChatGPTAccount()
        account.activate(host: try PluginTestHostServices())
        do {
            try await account.signIn(with: nil) { _ in Task { await account.cancelSignIn() } }
            XCTFail("Expected the sign-in to be cancelled")
        } catch is CancellationError {}
        XCTAssertTrue(openAI.tokenRequests.isEmpty)
        XCTAssertEqual(account.status, .signedOut)
    }

    func testCancellingAfterTheCallbackDoesNotSignIn() async throws {
        for tokenError in [nil, (status: 503, body: "")] {
            let openAI = FakeOpenAI()
            openAI.configure { $0.tokenDelay = .milliseconds(300); $0.tokenError = tokenError }
            let host = try PluginTestHostServices()
            let account = OpenAIChatGPTAccount()
            account.activate(host: host)
            let signIn = Task { try await account.signIn(with: nil, openURL: openAI.browser) }
            while openAI.tokenRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            await account.cancelSignIn()
            do {
                try await signIn.value
                XCTFail("Expected the sign-in to be cancelled")
            } catch is CancellationError {}
            XCTAssertEqual(account.status, .signedOut)

            let restarted = OpenAIChatGPTAccount()
            restarted.activate(host: host)
            XCTAssertEqual(restarted.status, .signedOut)
        }
    }

    func testCancellingJustBeforeTheTokensAreStoredDoesNotSignIn() async throws {
        let openAI = FakeOpenAI()
        let host = try PluginTestHostServices()
        let clockReads = OSAllocatedUnfairLock(initialState: 0)
        let holder = OSAllocatedUnfairLock<OpenAIChatGPTAccount?>(uncheckedState: nil)
        let account = OpenAIChatGPTAccount(now: {
            // The first time is for the ID token, the second one for the tokens about to be stored.
            if clockReads.withLock({ $0 += 1; return $0 }) == 2, let account = holder.withLockUnchecked({ $0 }) {
                let isCancelled = DispatchSemaphore(value: 0)
                Task.detached {
                    await account.cancelSignIn()
                    isCancelled.signal()
                }
                isCancelled.wait()
            }
            return Date()
        })
        holder.withLockUnchecked { $0 = account }
        defer { holder.withLockUnchecked { $0 = nil } }
        account.activate(host: host)
        do {
            try await account.signIn(with: nil, openURL: openAI.browser)
            XCTFail("Expected the sign-in to be cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(clockReads.withLock { $0 }, 2)
        XCTAssertEqual(account.status, .signedOut)
        XCTAssertNil(try Self.stored(in: host).credentials)
    }

    func testEarlierCodexLoginIsRemovedAndExplained() throws {
        let openAI = FakeOpenAI()
        let host = try PluginTestHostServices(
            defaults: [
                "authMode": "chatgpt",
                "oauthAccountID": "account-123",
                "oauthPlanType": "plus",
                "oauthExpiresAt": Date().addingTimeInterval(3_600),
            ],
            secrets: ["oauth-access-token": "old", "oauth-refresh-token": "old", "oauth-id-token": "old"]
        )
        let plugin = makeOpenAIPlugin()
        plugin.activate(host: host)

        XCTAssertFalse(plugin.isAvailable)
        XCTAssertEqual(plugin.chatGPT.status, .signInChanged)
        XCTAssertEqual(
            plugin.authStatus(for: .llm).unavailableReason,
            OpenAIChatGPTError.signInChanged.localizedDescription
        )
        for key in ["oauth-access-token", "oauth-refresh-token", "oauth-id-token"] {
            XCTAssertTrue((host.loadSecret(key: key) ?? "").isEmpty, key)
        }
        for key in ["oauthAccountID", "oauthPlanType", "oauthExpiresAt"] {
            XCTAssertNil(host.userDefault(forKey: key), key)
        }
        XCTAssertTrue(openAI.requests.isEmpty, "An imported login still belongs to Codex, so it is not revoked")

        // The hint stays until the user signs in.
        let restarted = makeOpenAIPlugin()
        restarted.activate(host: host)
        XCTAssertEqual(restarted.chatGPT.status, .signInChanged)
    }

    func testEarlierCodexLoginIsDeletedLaterWhenTheKeychainRefuses() throws {
        let host = try PluginTestHostServices(
            defaults: ["authMode": "chatgpt", "oauthExpiresAt": Date()],
            secrets: ["oauth-refresh-token": "old"]
        )
        host.storeSecretError = CocoaError(.fileWriteUnknown)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        XCTAssertEqual(account.status, .signInChanged)
        XCTAssertEqual(host.loadSecret(key: "oauth-refresh-token"), "old")

        host.storeSecretError = nil
        OpenAIChatGPTAccount().activate(host: host)
        XCTAssertEqual(host.loadSecret(key: "oauth-refresh-token"), "")
        XCTAssertNil(host.userDefault(forKey: "oauthExpiresAt"))
    }

    func testWorkspacesOfOneAccountAreNumbered() async throws {
        let openAI = FakeOpenAI()
        let host = try Self.signedInHost(expiresIn: 3_600)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)

        openAI.configure { $0.email = "user@example.com"; $0.clientID = "oaiapp_2" }
        try await account.signIn(with: nil, openURL: openAI.browser)
        openAI.configure { $0.clientID = "oaiapp_3" }
        try await account.signIn(with: nil, openURL: openAI.browser)
        XCTAssertEqual(account.registrations.map(\.name), ["user@example.com #3", "user@example.com #2", "user@example.com"])

        // Signing in again changes the order, not the names.
        for clientID in ["oaiapp_1", "oaiapp_2"] {
            try await account.signIn(with: account.registrations.first { $0.clientID == clientID }, openURL: openAI.browser)
        }
        let restarted = OpenAIChatGPTAccount()
        restarted.activate(host: host)
        XCTAssertEqual(restarted.registrations.map(\.clientID), ["oaiapp_2", "oaiapp_1", "oaiapp_3"])
        XCTAssertEqual(restarted.registrations.map(\.name), ["user@example.com #2", "user@example.com", "user@example.com #3"])
    }

    // MARK: Tokens

    func testRequestsAtTheSameTimeShareOneRenewal() async throws {
        let openAI = FakeOpenAI()
        let host = try Self.signedInHost(expiresIn: 30)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)

        let tokens = try await withThrowingTaskGroup(of: OpenAIChatGPTAccount.AccessToken.self) { group in
            for _ in 0..<8 { group.addTask { try await account.accessToken() } }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        XCTAssertEqual(tokens, Array(repeating: .init(value: "access-1", clientID: "oaiapp_1"), count: 8))
        XCTAssertEqual(openAI.tokenRequests, [[
            "grant_type": "refresh_token",
            "client_id": "oaiapp_1",
            "refresh_token": "saved+refresh",
            "resource": "https://api.openai.com/v1",
        ]])
        let credentials = try XCTUnwrap(try Self.stored(in: host).credentials)
        XCTAssertEqual(credentials.refreshToken, "refresh-1")
        XCTAssertGreaterThan(credentials.expiresAt.timeIntervalSinceNow, 3_500)
        // The new token is used until it is about to expire.
        _ = try await account.accessToken()
        XCTAssertEqual(openAI.tokenRequests.count, 1)
    }

    func testOnlyAFinalAnswerEndsTheSignIn() async throws {
        for (error, status, registrationCount) in [
            ((503, ""), OpenAIChatGPTAccount.Status.connected, 1),
            ((400, #"{"error":"temporarily_unavailable"}"#), .connected, 1),
            ((400, #"{"error":"invalid_grant"}"#), .signInEnded, 1),
            ((401, #"{"error":{"code":"refresh_token_reused","message":"Used"}}"#), .signInEnded, 1),
            ((401, #"{"error":"invalid_client"}"#), .signInEnded, 0),
        ] {
            let openAI = FakeOpenAI()
            openAI.configure { $0.tokenError = error }
            let host = try Self.signedInHost(expiresIn: -10)
            let account = OpenAIChatGPTAccount()
            account.activate(host: host)
            do {
                _ = try await account.accessToken()
                XCTFail("Expected the renewal to fail: \(error)")
            } catch let failure as OpenAIChatGPTError {
                XCTAssertEqual(failure, status == .connected ? .temporarilyUnavailable : .signInEnded, "\(error)")
            }
            XCTAssertEqual(openAI.tokenRequests.count, 1, "A refresh token works once: \(error)")

            let restarted = OpenAIChatGPTAccount()
            restarted.activate(host: host)
            XCTAssertEqual(restarted.status, status, "\(error)")
            XCTAssertEqual(restarted.registrations.count, registrationCount, "\(error)")
        }
    }

    func testSignOutDuringARenewalRevokesTheNewToken() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.tokenDelay = .milliseconds(200) }
        let host = try Self.signedInHost(expiresIn: -10)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        let request = Task { try await account.accessToken() }
        while openAI.tokenRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        openAI.configure { $0.revocationStatus = 400 }
        let isRevoked = try await account.signOut()

        XCTAssertFalse(isRevoked)
        _ = try await request.value
        XCTAssertEqual(openAI.revocations.map { $0["token"] }, ["refresh-1"])
        XCTAssertNil(try Self.stored(in: host).credentials)
        XCTAssertEqual(account.status, .signedOut)
    }

    func testARenewalIsSavedAfterThePluginWasTurnedOff() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.tokenDelay = .milliseconds(200) }
        let host = try Self.signedInHost(expiresIn: -10)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        let request = Task { try await account.accessToken() }
        while openAI.tokenRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        account.deactivate()
        _ = try await request.value
        XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, "refresh-1")

        // A renewal that starts now could not be saved.
        do {
            _ = try await account.accessToken(replacing: .init(value: "access-1", clientID: "oaiapp_1"))
            XCTFail("Expected no renewal while the plugin is turned off")
        } catch OpenAIChatGPTError.notSignedIn {}
        XCTAssertEqual(openAI.tokenRequests.count, 1)
    }

    func testTurningThePluginOffAndOnDuringARenewalKeepsTheNewestLogin() async throws {
        XCTAssertTrue(OpenAIPlugin().chatGPT === OpenAIPlugin().chatGPT, "Every instance has to know about the renewal")

        for signsOut in [false, true] {
            let openAI = FakeOpenAI()
            openAI.configure { $0.tokenDelay = .milliseconds(200) }
            let host = try Self.signedInHost(expiresIn: -10)
            let account = OpenAIChatGPTAccount()
            account.activate(host: host)
            let request = Task { try await account.accessToken() }
            while openAI.tokenRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

            account.deactivate()
            account.activate(host: host)
            if signsOut {
                _ = try await account.signOut()
            } else {
                let token = try await account.accessToken()
                XCTAssertEqual(token.value, "access-1")
            }
            _ = try await request.value
            XCTAssertEqual(openAI.tokenRequests.count, 1)
            XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, signsOut ? nil : "refresh-1")
        }
    }

    func testARenewalThatWasNotSavedIsKnownWhenThePluginIsTurnedOnAgain() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.tokenDelay = .milliseconds(200) }
        let host = try Self.signedInHost(expiresIn: -10)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        let request = Task { try await account.accessToken() }
        while openAI.tokenRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        account.deactivate()
        host.storeSecretError = CocoaError(.fileWriteUnknown)
        _ = try await request.value
        XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, "saved+refresh")

        host.storeSecretError = nil
        account.activate(host: host)
        let token = try await account.accessToken()
        XCTAssertEqual(token.value, "access-1")
        XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, "refresh-1")
        XCTAssertEqual(openAI.tokenRequests.count, 1)
    }

    func testARenewalDoesNotBringTheLoginBackAfterThePluginWasUninstalled() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.tokenDelay = .milliseconds(200) }
        let host = try Self.signedInHost(expiresIn: -10)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        let request = Task { try await account.accessToken() }
        while openAI.tokenRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        account.deactivate()
        try host.storeSecret(key: OpenAIChatGPTAccount.storageKey, value: "")
        _ = try await request.value
        XCTAssertEqual(host.loadSecret(key: OpenAIChatGPTAccount.storageKey) ?? "", "")

        account.activate(host: host)
        XCTAssertEqual(account.status, .signedOut)
    }

    @MainActor
    func testARenewalIsNotSavedWhileThePluginIsBeingUninstalled() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.tokenDelay = .milliseconds(300) }
        let host = try Self.signedInHost(expiresIn: -10)
        let hasNewTokens = DispatchSemaphore(value: 0)
        let account = OpenAIChatGPTAccount(now: {
            // Read for the last time when the new tokens are there, right before they are saved.
            if !openAI.tokenRequests.isEmpty { hasNewTokens.signal() }
            return Date()
        })
        account.activate(host: host)
        let request = Task.detached { try await account.accessToken() }
        while openAI.tokenRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        // The app does this in one step on the main thread. Here the renewal ends in the middle of it.
        func uninstall() throws {
            account.deactivate()
            XCTAssertEqual(hasNewTokens.wait(timeout: .now() + 10), .success)
            // Time for a save that does not wait for the main thread. It would be found here.
            Thread.sleep(forTimeInterval: 0.1)
            XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, "saved+refresh")
            try host.storeSecret(key: OpenAIChatGPTAccount.storageKey, value: "")
        }
        try uninstall()
        let token = try await request.value
        XCTAssertEqual(token.value, "access-1")
        XCTAssertEqual(host.loadSecret(key: OpenAIChatGPTAccount.storageKey), "")
    }

    @MainActor
    func testTurningThePluginOffWaitsForASaveInProgress() async throws {
        let host = try Self.signedInHost(expiresIn: 3_600)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        let isSaving = DispatchSemaphore(value: 0)
        host.willStoreSecret = {
            isSaving.signal()
            // Time to uninstall the plugin before the save is done.
            Thread.sleep(forTimeInterval: 0.2)
        }
        let save = Task.detached {
            account.planUsageWasRefused(for: .init(value: "saved-access", clientID: "oaiapp_1"))
        }

        func uninstall() throws {
            XCTAssertEqual(isSaving.wait(timeout: .now() + 10), .success)
            host.willStoreSecret = nil
            account.deactivate()
            try host.storeSecret(key: OpenAIChatGPTAccount.storageKey, value: "")
        }
        try uninstall()
        await save.value
        XCTAssertEqual(host.loadSecret(key: OpenAIChatGPTAccount.storageKey), "")
    }

    func testALoginThatWasNeitherSavedNorKeptDoesNotComeBack() async throws {
        let openAI = FakeOpenAI()
        let host = try Self.signedInHost(expiresIn: -10)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        // The app deletes an item before it writes the new one.
        try host.storeSecret(key: OpenAIChatGPTAccount.storageKey, value: "")
        host.storeSecretError = CocoaError(.fileWriteUnknown)
        _ = try await account.accessToken()
        account.deactivate()

        host.storeSecretError = nil
        account.activate(host: host)
        XCTAssertEqual(account.status, .signedOut)
        XCTAssertEqual(host.loadSecret(key: OpenAIChatGPTAccount.storageKey), "")
        XCTAssertEqual(openAI.tokenRequests.count, 1)
    }

    func testARenewalIsKeptWhenPlanUsageIsRefusedMeanwhile() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.tokenDelay = .milliseconds(200) }
        let host = try Self.signedInHost(expiresIn: 30)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        let request = Task { try await account.accessToken() }
        while openAI.tokenRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        account.planUsageWasRefused(for: .init(value: "saved-access", clientID: "oaiapp_1"))
        XCTAssertEqual(account.status, .planUsageNotAllowed)

        let token = try await request.value
        XCTAssertEqual(token.value, "access-1")
        XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, "refresh-1")
        // The new token may use the plan, and the app hears about both changes.
        XCTAssertEqual(account.status, .connected)
        XCTAssertEqual(host.capabilitiesChangedCount, 2)
    }

    func testSignOutThatCannotDeleteTheTokensCanBeRepeated() async throws {
        let openAI = FakeOpenAI()
        let host = try Self.signedInHost(expiresIn: 3_600)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        host.storeSecretError = CocoaError(.fileWriteUnknown)
        do {
            _ = try await account.signOut()
            XCTFail("Expected the sign-out to fail")
        } catch OpenAIChatGPTError.signOutFailed {}
        XCTAssertEqual(account.status, .connected)
        XCTAssertTrue(openAI.revocations.isEmpty)

        host.storeSecretError = nil
        let isRevoked = try await account.signOut()
        XCTAssertTrue(isRevoked)
        XCTAssertEqual(account.status, .signedOut)
        XCTAssertNil(try Self.stored(in: host).credentials)
    }

    func testFailedSignOutPutsTheTokensBackIntoTheKeychain() async throws {
        let openAI = FakeOpenAI()
        let host = try Self.signedInHost(expiresIn: 3_600)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        // The app deletes an item before it writes the new one.
        try host.storeSecret(key: OpenAIChatGPTAccount.storageKey, value: "")
        host.storeSecretError = CocoaError(.fileWriteUnknown)
        do {
            _ = try await account.signOut()
            XCTFail("Expected the sign-out to fail")
        } catch OpenAIChatGPTError.signOutFailed {}

        host.storeSecretError = nil
        let token = try await account.accessToken()
        XCTAssertEqual(token.value, "saved-access")
        XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, "saved+refresh")
        XCTAssertTrue(openAI.tokenRequests.isEmpty)
    }

    func testRenewedTokensAreSavedOnceTheKeychainTakesThem() async throws {
        let openAI = FakeOpenAI()
        let host = try Self.signedInHost(expiresIn: -10)
        let account = OpenAIChatGPTAccount()
        account.activate(host: host)
        host.storeSecretError = CocoaError(.fileWriteUnknown)
        let token = try await account.accessToken()
        XCTAssertEqual(token.value, "access-1")
        XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, "saved+refresh")

        host.storeSecretError = nil
        let next = try await account.accessToken()
        XCTAssertEqual(next, token)
        XCTAssertEqual(try Self.stored(in: host).credentials?.refreshToken, "refresh-1")
        XCTAssertEqual(openAI.tokenRequests.count, 1)
    }

    func testARequestDoesNotMoveOnToAnotherAccount() async throws {
        let openAI = FakeOpenAI()
        let account = OpenAIChatGPTAccount()
        account.activate(host: try Self.signedInHost(expiresIn: 3_600))
        let first = try await account.accessToken()

        openAI.configure { $0.clientID = "oaiapp_2"; $0.subject = "user-2" }
        try await account.signIn(with: nil, openURL: openAI.browser)
        do {
            _ = try await account.accessToken(replacing: first)
            XCTFail("Expected no token of the other account")
        } catch OpenAIChatGPTError.signInEnded {}
        let second = try await account.accessToken()
        XCTAssertEqual(second.clientID, "oaiapp_2")
    }

    // MARK: Requests

    func testPromptUsesThePublicResponsesAPI() async throws {
        let openAI = FakeOpenAI()
        let plugin = makeOpenAIPlugin()
        plugin.activate(host: try Self.signedInHost(expiresIn: 3_600, defaults: ["selectedLLMModel": "gpt-5.6-sol", "reasoningEffort": "low"]))
        XCTAssertEqual(plugin.usesPersonalLLMPlan(), true)

        let result = try await plugin.process(systemPrompt: "Fix grammar", userText: "hello", model: nil, effort: "high")

        XCTAssertEqual(result, "Hello there.")
        let request = try XCTUnwrap(openAI.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer saved-access")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        // Everything else, such as a temperature, is rejected with the plan.
        XCTAssertEqual(Set(body.keys), ["model", "instructions", "input", "store", "stream", "reasoning"])
        XCTAssertEqual(body["model"] as? String, "gpt-5.6-sol")
        XCTAssertEqual(body["instructions"] as? String, "Fix grammar")
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual((body["reasoning"] as? [String: String]), ["effort": "high"])
    }

    func testPromptOfAnotherProgramDoesNotReachThePlan() async throws {
        let openAI = FakeOpenAI()
        let plugin = makeOpenAIPlugin()
        plugin.activate(host: try Self.signedInHost(expiresIn: 3_600))
        do {
            _ = try await PluginLLMRequestOrigin.$isOtherProgram.withValue(true) {
                try await plugin.process(systemPrompt: "", userText: "hello", model: nil)
            }
            XCTFail("Expected the plan to be refused")
        } catch is PluginPersonalPlanRefusal {}
        XCTAssertTrue(openAI.requests.isEmpty)
    }

    func testRejectedTokenIsRenewedOnce() async throws {
        let openAI = FakeOpenAI()
        openAI.configure { $0.rejectedAccessTokens = ["saved-access"] }
        let plugin = makeOpenAIPlugin()
        plugin.activate(host: try Self.signedInHost(expiresIn: 3_600))
        let result = try await plugin.process(systemPrompt: "", userText: "hello", model: nil)
        XCTAssertEqual(result, "Hello there.")
        XCTAssertEqual(openAI.requests.map { $0.url?.lastPathComponent }, ["responses", "token", "responses"])

        openAI.configure { $0.rejectedAccessTokens = ["access-1", "access-2"] }
        do {
            _ = try await plugin.process(systemPrompt: "", userText: "hello", model: nil)
            XCTFail("Expected the request to fail")
        } catch OpenAIChatGPTError.signInEnded {}
        XCTAssertEqual(openAI.requests.count, 6)
    }

    func testRefusedPlanUsageCanBeAllowedAgain() async throws {
        let openAI = FakeOpenAI()
        let refusal = #"{"error":{"code":"chatpass_v2_scope_not_authorized","message":"Not allowed"}}"#
        openAI.configure { $0.reply = (403, refusal); $0.models = (403, refusal) }

        let host = try Self.signedInHost(expiresIn: 3_600)
        let plugin = makeOpenAIPlugin()
        plugin.activate(host: host)
        do {
            _ = try await plugin.process(systemPrompt: "", userText: "hello", model: nil)
            XCTFail("Expected the request to be refused")
        } catch OpenAIChatGPTError.planUsageNotAllowed {}
        XCTAssertEqual(plugin.chatGPT.status, .planUsageNotAllowed)
        XCTAssertFalse(plugin.isAvailable)
        let restarted = OpenAIChatGPTAccount()
        restarted.activate(host: host)
        XCTAssertEqual(restarted.status, .planUsageNotAllowed)

        try await plugin.chatGPT.signIn(with: plugin.chatGPT.activeRegistration, asksForConsent: true, openURL: openAI.browser)
        XCTAssertEqual(plugin.chatGPT.status, .connected)
        // A late answer to a request from before does not count anymore.
        plugin.chatGPT.planUsageWasRefused(for: .init(value: "saved-access", clientID: "oaiapp_1"))
        XCTAssertEqual(plugin.chatGPT.status, .connected)

        // The model list finds out as well.
        _ = await plugin.refreshAvailableLLMModels()
        XCTAssertEqual(plugin.chatGPT.status, .planUsageNotAllowed)
    }

    func testUsageLimitIsShownUntilARequestWorksAgain() async throws {
        let openAI = FakeOpenAI()
        let limit = #"{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"Limit"}}"#
        openAI.configure { $0.reply = (429, limit) }
        let plugin = makeOpenAIPlugin()
        plugin.activate(host: try Self.signedInHost(expiresIn: 3_600))
        do {
            _ = try await plugin.process(systemPrompt: "", userText: "hello", model: nil)
            XCTFail("Expected the limit to end the request")
        } catch OpenAIChatGPTError.usageLimitReached {}
        XCTAssertTrue(plugin.chatGPT.isUsageLimitReached)

        openAI.configure { $0.reply = FakeOpenAI.Behavior().reply }
        _ = try await plugin.process(systemPrompt: "", userText: "hello", model: nil)
        XCTAssertFalse(plugin.chatGPT.isUsageLimitReached)

        // A late answer to a request of the account used before.
        openAI.configure { $0.clientID = "oaiapp_2"; $0.subject = "user-2" }
        try await plugin.chatGPT.signIn(with: nil, openURL: openAI.browser)
        plugin.chatGPT.setUsageLimitReached(true, for: .init(value: "saved-access", clientID: "oaiapp_1"))
        XCTAssertFalse(plugin.chatGPT.isUsageLimitReached)
    }

    func testOnlyACompletedReplyCounts() throws {
        func text(_ events: String...) throws -> String {
            try OpenAIChatGPTReply.text(fromEventStream: Data(events.map { "event: x\ndata: \($0)\n\n" }.joined().utf8))
        }
        let delta = "{\"type\":\"response.output_text.delta\",\"delta\":\" One\u{2028}two \"}"
        XCTAssertEqual(try text(delta, #"{"type":"response.completed","response":{}}"#), "One\u{2028}two")
        XCTAssertEqual(
            try text(#"{"type":"response.completed","response":{"output":[{"content":[{"type":"output_text","text":"Done"}]}]}}"#),
            "Done"
        )
        // A damaged event may have carried a part of the text, but the last event has all of it.
        XCTAssertEqual(
            try text(delta, "{", #"{"type":"response.completed","response":{"output":[{"content":[{"type":"output_text","text":"One two three"}]}]}}"#),
            "One two three"
        )
        for (events, expected) in [
            ([delta], OpenAIChatGPTError.replyInterrupted),
            ([delta, #"{"type":"response.output_text.delta","delta":" thr"#, #"{"type":"response.completed","response":{}}"#], .replyInterrupted),
            ([delta, "{", #"{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#], .usageLimitReached),
            ([delta, #"{"type":"response.incomplete","response":{"status":"incomplete"}}"#], .replyInterrupted),
            ([delta, #"{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#], .usageLimitReached),
            ([#"{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_unavailable"}}}"#], .temporarilyUnavailable),
        ] {
            XCTAssertThrowsError(try OpenAIChatGPTReply.text(fromEventStream: Data(events.map { "data: \($0)\n\n" }.joined().utf8))) {
                XCTAssertEqual($0 as? OpenAIChatGPTError, expected)
            }
        }
        XCTAssertThrowsError(try text(#"{"type":"error","code":"server_error","message":"Broken"}"#)) {
            XCTAssertEqual($0.localizedDescription, "API error: Broken")
        }
    }

    func testRejectedRequestsNameTheReason() {
        func message(_ status: Int, _ body: String) -> String {
            OpenAIChatGPTReply.error(from: Data(body.utf8), statusCode: status).localizedDescription
        }
        for (status, code, expected) in [
            (403, "subscription_sharing_user_not_eligible", OpenAIChatGPTError.planUsageNotEligible),
            (403, "chatpass_v2_scope_not_authorized", .planUsageNotAllowed),
            (503, "subscription_sharing_user_unavailable", .temporarilyUnavailable),
            (401, "subscription_sharing_invalid_user", .signInEnded),
        ] {
            XCTAssertEqual(message(status, #"{"error":{"code":"\#(code)"}}"#), expected.localizedDescription, code)
        }
        XCTAssertEqual(message(503, #"{"detail":"Off"}"#), OpenAIChatGPTError.temporarilyUnavailable.localizedDescription)
        XCTAssertEqual(message(403, #"{"detail":"Region not supported"}"#), "API error: Region not supported")
        XCTAssertEqual(
            message(400, #"{"error":{"code":"subscription_sharing_unsupported_capability","message":"Unsupported model"}}"#),
            "API error: Unsupported model"
        )
        XCTAssertEqual(message(429, "{}"), PluginChatError.rateLimited.localizedDescription)
        XCTAssertEqual(message(500, "oops"), "API error: HTTP 500")
    }

    // MARK: Helpers

    static func signedInHost(
        expiresIn: TimeInterval,
        clientID: String = "oaiapp_1",
        defaults: [String: Any] = [:]
    ) throws -> PluginTestHostServices {
        let stored = OpenAIChatGPTAccount.Stored(
            hostID: "urn:uuid:00000000-0000-4000-8000-000000000000",
            registrations: [.init(clientID: clientID, subject: "user-1", email: "user@example.com", idToken: "saved-id")],
            credentials: .init(
                clientID: clientID,
                accessToken: "saved-access",
                refreshToken: "saved+refresh",
                scopes: planScopes.components(separatedBy: " "),
                expiresAt: Date().addingTimeInterval(expiresIn)
            )
        )
        return try PluginTestHostServices(
            defaults: ["authMode": "chatgpt"].merging(defaults) { $1 },
            secrets: [OpenAIChatGPTAccount.storageKey: String(decoding: JSONEncoder().encode(stored), as: UTF8.self)]
        )
    }

    private static func stored(in host: PluginTestHostServices) throws -> OpenAIChatGPTAccount.Stored {
        try JSONDecoder().decode(
            OpenAIChatGPTAccount.Stored.self,
            from: Data(XCTUnwrap(host.loadSecret(key: OpenAIChatGPTAccount.storageKey)).utf8)
        )
    }
}

/// OpenAI's side of the sign-in, and the browser that shows it. The callback goes through a real
/// connection to the plugin's port, and the ID tokens are really signed.
private final class FakeOpenAI: PluginHTTPClientSession, @unchecked Sendable {
    enum CallbackClientID {
        case issued
        case omitted
        case value(String)
    }

    struct Behavior {
        var clientID = "oaiapp_1"
        var subject = "user-1"
        var email = "user+1@example.com"
        var scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
        var callbackClientID = CallbackClientID.issued
        var callbackIssuer = "https://auth.openai.com"
        var callbackError: String?
        var claims: [String: Any] = [:]
        var algorithm = "RS256"
        var signsWithOtherKey = false
        var tokenError: (status: Int, body: String)?
        var tokenDelay: Duration?
        var revocationStatus = 200
        var rejectedAccessTokens: Set<String> = []
        var models = (status: 200, body: #"{"models":[]}"#)
        var reply = (status: 200, body: """
        data: {"type":"response.output_text.delta","delta":"Hello "}

        data: {"type":"response.output_text.delta","delta":"there."}

        data: {"type":"response.completed","response":{"status":"completed"}}


        """)
    }

    struct Authorization: Sendable {
        let url: URL
        let items: [String: String]
    }

    private struct State {
        var behavior = Behavior()
        var authorizations: [Authorization] = []
        var requests: [URLRequest] = []
        var issuedTokens = 0
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    // Keys do not change, so they can be used from any thread.
    nonisolated(unsafe) private static let key = makeKey()
    nonisolated(unsafe) private static let otherKey = makeKey()

    init() {
        PluginHTTPClient.configureForTesting { _ in self }
        PluginHTTPClient.configureRetryForTesting(sleeper: { _ in })
    }

    func configure(_ change: (inout Behavior) -> Void) {
        state.withLockUnchecked { change(&$0.behavior) }
    }

    var authorizations: [Authorization] { state.withLockUnchecked { $0.authorizations } }
    var requests: [URLRequest] { state.withLockUnchecked { $0.requests } }
    var tokenRequests: [[String: String]] { forms(to: "https://auth.openai.com/api/accounts/oauth/token") }
    var revocations: [[String: String]] { forms(to: "https://auth.openai.com/api/accounts/oauth/revoke") }

    private func forms(to url: String) -> [[String: String]] {
        requests.filter { $0.url?.absoluteString == url }.map {
            Self.items(in: String(decoding: $0.httpBody ?? Data(), as: UTF8.self))
        }
    }

    /// Decodes like a server: a "+" is a space.
    private static func items(in query: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: query.split(separator: "&").map { item in
            let parts = item.split(separator: "=", maxSplits: 1).map {
                $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding!
            }
            return (parts[0], parts[1])
        })
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    // MARK: Browser

    /// The user signs in and allows what TypeWhisper asks for.
    @Sendable func browser(_ url: URL) {
        let items = Self.items(in: url.query(percentEncoded: true)!)
        let behavior = state.withLockUnchecked { state in
            state.authorizations.append(Authorization(url: url, items: items))
            return state.behavior
        }
        var callback = URLComponents(string: items["redirect_uri"]!)!
        callback.queryItems = [URLQueryItem(name: "state", value: items["state"]), URLQueryItem(name: "iss", value: behavior.callbackIssuer)]
        if let error = behavior.callbackError {
            callback.queryItems?.append(URLQueryItem(name: "error", value: error))
        } else {
            callback.queryItems?.append(URLQueryItem(name: "code", value: "code+1"))
            let isRegistration = items["client_id"] == "dynamic_agent_client"
            switch behavior.callbackClientID {
            case .issued where isRegistration:
                callback.queryItems?.append(URLQueryItem(name: "client_id", value: behavior.clientID))
            case .value(let value):
                callback.queryItems?.append(URLQueryItem(name: "client_id", value: value))
            default:
                break
            }
        }
        let callbackURL = callback.url!
        Task {
            let session = URLSession(configuration: .ephemeral)
            _ = try? await session.data(from: callbackURL)
            session.invalidateAndCancel()
        }
    }

    // MARK: Server

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (behavior, nonce) = state.withLockUnchecked { state in
            state.requests.append(request)
            return (state.behavior, state.authorizations.last?.items["nonce"])
        }
        let (status, body) = try await answer(to: request, behavior: behavior, nonce: nonce)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (body, response)
    }

    func finishTasksAndInvalidate() {}

    private func answer(to request: URLRequest, behavior: Behavior, nonce: String?) async throws -> (Int, Data) {
        switch request.url?.absoluteString {
        case "https://auth.openai.com/api/accounts/oauth/token":
            if let delay = behavior.tokenDelay { try await Task.sleep(for: delay) }
            if let error = behavior.tokenError { return (error.status, Data(error.body.utf8)) }
            let form = Self.items(in: String(decoding: request.httpBody!, as: UTF8.self))
            let number = state.withLockUnchecked { state in
                state.issuedTokens += 1
                return state.issuedTokens
            }
            var claims: [String: Any] = [
                "iss": "https://auth.openai.com", "aud": form["client_id"]!, "sub": behavior.subject,
                "email": behavior.email, "nonce": nonce ?? "", "exp": Date().addingTimeInterval(3_600).timeIntervalSince1970,
            ]
            claims.merge(behavior.claims) { $1 }
            return (200, try JSONSerialization.data(withJSONObject: [
                "access_token": "access-\(number)", "refresh_token": "refresh-\(number)", "token_type": "Bearer",
                "id_token": try Self.token(claims, algorithm: behavior.algorithm, key: behavior.signsWithOtherKey ? Self.otherKey : Self.key),
                "expires_in": 3600, "scope": behavior.scope,
            ]))
        case "https://auth.openai.com/.well-known/jwks.json":
            var error: Unmanaged<CFError>?
            // PKCS #1: a 9-byte header, the 256-byte modulus, then the exponent 65537.
            let publicKey = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(Self.key)!, &error)! as Data
            return (200, try JSONSerialization.data(withJSONObject: ["keys": [
                ["kty": "RSA", "kid": "other", "use": "sig", "n": "AQAB", "e": "AQAB"],
                ["kty": "RSA", "kid": "key-1", "use": "sig", "alg": "RS256", "n": Self.base64URL(publicKey[9..<265]), "e": "AQAB"],
            ]]))
        case "https://auth.openai.com/api/accounts/oauth/revoke":
            return (behavior.revocationStatus, Data())
        case "https://api.openai.com/v1/responses":
            let token = request.value(forHTTPHeaderField: "Authorization")!.dropFirst("Bearer ".count)
            guard !behavior.rejectedAccessTokens.contains(String(token)) else { return (401, Data(#"{"detail":"Unauthorized"}"#.utf8)) }
            return (behavior.reply.status, Data(behavior.reply.body.utf8))
        case "https://api.openai.com/v1/models":
            return (behavior.models.status, Data(behavior.models.body.utf8))
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private static func token(_ claims: [String: Any], algorithm: String, key: SecKey) throws -> String {
        let header = try JSONSerialization.data(withJSONObject: ["alg": algorithm, "kid": "key-1", "typ": "JWT"])
        let content = base64URL(header) + "." + base64URL(try JSONSerialization.data(withJSONObject: claims))
        let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(content.utf8) as CFData, nil)! as Data
        return content + "." + base64URL(signature)
    }

    private static func makeKey() -> SecKey {
        SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil)!
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
