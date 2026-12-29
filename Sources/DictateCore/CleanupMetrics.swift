import Foundation

/// Fixed categories only. Never put model output, cursor content, or error descriptions in metrics.
public enum AgentIssue: String, Codable, Sendable, CaseIterable {
    case literal = "changed literal text"
    case instruction = "changed an instruction or approval"
    case ambiguous = "rewrote ambiguous approval language"
    case condition = "removed a condition or qualification"
    case target = "changed a named target"
    case quantity = "changed a number or version"
    case wording = "changed the words or their order"
    case structure = "repeated cursor text or lost transcript coverage"
    case preference = "removed a phrase you chose to keep"
}

public struct CleanupTrace: Codable, Sendable {
    public internal(set) var issues: [AgentIssue] = []
    public internal(set) var retries = 0
    public internal(set) var partial = false
    public internal(set) var failures: [CleanupFallback.Kind] = []

    mutating func include(_ other: Self) {
        issues += other.issues
        retries += other.retries
        partial = partial || other.partial
        failures += other.failures
    }
}

/// Per-installation totals, independent of history retention. No event log or identifiers.
public struct CleanupMetrics: Codable, Sendable {
    public private(set) var attempts = 0
    public private(set) var retries = 0
    public private(set) var recovered = 0
    public private(set) var partial = 0
    public private(set) var fallbacks = 0
    public private(set) var issues: [AgentIssue: Int] = [:]
    public private(set) var failures: [CleanupFallback.Kind: Int] = [:]
    private var totalMs = 0.0
    public var meanMs: Double { attempts == 0 ? 0 : totalMs / Double(attempts) }

    mutating func record(_ trace: CleanupTrace, fallback: Bool, milliseconds: Double) {
        attempts += 1
        totalMs += milliseconds
        retries += trace.retries
        if fallback { fallbacks += 1 }
        else if trace.partial { partial += 1 }
        else if trace.retries > 0 { recovered += 1 }
        for issue in trace.issues { issues[issue, default: 0] += 1 }
        for failure in trace.failures { failures[failure, default: 0] += 1 }
    }

    private static let key = "agentCleanupMetrics.v1"
    static func load(_ defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key) else { return Self() }
        return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
