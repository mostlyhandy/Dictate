import Foundation
import Network

/// Only a tailnet HTTPS address on Dictate's own port can be paired. The invitation
/// lives in the fragment and is never part of an HTTP URL.
struct DeviceLink: Sendable {
    static let port = 9417
    let host: String
    let invitation: String

    init(_ text: String) throws {
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "#", omittingEmptySubsequences: false)
        guard fields.count == 2, fields[0].hasPrefix("dictate://pair/") else { throw Self.invalid }
        host = String(fields[0].dropFirst("dictate://pair/".count))
        invitation = String(fields[1])
        guard Self.validHost(host), Self.validToken(invitation) else { throw Self.invalid }
    }

    static let invalid = DictateError.message("Use a fresh pairing link from your other Mac.")
    static func validToken(_ text: String) -> Bool { text.wholeMatch(of: /[a-zA-Z0-9_-]{43}/) != nil }
    static func validHost(_ host: String) -> Bool {
        host.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}\.[a-z0-9][a-z0-9-]{0,62}\.ts\.net/) != nil
    }
}

enum DeviceRequest: Codable, Sendable {
    case pair(String)
    case sync(ProfileReplica)
}

enum DeviceReply: Codable, Sendable {
    case paired(String)
    case profile(ProfileReplica)
    case review
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum DeviceTransport {
    static let refused = DictateError.message("Access denied. Check the pairing link or pair again.")
    static let unavailable = DictateError.message("Sync unavailable. Check Tailscale and open Dictate on the host Mac.")
    static let limit = ProfileReplica.limit + 4096

    static func send(_ message: DeviceRequest, to host: String, token: String) async throws -> DeviceReply {
        guard DeviceLink.validHost(host), DeviceLink.validToken(token),
              let url = URL(string: "https://\(host):\(DeviceLink.port)/dictate/v1") else { throw DeviceLink.invalid }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(message)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw unavailable }
        if http.statusCode == 403 { throw refused }
        guard http.statusCode == 200, http.expectedContentLength <= limit else { throw unavailable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw DeviceProfile.invalid }
            data.append(byte)
        }
        return try JSONDecoder().decode(DeviceReply.self, from: data)
    }
}

/// Single bounded POST per connection. Serve terminates TLS. No LAN listener, CORS,
/// URL-supplied paths, cookies, or HTTP endpoints for local account operations.
@MainActor final class DeviceListener {
    private let listener: NWListener
    private var connections: [UUID: NWConnection] = [:]
    private var starting: CheckedContinuation<UInt16, any Error>?
    private var stopped = false
    var onStop: (() -> Void)?
    var authorized: ((String) -> Bool)?
    var handler: ((String, DeviceRequest) throws -> DeviceReply)?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port { self.starting?.resume(returning: port.rawValue); self.starting = nil }
                case .failed, .cancelled: self.stop()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.stopped, self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID()
                self.connections[id] = connection
                connection.start(queue: .main)
                defer { self.connections[id] = nil; connection.cancel() }
                try? await withTimeout(seconds: 12) { [weak self] in
                    let request = try await Self.read(connection)
                    let response = await self?.reply(request)
                    guard let response else { return }
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        connection.send(content: response, completion: .contentProcessed { _ in continuation.resume() })
                    }
                }
            }
        }
        return try await withCheckedThrowingContinuation {
            starting = $0
            listener.start(queue: .main)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        handler = nil
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        starting?.resume(throwing: DeviceTransport.unavailable)
        onStop?()
        onStop = nil
        starting = nil
    }

    private struct Request: Sendable {
        let token: String
        let body: Data
    }

    private func reply(_ request: Request) -> Data {
        var status = "403 Forbidden", body = Data()
        if !stopped, authorized?(request.token) == true, let handler {
            do {
                let message = try JSONDecoder().decode(DeviceRequest.self, from: request.body)
                body = try JSONEncoder().encode(handler(request.token, message))
                status = "200 OK"
            } catch DictateError.message(let reason) where reason == DeviceTransport.refused.localizedDescription {
                status = "403 Forbidden"
            } catch { // Never echo input, secrets or local errors to a peer.
                status = "503 Service Unavailable"
            }
        }
        return Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8) + body
    }

    nonisolated private static func read(_ connection: NWConnection) async throws -> Request {
        var data = Data(), token = ""
        var size: Int?
        while true {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { chunk, _, _, error in
                    if let chunk, !chunk.isEmpty, error == nil { continuation.resume(returning: chunk) }
                    else { continuation.resume(throwing: DeviceTransport.refused) }
                }
            }
            data.append(chunk)
            if size == nil {
                guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else {
                    if data.count > 16384 { throw DeviceTransport.refused }
                    continue
                }
                let lines = String(decoding: data[..<boundary.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                guard boundary.lowerBound <= 16384, lines.first == "POST /dictate/v1 HTTP/1.1" else { throw DeviceTransport.refused }
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let split = line.firstIndex(of: ":") else { throw DeviceTransport.refused }
                    let key = line[..<split].lowercased()
                    guard headers[key] == nil else { throw DeviceTransport.refused }
                    headers[key] = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
                }
                guard headers["transfer-encoding"] == nil, headers["origin"] == nil,
                      headers["content-type"] == "application/json",
                      let auth = headers["authorization"], auth.hasPrefix("Bearer "),
                      let count = Int(headers["content-length"] ?? ""), (1...DeviceTransport.limit).contains(count)
                else { throw DeviceTransport.refused }
                token = String(auth.dropFirst(7))
                guard DeviceLink.validToken(token) else { throw DeviceTransport.refused }
                size = count
                data = Data(data[boundary.upperBound...])
            }
            if let size, data.count >= size {
                guard size == data.count else { throw DeviceTransport.refused }
                return Request(token: token, body: data)
            }
        }
    }
}
