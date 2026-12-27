import Foundation
import Network

/// A one-attempt HTTP listener bound only to IPv4 loopback.
@MainActor
final class ChatGPTSignIn {
    private let listener: NWListener
    private let callbacks: AsyncThrowingStream<URL, any Error>
    private let continuation: AsyncThrowingStream<URL, any Error>.Continuation
    private var ready: CheckedContinuation<String, any Error>?
    private var connections: [UUID: NWConnection] = [:]
    private var port: UInt16?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        (callbacks, continuation) = AsyncThrowingStream.makeStream()
    }

    func start() async throws -> String {
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = self.listener.port else { return }
                    self.port = port.rawValue
                    self.ready?.resume(returning: "http://127.0.0.1:\(port.rawValue)/auth/callback")
                    self.ready = nil
                case .failed(let error): self.stop(error: error)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, let port = self.port else { connection.cancel(); return }
                let id = UUID()
                self.connections[id] = connection
                connection.start(queue: .main)
                defer { self.connections[id] = nil }
                do {
                    let url = try await withTimeout(seconds: 10) {
                        try await Self.readCallback(connection, port: port)
                    }
                    self.continuation.yield(url)
                } catch { connection.cancel() }
            }
        }
        return try await withCheckedThrowingContinuation {
            ready = $0
            listener.start(queue: .main)
        }
    }

    func callback(state: String) async throws -> URL {
        for try await url in callbacks {
            let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if fields.filter({ $0.name == "state" }).map(\.value) == [state] { return url }
        }
        throw CancellationError()
    }

    func stop(error: any Error = CancellationError()) {
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        ready?.resume(throwing: error); ready = nil
        continuation.finish(throwing: error)
    }

    nonisolated private static func readCallback(_ connection: NWConnection, port: UInt16) async throws -> URL {
        try await withTaskCancellationHandler {
            var request = Data()
            while request.count < 16_384 {
                let (data, done): (Data?, Bool) = try await withCheckedThrowingContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume(returning: (data, done)) }
                    }
                }
                if let data { request.append(data) }
                if request.range(of: Data("\r\n\r\n".utf8)) != nil { break }
                if done { throw DictateError.message("Incomplete browser callback") }
            }
            let line = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
            let fields = line.split(separator: " ")
            guard fields.count == 3, fields[0] == "GET", fields[1].hasPrefix("/auth/callback?"),
                  let url = URL(string: "http://127.0.0.1:\(port)\(fields[1])") else {
                throw DictateError.message("Invalid browser callback")
            }
            let body = "Return to Dictate to see whether sign-in completed. You can close this window."
            let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n" + body
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { error in
                    connection.cancel()
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                })
            }
            return url
        } onCancel: { connection.cancel() }
    }
}
