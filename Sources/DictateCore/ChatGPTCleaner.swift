import AppKit
import Darwin
import Foundation
import Observation
import Security

public enum ChatGPTSignInStatus: Equatable, Sendable {
    case signedOut, signingIn, signedIn(String), planUsageDisabled, failed(String)
}

struct ChatGPTCredential: Codable {
    var hostID: String
    var clientID: String?
    var subject: String?
    var email: String?
    var tokens: ChatGPTProtocol.Tokens?
}

private enum ChatGPTKeychain {
    static var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Installation.current.service + ".chatgpt", kSecAttrAccount as String: "session"] }

    static func read() throws -> ChatGPTCredential? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw DictateError.message("Could not read ChatGPT Keychain credentials: \(status)")
        }
        return try JSONDecoder().decode(ChatGPTCredential.self, from: data)
    }

    static func save(_ credential: ChatGPTCredential) throws {
        let data = try JSONEncoder().encode(credential)
        let attributes = [kSecValueData as String: data] as CFDictionary
        var status = SecItemUpdate(query as CFDictionary, attributes)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw DictateError.message("Could not save ChatGPT Keychain credentials: \(status)") }
    }
}

@Observable @MainActor
public final class ChatGPTCleaner: TranscriptCleaner {
    public private(set) var signInStatus: ChatGPTSignInStatus = .signedOut
    public var effort = "low"
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let lockURL: URL
    @ObservationIgnored private let readCredential: @MainActor () throws -> ChatGPTCredential?
    @ObservationIgnored private let saveCredential: @MainActor (ChatGPTCredential) throws -> Void
    @ObservationIgnored private let requestData: (@MainActor (URLRequest) async throws -> Data)?
    @ObservationIgnored private var signingIn = false
    @ObservationIgnored private var signingOut = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var prewarming: Task<Void, Never>?
    @ObservationIgnored private var refreshing: Task<String, any Error>?

    public convenience init(directory: URL) {
        self.init(directory: directory, readCredential: ChatGPTKeychain.read, saveCredential: ChatGPTKeychain.save)
    }

    init(directory: URL, readCredential: @escaping @MainActor () throws -> ChatGPTCredential?,
         saveCredential: @escaping @MainActor (ChatGPTCredential) throws -> Void,
         requestData: (@MainActor (URLRequest) async throws -> Data)? = nil) {
        self.readCredential = readCredential
        self.saveCredential = saveCredential
        self.requestData = requestData
        // One ephemeral session for the app lifetime. No disk cache, shared cookies, or per-turn TLS setup.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
        lockURL = directory.appending(path: "chatgpt-session.lock")
        refreshStatus()
    }

    public var isSignedIn: Bool {
        if case .signedIn = signInStatus { return true }
        return false
    }

    public func refreshStatus() {
        guard !signingIn, !signingOut else { return }
        do { updateStatus(try readCredential()) }
        catch { signInStatus = .failed(error.localizedDescription) }
    }

    private func updateStatus(_ credential: ChatGPTCredential?) {
        guard let tokens = credential?.tokens else { signInStatus = .signedOut; return }
        signInStatus = tokens.canInvoke ? .signedIn(credential?.email ?? "ChatGPT") : .planUsageDisabled
    }

    // GUI and headless processes share a rotating refresh token. Lock, re-read, replace atomically.
    private func locked<T>(_ operation: () async throws -> T) async throws -> T {
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw DictateError.message("Could not lock ChatGPT session") }
        defer { flock(fd, LOCK_UN); close(fd) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { throw DictateError.message("Could not lock ChatGPT session") }
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
        return try await operation()
    }

