import Foundation
import Testing
@testable import DictateCore

private func chatGPTFixture(_ name: String) throws -> Data {
    try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appending(path: "Fixtures/chatgpt/\(name)"))
}

private func formFields(_ request: URLRequest) -> [String: String] {
    let query = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
    return Dictionary(uniqueKeysWithValues: (URLComponents(string: "https://fixture.invalid/?" + query)?.queryItems ?? [])
        .map { ($0.name, $0.value ?? "") })
}

@Test(arguments: [false, true]) @MainActor
func unavailableChatGPTReturnsRawWithoutStartingCleanup(planDisabled: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "dictate-unavailable-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = try DictateStorage(directory: directory)
    let credential: ChatGPTCredential? = planDisabled ? ChatGPTCredential(hostID: "urn:uuid:fixture",
        clientID: "oaiapp_fixture", tokens: ChatGPTProtocol.Tokens(accessToken: "unused", refreshToken: "unused",
        idToken: nil, scope: "openid profile offline_access", expiresAt: .distantPast)) : nil
    var requests = 0
    let cleaner = ChatGPTCleaner(directory: directory, readCredential: { credential }, saveCredential: { _ in
        Issue.record("Unavailable cleanup must not change credentials")
    }, requestData: { _ in
        requests += 1
        throw DictateError.message("Unavailable cleanup must not make HTTP requests")
    })
    var settings = DictateSettings()
    settings.cleanupEnabled = true
    let pipeline = try DictationPipeline(settings: settings, chatGPT: cleaner, storage: storage)
    // Fallback must precede prompt assembly and the cleaning state, even with no dictionary.
    try FileManager.default.removeItem(at: storage.dictionaryURL)
    for text in ["Implement it.", "Keep every raw word in this longer transcript."] {
        var cleaningStarted = false
        let raw = SegmentedTranscript(text: text, milliseconds: 123, segments: [])
        let result = try #require(await pipeline.process(raw, audioSeconds: 2, settings: settings,
            onCleaning: { cleaningStarted = true }))
        #expect(result.text == text)
        #expect(result.raw == text)
        #expect(result.asrMs == 123)
        #expect(result.cleanupMs == 0)
        #expect(result.fallback)
        #expect(result.skipped == Cleanup.shouldSkip(text))
        #expect(!cleaningStarted)
    }
    #expect(requests == 0)
    #expect(cleaner.signInStatus == (planDisabled ? .planUsageDisabled : .signedOut))
    settings.cleanupEnabled = false
    let disabled = try #require(await pipeline.process(
        SegmentedTranscript(text: "Leave cleanup off.", milliseconds: 123, segments: []),
        audioSeconds: 2, settings: settings))
    #expect(!disabled.fallback)
    #expect(disabled.cleanupMs == 0)
}

@Test func chatGPTRequestMatchesContract() throws {
    let request = try ChatGPTResponses.request(prompt: "fixture prompt", accessToken: "test-token")
    #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
    #expect(try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
        == JSONDecoder().decode(JSONValue.self, from: chatGPTFixture("request.json")))
}

@Test func chatGPTAuthorizationAndCallback() throws {
    let authorization = ChatGPTProtocol.Authorization(redirectURI: "http://127.0.0.1:54321/auth/callback",
        state: "fixture-state", nonce: "fixture-nonce",
        verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", clientID: nil)
    let url = authorization.url(hostID: "urn:uuid:fixture", idToken: nil)
    let fields = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
    #expect(fields["client_id"] == "dynamic_agent_client")
    #expect(fields["agent_name_hint"] == "Dictate")
    #expect(fields["scope"] == ChatGPTProtocol.scopes)
    #expect(fields["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    let callback = "http://127.0.0.1:54321/auth/callback?state=fixture-state&code=code%2B%26%3D&client_id=oaiapp_fixture"
    let exchange = try authorization.exchangeRequest(callback: #require(URL(string: callback)))
    #expect(exchange.clientID == "oaiapp_fixture")
    #expect(formFields(exchange.request) == ["grant_type": "authorization_code", "client_id": "oaiapp_fixture",
        "code": "code+&=", "code_verifier": authorization.verifier, "redirect_uri": authorization.redirectURI,
        "resource": ChatGPTProtocol.resource])
    for invalid in [callback.replacingOccurrences(of: "fixture-state", with: "wrong"),
                    callback.replacingOccurrences(of: "127.0.0.1", with: "localhost"),
                    callback.replacingOccurrences(of: "54321", with: "54322"),
                    callback.replacingOccurrences(of: "oaiapp_fixture", with: "dynamic_agent_client"),
                    callback + "&state=fixture-state", callback + "&error=access_denied"] {
        #expect(throws: (any Error).self) { try authorization.exchangeRequest(callback: URL(string: invalid)!) }
    }
    let returning = ChatGPTProtocol.Authorization(redirectURI: authorization.redirectURI,
        state: authorization.state, nonce: authorization.nonce, verifier: authorization.verifier, clientID: "oaiapp_fixture")
    let returningURL = returning.url(hostID: "urn:uuid:fixture", idToken: "fixture-id-token")
    #expect(!returningURL.absoluteString.contains("agent_name_hint"))
    #expect(returningURL.absoluteString.contains("id_token_hint"))
    #expect(try returning.exchangeRequest(callback: URL(string: callback.replacingOccurrences(of: "&client_id=oaiapp_fixture", with: ""))!).clientID == "oaiapp_fixture")
    #expect(throws: (any Error).self) {
        try returning.exchangeRequest(callback: URL(string: callback.replacingOccurrences(of: "oaiapp_fixture", with: "oaiapp_other"))!)
    }
}

