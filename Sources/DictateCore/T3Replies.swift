import Foundation
import os
import SQLite3

/// Read-only queries against T3 Code's local database. Never writes, never holds a transaction.
/// Tables observed in T3 Code Beta (server 0.1.10).
public actor T3Database {
    public enum Failure: Error, Equatable {
        /// The file is missing or busy right now: try again next poll.
        case unavailable
        /// A table or column isn't where it was. T3 changed; stop asking for this session.
        case schema(String)
    }
    public struct UserMessage: Equatable, Sendable {
        public let threadID: String
        public let runID: String?
        public let createdAt: String
    }
    public struct Run: Equatable, Sendable {
        public let threadID: String
        public let status: String
        public let requestedAt: String
        public let completedAt: String?
        public let finalReplyLength: Int?
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".t3/userdata/statev2.sqlite")
    }

    private let url: URL
    private var db: OpaquePointer?

    public init(url: URL = T3Database.defaultURL) { self.url = url }

    public func close() {
        if let db { sqlite3_close_v2(db) }
        db = nil
    }

    private func connection() throws(Failure) -> OpaquePointer {
        if let db { return db }
        guard FileManager.default.fileExists(atPath: url.path) else { throw .unavailable }
        var handle: OpaquePointer?
        let uri = "file:\(url.path(percentEncoded: true))?mode=ro"
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw .unavailable
        }
        sqlite3_busy_timeout(handle, 100)
        db = handle
        return handle
    }

    /// Runs one statement and maps every row. Each call is its own short read transaction.
    private func rows<T>(_ sql: String, _ bindings: [String], _ map: (OpaquePointer) -> T) throws(Failure) -> [T] {
        let db = try connection()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            let message = String(cString: sqlite3_errmsg(db))
            sqlite3_finalize(statement)
            // Only a missing table or column means T3 changed. Anything else (busy, WAL files missing
            // while T3 restarts, I/O) is temporary: reconnect next poll.
            if message.contains("no such table") || message.contains("no such column") { throw .schema(message) }
            close()
            throw .unavailable
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }
        var result: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: result.append(map(statement))
            case SQLITE_DONE: return result
            default:
                close()
                throw .unavailable
            }
        }
    }

    private static func string(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let text = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: text)
    }

    /// The newest message you sent since `since` (ISO 8601, as T3 writes it) whose text contains `needle`.
    public func userMessage(containing needle: String, since: String) throws(Failure) -> UserMessage? {
        let rows = try rows("""
            SELECT thread_id, run_id, created_at, json_extract(payload_json, '$.text')
            FROM orchestration_v2_projection_messages
            WHERE role = 'user' AND created_at >= ?1
            ORDER BY created_at DESC LIMIT 20
            """, [since]) { statement in
            (UserMessage(threadID: Self.string(statement, 0) ?? "", runID: Self.string(statement, 1),
                         createdAt: Self.string(statement, 2) ?? ""), Self.string(statement, 3) ?? "")
        }
        return rows.first { T3Replies.normalized($0.1).contains(needle) }?.0
    }

    public func runStatus(_ runID: String) throws(Failure) -> String? {
        try rows("SELECT status FROM orchestration_v2_projection_runs WHERE run_id = ?1", [runID]) {
            Self.string($0, 0)
        }.first ?? nil
    }

    /// The turn's last finished agent message: its answer, after any progress updates.
    public func finalReply(runID: String) throws(Failure) -> String? {
        try rows("""
            SELECT json_extract(payload_json, '$.text') FROM orchestration_v2_projection_messages
            WHERE run_id = ?1 AND role = 'assistant' AND streaming = 0
            ORDER BY created_at DESC LIMIT 1
            """, [runID]) { Self.string($0, 0) }.first ?? nil
    }

    /// For `Dictate --t3-runs`: the newest runs, to check the schema still matches.
    public func recentRuns(limit: Int = 5) throws(Failure) -> [Run] {
        try rows("""
            SELECT r.thread_id, r.status, r.requested_at, r.completed_at,
                   (SELECT length(json_extract(m.payload_json, '$.text')) FROM orchestration_v2_projection_messages m
                    WHERE m.run_id = r.run_id AND m.role = 'assistant' AND m.streaming = 0
                    ORDER BY m.created_at DESC LIMIT 1)
            FROM orchestration_v2_projection_runs r ORDER BY r.requested_at DESC LIMIT ?1
            """, [String(limit)]) { statement in
            Run(threadID: Self.string(statement, 0) ?? "", status: Self.string(statement, 1) ?? "",
                requestedAt: Self.string(statement, 2) ?? "", completedAt: Self.string(statement, 3),
                finalReplyLength: sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 4)))
        }
    }
}

