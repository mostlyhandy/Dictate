import CryptoKit
import Foundation
import Observation
import Security

private enum PairingKey {
    static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Installation.current.service + ".pair",
         kSecAttrAccount as String: id.uuidString]
    }
    static func add(_ token: String, id: UUID) throws {
        var item = query(id)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = Data(token.utf8)
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw DictateError.message("Couldn't save the pairing in Keychain. Revoke this device on the host and pair again.")
        }
    }
    static func read(_ id: UUID) throws -> String {
        var item = query(id)
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            throw DictateError.message("Couldn't read the pairing in Keychain.")
        }
        return String(decoding: data, as: UTF8.self)
    }
    static func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DictateError.message("Couldn't remove the pairing from Keychain.")
        }
    }
}

/// The host keeps only token digests. Pairing never grants access to anything
/// outside the typed profile exchange.
struct DeviceAccess: Codable {
    struct Peer: Codable, Identifiable {
        let id: UUID
        let name: String
        let digest: Data
    }
    struct Invitation: Codable {
        let expires: Date
        let digest: Data
    }
    struct Client: Codable {
        let host: String
        let key: UUID
    }
    var hosting = false
    var peers: [Peer] = []
    var invitation: Invitation?
    var client: Client?

    private static func digest(_ token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }

    mutating func invite(host: String, now: Date = Date()) throws -> String {
        guard hosting, client == nil, DeviceLink.validHost(host) else { throw DeviceLink.invalid }
        let code = try ChatGPTProtocol.randomValue()
        invitation = Invitation(expires: now.addingTimeInterval(300), digest: Self.digest(code))
        return "dictate://pair/" + host + "#" + code
    }

    func allows(_ token: String, now: Date = Date()) -> Bool {
        hosting && (peer(token) != nil || (invitation.map { $0.expires > now && $0.digest == Self.digest(token) } ?? false))
    }

    func peer(_ token: String) -> Peer? {
        let digest = Self.digest(token)
        return peers.first { $0.digest == digest }
    }

    mutating func redeem(_ token: String, name: String, now: Date = Date()) throws -> String {
        guard hosting, client == nil, let invitation, invitation.expires > now, invitation.digest == Self.digest(token),
              name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil, peers.count < 16 else { throw DeviceTransport.refused }
        let secret = try ChatGPTProtocol.randomValue()
        self.invitation = nil
        peers.append(Peer(id: UUID(), name: name, digest: Self.digest(secret)))
        return secret
    }
}

@MainActor @Observable public final class DeviceSync {
    private let storage: DictateStorage
    private var access: DeviceAccess
    private var listener: DeviceListener?
    private var serve: Process?
    private var host: String?
    private var loop: Task<Void, Never>?
    private var generation = UUID()
    private var pending: (id: UUID, replica: ProfileReplica, issue: ProfileReplica.Review)?
    @ObservationIgnored var refresh: (() -> Void)?

    public var hosting: Bool { access.hosting }
    public var available: Bool { serve?.isRunning == true }
    public var connectedHost: String? { access.client?.host.components(separatedBy: ".").first }
    public var paired: [UUID: String] { Dictionary(uniqueKeysWithValues: access.peers.map { ($0.id, $0.name) }) }
    public var review: String? { pending?.issue.description }
    public private(set) var busy = false
    public private(set) var lastSync: Date?
    public private(set) var status = "Only on this Mac"
    public private(set) var problem: String?

    init(storage: DictateStorage) throws {
        self.storage = storage
        try storage.recoverProfile()
        access = try storage.privateRead(DeviceAccess.self, name: "access.json") ?? DeviceAccess()
        guard !(access.hosting && access.client != nil),
              Set(access.peers.map(\.id)).count == access.peers.count else { throw DeviceProfile.invalid }
        if hosting { status = "Starting host…" }
        if let connectedHost { status = "Paired with " + connectedHost }
    }

    private func save(_ next: DeviceAccess) throws {
        try storage.privateWrite(next, name: "access.json")
        access = next
    }