@Test func chatGPTIdentityRequiresSignatureAndMatchingClaims() throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let tokens = try ChatGPTProtocol.Tokens.decode(chatGPTFixture("token.json"), now: now)
    let token = try #require(tokens.idToken)
    let jwks = try chatGPTFixture("jwks.json")
    let identity = try ChatGPTProtocol.validateIDToken(token, jwks: jwks, clientID: "oaiapp_fixture", nonce: "fixture-nonce", now: now)
    #expect(identity.subject == "fixture-subject")
    #expect(identity.email == "fixture@example.com")
    for (client, nonce, date) in [("other", "fixture-nonce", now), ("oaiapp_fixture", "wrong", now),
                                 ("oaiapp_fixture", "fixture-nonce", now.addingTimeInterval(3601))] {
        #expect(throws: (any Error).self) { try ChatGPTProtocol.validateIDToken(token, jwks: jwks, clientID: client, nonce: nonce, now: date) }
    }
    var parts = token.split(separator: ".").map(String.init)
    parts[1] = ChatGPTProtocol.base64URL(Data("{\"sub\":\"attacker\"}".utf8))
    #expect(throws: (any Error).self) {
        try ChatGPTProtocol.validateIDToken(parts.joined(separator: "."), jwks: jwks, clientID: "oaiapp_fixture", nonce: "fixture-nonce", now: now)
    }
}

@Test func chatGPTRefreshRotatesTokensAndRetainsGrant() async throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let original = try ChatGPTProtocol.Tokens.decode(chatGPTFixture("token.json"), now: now)
    let refreshed = try await original.refresh(clientID: "oaiapp_fixture", now: now.addingTimeInterval(3500)) { request in
        #expect(request.url == ChatGPTProtocol.tokenURL)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(formFields(request) == ["grant_type": "refresh_token", "client_id": "oaiapp_fixture",
                                       "refresh_token": "fixture-refresh", "resource": ChatGPTProtocol.resource])
        return try chatGPTFixture("refresh.json")
    }
    #expect(refreshed.accessToken == "fixture-access-rotated")
    #expect(refreshed.refreshToken == "fixture-refresh-rotated")
    #expect(refreshed.idToken == original.idToken)
    #expect(refreshed.scope == original.scope)
    #expect(refreshed.canInvoke)
    #expect(refreshed.expiresAt == now.addingTimeInterval(7100))
    let failure = ChatGPTCleaner.HTTPFailure(status: 400, body: try chatGPTFixture("refresh-invalid.json"), requestID: "fixture")
    #expect(failure.invalidRefresh)
    #expect(!ChatGPTCleaner.HTTPFailure(status: 503, body: Data(), requestID: nil).invalidRefresh)
    await #expect(throws: (any Error).self) {
        try await original.refresh(clientID: "oaiapp_fixture") { _ in throw failure }
    }
}

@Test func chatGPTStreamRequiresCompletedText() throws {
    var stream = ChatGPTResponses.Stream()
    for line in String(decoding: try chatGPTFixture("completed.sse"), as: UTF8.self).components(separatedBy: "\n") {
        try stream.line(line)
    }
    #expect(try stream.finish() == "Use Turso.")
    let interrupted = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Partial\"}\n\ndata: [DONE]\n\n"
    let incomplete = "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\"}}\n\n"
    for fixture in [String(decoding: try chatGPTFixture("failed.sse"), as: UTF8.self), interrupted, incomplete] {
        #expect(throws: (any Error).self) {
            var failed = ChatGPTResponses.Stream()
            for line in fixture.components(separatedBy: "\n") { try failed.line(line) }
            _ = try failed.finish()
        }
    }
    var multiline = ChatGPTResponses.Stream()
    for line in [": heartbeat", "event: response.completed", "data: {\"type\":\"response.completed\",",
                 "data: \"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Café.\"}]}]}}", ""] {
        try multiline.line(line)
    }
    #expect(try multiline.finish() == "Café.")
}

