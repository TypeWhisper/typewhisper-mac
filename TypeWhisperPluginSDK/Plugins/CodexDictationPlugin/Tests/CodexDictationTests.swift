import Foundation
import Testing
@testable import CodexDictationPlugin

@Test func codexRequestContainsExactlyTheAudioFile() throws {
    let wav = Data([0, 255, 128, 0])
    let credentials = CodexCredentials(token: "test-token", accountID: "test-account")
    let request = try CodexDictationClient.request(wav: wav, credentials: credentials, boundary: "test-boundary")
    #expect(request.url?.absoluteString == "https://chatgpt.com/backend-api/transcribe")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
    #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "test-account")
    #expect(request.value(forHTTPHeaderField: "User-Agent") == "TypeWhisperCodexDictation/\(DictationDiagnostics.version)")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=test-boundary")
    let expected = Data("--test-boundary\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        + wav + Data("\r\n--test-boundary--\r\n".utf8)
    #expect(request.httpBody == expected)
}

@Test func emptyAndOversizedAudioAreRejected() {
    let credentials = CodexCredentials(token: "test-token", accountID: nil)
    #expect(throws: CodexDictationError.noAudio) { try CodexDictationClient.request(wav: Data(), credentials: credentials) }
    #expect(throws: CodexDictationError.audioTooLarge) {
        try CodexDictationClient.request(wav: Data(count: CodexDictationClient.audioLimit + 1), credentials: credentials)
    }
}

@Test func acceptsFileBackedChatGPTButRejectsAPIKeysAndMalformedCredentials() throws {
    let good = try CodexCredentials.parse(Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"token1","account_id":"account1"}}"#.utf8))
    #expect(good.token == "token1")
    #expect(good.accountID == "account1")
    let withoutValidAccount = try CodexCredentials.parse(Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"token","account_id":"a\rb"}}"#.utf8))
    #expect(withoutValidAccount.accountID == nil)
    let legacy = try CodexCredentials.parse(Data(#"{"OPENAI_API_KEY":null,"tokens":{"access_token":"legacy-token"}}"#.utf8))
    #expect(legacy.token == "legacy-token")
    for invalid in [#"{"auth_mode":"api_key","OPENAI_API_KEY":"test"}"#,
                    #"{"OPENAI_API_KEY":"key","tokens":{"access_token":"token"}}"#,
                    #"{"auth_mode":"chatgptAuthTokens","tokens":{"access_token":"token"}}"#,
                    #"{"auth_mode":"chatgpt_auth_tokens","tokens":{"access_token":"token"}}"#,
                    #"{"auth_mode":"chatgpt","tokens":{"access_token":""}}"#,
                    #"{"auth_mode":"chatgpt","tokens":{"access_token":"token\nattack"}}"#] {
        #expect(throws: CodexDictationError.signInRequired) { try CodexCredentials.parse(Data(invalid.utf8)) }
    }
}

@Test func findsDefaultAndCustomCodexHome() throws {
    let home = URL(fileURLWithPath: "/fixture/home", isDirectory: true)
    #expect(try CodexCredentials.authURL(environment: [:], home: home).path == "/fixture/home/.codex/auth.json")
    #expect(try CodexCredentials.authURL(environment: ["CODEX_HOME": ""], home: home).path == "/fixture/home/.codex/auth.json")
    let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    #expect(try CodexCredentials.authURL(environment: ["CODEX_HOME": temporary.path], home: home).path == temporary.appendingPathComponent("auth.json").path)
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
    #expect(try CodexCredentials.authURL(environment: ["CODEX_HOME": "."], home: home).path == cwd.appendingPathComponent("auth.json").path)
    #expect(throws: CodexDictationError.invalidCodexHome) {
        try CodexCredentials.authURL(environment: ["CODEX_HOME": temporary.appendingPathComponent(UUID().uuidString).path], home: home)
    }
}

@Test func reportsAuthenticationAndRateLimitErrors() {
    #expect(throws: CodexDictationError.signInExpired) { try CodexDictationClient.checkStatus(401) }
    #expect(throws: CodexDictationError.accessDenied) { try CodexDictationClient.checkStatus(403) }
    #expect(throws: CodexDictationError.rateLimited) { try CodexDictationClient.checkStatus(429) }
    #expect(throws: CodexDictationError.http(302)) { try CodexDictationClient.checkStatus(302) }
}

@Test func diagnosticsUseFixedReasonsInsteadOfRawErrorMessages() {
    let marker = "private-test-data"
    let network = URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: marker])
    let unknown = NSError(domain: marker, code: 1, userInfo: [NSLocalizedDescriptionKey: marker])
    #expect(DictationDiagnostics.describeFailure(network) == "network_-1001")
    #expect(DictationDiagnostics.describeFailure(unknown) == "other_error")
    #expect(DictationDiagnostics.describeFailure(URLError(.cancelled)) == "cancelled")
    #expect(DictationDiagnostics.describeFailure(CodexDictationError.signInRequired) == "local_sign_in_unavailable")
    #expect(DictationDiagnostics.describeFailure(CodexDictationError.http(503)) == "http_503")
}

@Test func readsTranscriptWithoutChangingSpokenLanguage() throws {
    #expect(try CodexDictationClient.transcript(from: Data(#"{"text":" Bugün hava güneşli. See you tomorrow. "}"#.utf8)) == " Bugün hava güneşli. See you tomorrow. ")
    #expect(throws: CodexDictationError.invalidResponse) { try CodexDictationClient.transcript(from: Data(#"{"other":"text"}"#.utf8)) }
    #expect(throws: CodexDictationError.invalidResponse) { try CodexDictationClient.transcript(from: Data(count: 65_537)) }
}