    public func signInWithChatGPT() async throws {
        guard !signingIn, !signingOut else { return }
        signingIn = true; signInStatus = .signingIn
        defer { signingIn = false }
        do {
            try await locked {
                var credential = try readCredential() ?? ChatGPTCredential(hostID: "urn:uuid:\(UUID().uuidString.lowercased())")
                // Persist the host before opening the browser; abandoned attempts reuse it.
                try saveCredential(credential)
                let listener = try ChatGPTSignIn()
                defer { listener.stop() }
                let redirect = try await listener.start()
                let authorization = try ChatGPTProtocol.Authorization(redirectURI: redirect,
                    state: ChatGPTProtocol.randomValue(), nonce: ChatGPTProtocol.randomValue(),
                    verifier: ChatGPTProtocol.randomValue(), clientID: credential.clientID)
                guard NSWorkspace.shared.open(authorization.url(hostID: credential.hostID, idToken: credential.tokens?.idToken)) else {
                    throw DictateError.message("Could not open the sign-in browser")
                }
                let callback = try await withTimeout(seconds: 180) { try await listener.callback(state: authorization.state) }
                let exchange = try authorization.exchangeRequest(callback: callback)
                // Keep a newly issued registration even if code exchange must be retried.
                if credential.clientID == nil {
                    credential.clientID = exchange.clientID
                    try saveCredential(credential)
                }
                let tokens = try ChatGPTProtocol.Tokens.decode(await data(exchange.request))
                guard let idToken = tokens.idToken else { throw DictateError.message("ChatGPT returned no ID token") }
                let metadata = try await discovery()
                let jwks = try await data(URLRequest(url: metadata.jwks_uri))
                let identity = try ChatGPTProtocol.validateIDToken(idToken, jwks: jwks,
                    clientID: exchange.clientID, nonce: authorization.nonce)
                guard credential.subject == nil || credential.subject == identity.subject else {
                    throw DictateError.message("ChatGPT account did not match the saved registration")
                }
                credential.clientID = exchange.clientID; credential.subject = identity.subject
                credential.email = identity.email; credential.tokens = tokens
                try saveCredential(credential)
                updateStatus(credential)
            }
        } catch { signInStatus = .failed(error.localizedDescription); throw error }
    }

    public func signOutOfChatGPT() async throws {
        guard !signingIn, !signingOut else { return }
        signingOut = true
        generation = UUID()
        signInStatus = .signedOut
        prewarming?.cancel(); prewarming = nil
        defer { signingOut = false }
        // Rotation must reach Keychain before cancelling HTTP work or revoking its replacement.
        _ = await refreshing?.result
        // Cancel any in-flight cleanup before revocation.
        for task in await session.allTasks { task.cancel() }
        try await locked {
            guard var credential = try readCredential() else { return }
            var revocationError: (any Error)?
            if let tokens = credential.tokens, let clientID = credential.clientID {
                for attempt in 0..<2 {
                    do {
                        let endpoint = try await discovery().revocation_endpoint
                        _ = try await data(ChatGPTProtocol.form(endpoint, fields: ["token": tokens.refreshToken,
                            "token_type_hint": "refresh_token", "client_id": clientID]))
                        revocationError = nil; break
                    } catch {
                        revocationError = error
                        if attempt == 0 { try? await Task.sleep(for: .milliseconds(250)) }
                    }
                }
            }
            credential.tokens = nil
            try saveCredential(credential)
            signInStatus = .signedOut
            if revocationError != nil {
                let message = "Signed out locally. Remote revocation was not confirmed; disconnect Dictate in ChatGPT Settings."
                signInStatus = .failed(message)
                throw DictateError.message(message)
            }
        }
    }

    public func prewarm() {
        guard isSignedIn, prewarming == nil else { return }
        prewarming = Task {
            defer { prewarming = nil }
            do {
                let token = try await accessToken()
                try Task.checkCancellation()
                var request = URLRequest(url: URL(string: ChatGPTProtocol.resource + "/models")!)
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                _ = try await data(request)
            } catch { /* Cleanup retains its raw fallback if the connection is unavailable. */ }
        }
    }

    private func accessToken() async throws -> String {
        guard !signingOut else { throw CancellationError() }
        try Task.checkCancellation()
        if let refreshing { return try await refreshing.value }
        // Cleanup may time out after server-side rotation. This unstructured task owns
        // refresh + persistence, survives caller cancellation, and is shared by all waiters.
        let task = Task {
            defer { refreshing = nil }
            return try await refreshAccessToken()
        }
        refreshing = task
        return try await task.value
    }

