import AppKit
import Foundation

/// Use the user's existing macOS Tailscale installation. The command is scoped
/// to a single foreground Serve mapping. Never reset, replace, or enable Funnel.
enum Tailnet {
    private static let cli = URL(fileURLWithPath: "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
    private static let setup = DictateError.message("Open Tailscale and enable MagicDNS and HTTPS for this tailnet.")
    private static let occupied = DictateError.message("Dictate’s HTTPS port is in use. No existing route was changed.")

    private static func process(_ args: [String]) -> Process {
        let command = Process()
        command.executableURL = cli
        command.arguments = args
        command.standardInput = FileHandle.nullDevice
        command.standardOutput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        return command
    }

    private static func query(_ args: [String]) async throws -> Data {
        try await Task.detached(priority: .utility) {
            let command = process(args)
            let pipe = Pipe()
            command.standardOutput = pipe
            try command.run()
            let timer = DispatchWorkItem { if command.isRunning { command.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: timer)
            defer { timer.cancel() }
            let data = try pipe.fileHandleForReading.readToEnd()
            command.waitUntilExit()
            guard command.terminationStatus == 0, let data else { throw setup }
            return data
        }.value
    }

    static func name(checkPeer: String? = nil) async throws -> String {
        struct Node: Decodable { let DNSName: String }
        struct Status: Decodable {
            let BackendState: String
            let CertDomains: [String]?
            let node: Node
            let Peer: [String: Node]?
            enum CodingKeys: String, CodingKey { case BackendState, CertDomains, node = "Self", Peer }
        }
        let status = try JSONDecoder().decode(Status.self, from: await query(["status", "--json"]))
        let name = status.node.DNSName.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard status.BackendState == "Running", DeviceLink.validHost(name), status.CertDomains?.isEmpty == false else { throw setup }
        if let peer = checkPeer {
            guard peer != name, peer.drop(while: { $0 != "." }) == name.drop(while: { $0 != "." }),
                  status.Peer?.values.contains(where: { $0.DNSName == peer + "." }) == true else {
                throw DictateError.message("Choose a different Mac on your own tailnet.")
            }
        }
        return name
    }

    private struct Serve: Decodable {
        struct Site: Decodable {
            struct Handler: Decodable { let Proxy: String? }
            let Handlers: [String: Handler]?
        }
        struct Port: Decodable { let HTTPS: Bool? }
        let TCP: [String: Port]?
        let Web: [String: Site]?
        let AllowFunnel: [String: Bool]?
        let Foreground: [String: Serve]?

        var routes: [Serve] { [self] + (Foreground?.values.flatMap(\.routes) ?? []) }
    }

    private static func routes() async throws -> [Serve] {
        try JSONDecoder().decode(Serve.self, from: await query(["serve", "status", "--json"])).routes
    }

    static func publish(_ port: UInt16, host: String) async throws -> Process {
        let https = String(DeviceLink.port), site = host + ":" + https
        let target = "http://127.0.0.1:\(port)"
        let before = try await routes()
        guard before.allSatisfy({ $0.TCP?[https] == nil && $0.Web?[site] == nil && $0.AllowFunnel?[site] != true })
        else { throw occupied }
        try Task.checkCancellation()
        guard let executable = Bundle.main.executableURL else { throw setup }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--device-serve", String(port)]
        process.standardInput = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                guard process.isRunning else { throw setup }
                let after = try await routes()
                guard after.allSatisfy({ $0.AllowFunnel?[site] != true }) else { throw occupied }
                if after.contains(where: { $0.TCP?[https]?.HTTPS == true && $0.Web?[site]?.Handlers?["/"]?.Proxy == target }) {
                    return process
                }
            }
            throw setup
        } catch {
            unpublish(process)
            throw error
        }
    }

    static func unpublish(_ process: Process) {
        try? (process.standardInput as? Pipe)?.fileHandleForWriting.close()
    }

    // The kernel closes the pipe even if the GUI crashes. The supervisor owns
    // exactly the foreground CLI it spawned and never clears another Serve route.
    static func supervise(_ child: Process, input: FileHandle) async throws -> Int32 {
        try child.run()
        input.readabilityHandler = { handle in
            _ = handle.availableData
            handle.readabilityHandler = nil
            if child.isRunning { child.terminate() }
        }
        defer { input.readabilityHandler = nil }
        return await Task.detached {
            child.waitUntilExit()
            return child.terminationStatus
        }.value
    }

    static func runServe(_ port: UInt16) async throws -> Int32 {
        let server = process(["serve", "--https=" + String(DeviceLink.port), "http://127.0.0.1:\(port)"])
        return try await supervise(server, input: .standardInput)
    }
}

extension DeviceSync {
    public static func serveWhileAttached(port: UInt16) async -> Int32 {
        guard port > 0, isatty(STDIN_FILENO) == 0,
              let parent = NSRunningApplication(processIdentifier: getppid()),
              let executable = Bundle.main.executableURL, parent.executableURL == executable else { return 1 }
        do { return try await Tailnet.runServe(port) }
        catch { return 1 }
    }
}