    func start() {
        guard access.hosting || access.client != nil else { return }
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func stop() {
        generation = UUID()
        loop?.cancel()
        loop = nil
        listener?.onStop = nil
        listener?.stop()
        listener = nil
        if let serve { Tailnet.unpublish(serve) }
        serve = nil
        host = nil
        pending = nil
    }

    public func disconnect() {
        do {
            let key = access.client?.key
            try save(DeviceAccess())
            stop()
            status = "Only on this Mac"
            problem = nil
            lastSync = nil
            if let key { try PairingKey.remove(key) }
        } catch { report(error) }
    }

    public func revoke(_ id: UUID) {
        do {
            var next = access
            next.peers.removeAll { $0.id == id }
            next.invitation = nil
            try save(next)
            if pending?.id == id { pending = nil }
        } catch { report(error) }
    }

    public func enableHost() async {
        guard !busy, access.client == nil else { return }
        do {
            _ = try storage.snapshot()
            var next = access
            next.hosting = true
            status = "Starting host…"
            try save(next)
            start()
        } catch { report(error) }
    }

    public func invite() throws -> String {
        guard let host, available else { throw DeviceTransport.unavailable }
        return try makeLink(host)
    }

    private func makeLink(_ name: String) throws -> String {
        var next = access
        next.hosting = true
        let link = try next.invite(host: name)
        try save(next)
        return link
    }

    private func publish() async throws {
        let name = try await Tailnet.name()
        try Task.checkCancellation()
        let server = try DeviceListener()
        listener = server
        do {
            server.onStop = { [weak self, weak server] in
                guard let self, let server, self.listener === server else { return }
                if let serve = self.serve { Tailnet.unpublish(serve) }
                self.serve = nil
                self.listener = nil
                self.status = "Host offline. Retrying automatically."
            }
            let port = try await server.start()
            let process = try await Tailnet.publish(port, host: name)
            guard !Task.isCancelled, hosting, listener === server, process.isRunning else {
                Tailnet.unpublish(process)
                throw CancellationError()
            }
            serve = process
            host = name
            server.authorized = { [weak self] token in self?.access.allows(token) == true }
            server.handler = { [weak self] token, request in
                guard let self else { throw DeviceTransport.refused }
                return try receive(token, request)
            }
            process.terminationHandler = { [weak self] process in
                Task { @MainActor in
                    guard let self, self.serve === process else { return }
                    self.listener?.stop()
                }
            }
            status = "Hosting over Tailscale"
        } catch {
            server.stop()
            if listener === server { listener = nil }
            throw error
        }
    }

    private func receive(_ token: String, _ message: DeviceRequest) throws -> DeviceReply {
        guard hosting, available else { throw DeviceTransport.refused }
        switch message {
        case .pair(let name):
            var next = access
            let secret = try next.redeem(token, name: name)
            try save(next)
            return .paired(secret)
        case .sync(let replica):
            guard let peer = access.peer(token) else { throw DeviceTransport.refused }
            do {
                let result = try apply(replica, from: peer.id)
                return pending == nil ? .profile(result) : .review
            } catch { report(error); throw error }
        }
    }

    public func pair(_ text: String) async throws {
        guard !busy, !hosting, access.client == nil else { throw DeviceLink.invalid }
        busy = true
        defer { busy = false }
        let link = try DeviceLink(text)
        _ = try storage.snapshot()
        let name = try await Tailnet.name(checkPeer: link.host)
        let response = try await DeviceTransport.send(.pair(String(name.prefix { $0 != "." })), to: link.host, token: link.invitation)
        guard case .paired(let token) = response, DeviceLink.validToken(token) else { throw DeviceLink.invalid }
        let key = UUID()
        try PairingKey.add(token, id: key)
        var next = DeviceAccess()
        next.client = DeviceAccess.Client(host: link.host, key: key)
        do { try save(next) } catch { try? PairingKey.remove(key); throw error }
        status = "Paired. Waiting for first sync."
        start()
    }

    public func sync() async {
        guard !busy, pending == nil || hosting else { return }
        busy = true
        defer { busy = false }
        let attempt = generation
        do {
            if hosting {
                if !available { try await publish() }
            } else if let client = access.client {
                let message = DeviceRequest.sync(try storage.snapshot())
                let reply = try await DeviceTransport.send(message, to: client.host, token: PairingKey.read(client.key))
                guard attempt == generation else { return }
                switch reply {
                case .profile(let replica):
                    _ = try apply(replica, from: client.key)
                    status = "Paired with " + (connectedHost ?? "host")
                case .review: status = "Review changes on the host Mac."
                case .paired: throw DeviceTransport.refused
                }
            }
            problem = nil
        } catch {
            if attempt == generation { report(error) }
        }
    }

    private func apply(_ replica: ProfileReplica, from id: UUID, choice: (ProfileReplica.Review, Bool)? = nil) throws -> ProfileReplica {
        if let pending, pending.id != id { throw DictateError.message("Resolve the pending changes first.") }
        let (merged, issues) = try storage.integrate(replica, choice: choice)
        pending = issues.first.map { (id, replica, $0) }
        refresh?()
        if issues.isEmpty { lastSync = Date() }
        return merged
    }

    public func resolve(useIncoming: Bool) {
        guard let pending else { return }
        do {
            _ = try apply(pending.replica, from: pending.id, choice: (pending.issue, useIncoming))
            problem = nil
        } catch { report(error) }
    }

    public func report(_ error: any Error) {
        problem = (error as? DictateError)?.localizedDescription ?? DeviceTransport.unavailable.localizedDescription
    }

    public func exportProfile(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(storage.profile()).write(to: url, options: .atomic)
    }

    public func previewImport(_ url: URL) throws -> String {
        preview = nil
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: DeviceProfile.limit + 1), data.count <= DeviceProfile.limit else {
            throw DeviceProfile.invalid
        }
        let profile = try JSONDecoder().decode(DeviceProfile.self, from: data).checked()
        preview = profile
        return "\(profile.dictionary.count) terms and \(profile.learned.rules.count) learned rules\n\n" +
            profile.fields.compactMap { if case .instructions = $0 { return $0.label }; return nil }.joined(separator: "\n\n")
    }
    @ObservationIgnored private var preview: DeviceProfile?

    public func finishImport(confirmed: Bool) throws {
        defer { preview = nil }
        guard confirmed, let preview else { return }
        try storage.restore(preview)
        pending = nil
        refresh?()
    }

    /// Terminal setup uses a pipe so links stay out of shell history and arguments.
    public static func configure(_ action: String) async throws {
        let devices = try DeviceSync(storage: DictateStorage())
        guard devices.access.client == nil, devices.access.peers.isEmpty else { throw DeviceLink.invalid }
        switch action {
        case "--device-host" where isatty(STDOUT_FILENO) == 0:
            _ = try devices.storage.snapshot()
            print(try devices.makeLink(await Tailnet.name()))
        case "--device-pair" where isatty(STDIN_FILENO) == 0:
            guard let line = readLine() else { throw DeviceLink.invalid }
            try await devices.pair(line)
            devices.stop()
        default: throw DeviceLink.invalid
        }
    }
}