    private func refreshAccessToken() async throws -> String {
        return try await locked {
            guard var credential = try readCredential(), let tokens = credential.tokens,
                  let clientID = credential.clientID else {
                signInStatus = .signedOut
                throw DictateError.message("Sign in with ChatGPT first")
            }
            if tokens.expiresAt.timeIntervalSinceNow < 60 {
                do {
                    credential.tokens = try await tokens.refresh(clientID: clientID) { try await self.data($0) }
                    try saveCredential(credential)
                } catch let error as HTTPFailure {
                    if error.invalidRefresh {
                        credential.tokens = nil
                        try saveCredential(credential)
                        signInStatus = .signedOut
                    }
                    throw error
                }
            }
            if !signingOut { updateStatus(credential) }
            guard let current = credential.tokens, current.canInvoke else {
                throw DictateError.message("ChatGPT plan usage is not enabled")
            }
            return current.accessToken
        }
    }

    public func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply {
        let token = generation
        let start = ContinuousClock.now
        var firstTokenMs: Double?
        let request = try await ChatGPTResponses.request(prompt: prompt, accessToken: accessToken(), effort: effort)
        try Task.checkCancellation()
        guard generation == token, !signingOut else { throw CancellationError() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw DictateError.message("Invalid ChatGPT HTTP response") }
        guard http.statusCode == 200 else {
            var body = Data()
            for try await byte in bytes { body.append(byte); if body.count >= 16_384 { break } }
            throw HTTPFailure(status: http.statusCode, body: body, requestID: http.value(forHTTPHeaderField: "x-request-id"))
        }
        var stream = ChatGPTResponses.Stream()
        var line = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            if byte == 10 {
                if line.last == 13 { line.removeLast() }
                try stream.line(String(decoding: line, as: UTF8.self))
                if firstTokenMs == nil, stream.hasText { firstTokenMs = elapsedMs(since: start); onText() }
                line.removeAll(keepingCapacity: true)
                if stream.completed { break }
            } else { line.append(byte) }
        }
        if !line.isEmpty { try stream.line(String(decoding: line, as: UTF8.self)) }
        return CleanerReply(text: try stream.finish(), firstTokenMs: firstTokenMs)
    }

    private struct Discovery: Decodable {
        let issuer: String
        let jwks_uri: URL
        let revocation_endpoint: URL
    }

    private func discovery() async throws -> Discovery {
        let result = try await data(URLRequest(url: URL(string: ChatGPTProtocol.issuer + "/.well-known/openid-configuration")!))
        let metadata = try JSONDecoder().decode(Discovery.self, from: result)
        guard metadata.issuer == ChatGPTProtocol.issuer,
              [metadata.jwks_uri, metadata.revocation_endpoint].allSatisfy({ $0.scheme == "https" && $0.host == "auth.openai.com" }) else {
            throw DictateError.message("Invalid OpenAI authentication metadata")
        }
        return metadata
    }

    private func data(_ request: URLRequest) async throws -> Data {
        if let requestData { return try await requestData(request) }
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DictateError.message("Invalid ChatGPT HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            throw HTTPFailure(status: http.statusCode, body: body, requestID: http.value(forHTTPHeaderField: "x-request-id"))
        }
        return body
    }

    struct HTTPFailure: LocalizedError {
        let status: Int
        let code: String
        let requestID: String?
        init(status: Int, body: Data, requestID: String?) {
            self.status = status; self.requestID = requestID
            let value = try? JSONDecoder().decode(JSONValue.self, from: body)
            code = value?["error"]["code"].string ?? value?["error"].string ?? "unknown_error"
        }
        var invalidRefresh: Bool {
            ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
             "refresh_token_invalidated", "refresh_token_reused"].contains(code)
        }
        var errorDescription: String? { "ChatGPT HTTP \(status): \(code)\(requestID.map { " [\($0)]" } ?? "")" }
    }
}