/// After a dictation lands in T3 Code: find the message you send with it, wait for that turn
/// to finish, and hand over the agent's answer. One turn at a time; a new dictation replaces it.
@MainActor
public final class T3Replies {
    public var onReply: ((String) -> Void)?
    /// A table or column wasn't where expected; auto-read is off until Dictate restarts.
    public private(set) var disabled = false

    private let database: T3Database
    private let poll: Duration
    private let matchWindow: Duration
    private let turnLimit: Duration
    private var task: Task<Void, Never>?
    private static let log = Logger(subsystem: "com.mostlyhandy.dictate", category: "T3Replies")

    public init(database: T3Database = T3Database(), poll: Duration = .seconds(1), matchWindow: Duration = .seconds(300),
                turnLimit: Duration = .seconds(1800)) {
        self.database = database; self.poll = poll; self.matchWindow = matchWindow
        self.turnLimit = turnLimit
    }

    public var isWatching: Bool { task != nil }

    /// Whitespace collapsed, so a pasted dictation still matches the message T3 stores.
    nonisolated static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public func watch(pasted text: String, at date: Date = Date()) {
        cancel()
        guard !disabled else { return }
        let needle = Self.normalized(text)
        guard !needle.isEmpty else { return }
        // A little slack: T3 stamps the message when it's sent, which is after the paste.
        let since = Self.iso.string(from: date.addingTimeInterval(-2))
        task = Task { [weak self] in
            await self?.follow(needle: needle, since: since)
            await self?.database.close()
            if !Task.isCancelled { self?.task = nil }
        }
    }

    private func follow(needle: String, since: String) async {
        let clock = ContinuousClock()
        do {
            // 1. The message you send with this dictation.
            let matchDeadline = clock.now + matchWindow
            var message: T3Database.UserMessage?
            // T3 may store the message a moment before linking it to its turn.
            while message?.runID == nil {
                try Task.checkCancellation()
                guard clock.now < matchDeadline else { return }
                message = try await Self.retrying { try await self.database.userMessage(containing: needle, since: since) } ?? nil
                if message?.runID == nil { try await Task.sleep(for: poll) }
            }
            guard let runID = message?.runID else { return }
            // 2. Wait for that turn to finish.
            let turnDeadline = clock.now + turnLimit
            waiting: while true {
                try Task.checkCancellation()
                guard clock.now < turnDeadline else { return }
                switch try await Self.retrying({ try await self.database.runStatus(runID) }) ?? nil {
                case "completed"?: break waiting
                case "cancelled"?, "failed"?, "interrupted"?, "rolled_back"?: return
                default:
                    try await Task.sleep(for: poll)
                }
            }
            // 3. Its answer. The final message can land a moment after the status changes.
            for attempt in 0..<5 {
                if attempt > 0 { try await Task.sleep(for: poll) }
                if let reply = try await Self.retrying({ try await self.database.finalReply(runID: runID) }) ?? nil,
                   !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // A newer dictation replaced this watch while the query ran: its answer isn't wanted.
                    try Task.checkCancellation()
                    onReply?(reply)
                    return
                }
            }
        } catch let failure as T3Database.Failure {
            if case .schema(let message) = failure {
                disabled = true
                Self.log.error("T3 auto-read is off for this session: \(message, privacy: .public)")
            }
        } catch {}
    }

    public func cancel() {
        task?.cancel(); task = nil
    }

    /// A busy database is normal while T3 writes; treat it as "nothing yet".
    private static func retrying<T>(_ body: () async throws -> T) async throws -> T? {
        do { return try await body() } catch let failure as T3Database.Failure where failure == .unavailable { return nil }
    }
}