/// Shape captured from a live plan-usage stream (store: false): the terminal event's output is empty.
@Test func chatGPTStreamKeepsDeltasWhenCompletedOutputIsEmpty() throws {
    var stream = ChatGPTResponses.Stream()
    for line in ["data: {\"type\":\"response.output_text.delta\",\"delta\":\"Open the mockup \"}", "",
                 "data: {\"type\":\"response.output_text.delta\",\"delta\":\"in Zen.\"}", "",
                 "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}", ""] {
        try stream.line(line)
    }
    #expect(try stream.finish() == "Open the mockup in Zen.")
}

@MainActor private final class RefreshSignal {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// The endpoint rotates server-side, then holds its response until the test cancels cleanup.
/// Persistence is injected so the contract never reads or writes the user's Keychain.
@MainActor private final class RefreshFixture {
    let directory = FileManager.default.temporaryDirectory.appending(path: "dictate-refresh-\(UUID())")
    let rotated = RefreshSignal()
    let releaseResponse = RefreshSignal()
    var credential: ChatGPTCredential
    var refreshRequests = 0
    var savedRefreshTokens: [String?] = []
    var revokedTokens: [String] = []

    init() throws {
        let tokens = try ChatGPTProtocol.Tokens.decode(chatGPTFixture("token.json"), now: .distantPast)
        credential = ChatGPTCredential(hostID: "urn:uuid:fixture", clientID: "oaiapp_fixture", tokens: tokens)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func cleaner() -> ChatGPTCleaner {
        ChatGPTCleaner(directory: directory, readCredential: { self.credential }, saveCredential: {
            self.credential = $0
            self.savedRefreshTokens.append($0.tokens?.refreshToken)
        }, requestData: { try await self.respond($0) })
    }

    private func respond(_ request: URLRequest) async throws -> Data {
        if request.url == ChatGPTProtocol.tokenURL {
            refreshRequests += 1
            #expect(formFields(request)["refresh_token"] == "fixture-refresh")
            rotated.open()
            await releaseResponse.wait()
            // Match a cancelled HTTP request losing its response after server-side rotation.
            try Task.checkCancellation()
            // Still inside the refresh threshold, so separate concurrent refreshes cannot
            // accidentally pass the sharing check just by rereading a fresh credential.
            return Data(String(decoding: try chatGPTFixture("refresh.json"), as: UTF8.self)
                .replacingOccurrences(of: "3600", with: "30").utf8)
        }
        if request.url?.path == "/.well-known/openid-configuration" {
            return Data(#"{"issuer":"https://auth.openai.com","jwks_uri":"https://auth.openai.com/.well-known/jwks.json","revocation_endpoint":"https://auth.openai.com/api/accounts/oauth/revoke"}"#.utf8)
        }
        if request.url?.path == "/api/accounts/oauth/revoke" {
            let token = try #require(formFields(request)["token"])
            revokedTokens.append(token)
            #expect(credential.tokens?.refreshToken == token)
            return Data()
        }
        Issue.record("Unexpected request in refresh contract")
        throw DictateError.message("Unexpected fixture request")
    }
}

@Test @MainActor func chatGPTRefreshSurvivesCancelledConcurrentCleanups() async throws {
    let fixture = try RefreshFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let cleaner = fixture.cleaner()
    let first = Task { try await cleaner.clean(prompt: "first cleanup") }
    await fixture.rotated.wait()
    let secondStarted = RefreshSignal()
    let second = Task {
        secondStarted.open()
        return try await cleaner.clean(prompt: "second cleanup")
    }
    await secondStarted.wait()
    first.cancel(); second.cancel()
    fixture.releaseResponse.open()
    await #expect(throws: CancellationError.self) { try await first.value }
    await #expect(throws: CancellationError.self) { try await second.value }
    #expect(fixture.refreshRequests == 1)
    #expect(fixture.credential.tokens?.accessToken == "fixture-access-rotated")
    #expect(fixture.credential.tokens?.refreshToken == "fixture-refresh-rotated")
    #expect(fixture.savedRefreshTokens == ["fixture-refresh-rotated"])
    #expect(cleaner.isSignedIn)
}

@Test @MainActor func chatGPTSignOutWaitsForRefreshAndRevokesReplacement() async throws {
    let fixture = try RefreshFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let cleaner = fixture.cleaner()
    let cleanup = Task { try await cleaner.clean(prompt: "cancelled cleanup") }
    await fixture.rotated.wait()
    cleanup.cancel()
    let signOutStarted = RefreshSignal()
    let signOut = Task {
        signOutStarted.open()
        try await cleaner.signOutOfChatGPT()
    }
    await signOutStarted.wait()
    #expect(fixture.revokedTokens.isEmpty)
    fixture.releaseResponse.open()
    await #expect(throws: CancellationError.self) { try await cleanup.value }
    try await signOut.value
    #expect(fixture.refreshRequests == 1)
    #expect(fixture.savedRefreshTokens == ["fixture-refresh-rotated", nil])
    #expect(fixture.revokedTokens == ["fixture-refresh-rotated"])
    #expect(fixture.credential.tokens == nil)
    #expect(cleaner.signInStatus == .signedOut)
}
