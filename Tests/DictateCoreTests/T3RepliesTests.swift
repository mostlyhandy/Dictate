import Foundation
import SQLite3
import Testing
@testable import DictateCore

/// A throwaway database with the two T3 tables Dictate reads, written the way T3 writes them.
private final class FakeT3 {
    let url: URL
    private var db: OpaquePointer?

    init(schema: Bool = true) {
        url = FileManager.default.temporaryDirectory.appending(path: "t3-\(UUID().uuidString).sqlite")
        sqlite3_open(url.path, &db)
        execute("PRAGMA journal_mode=WAL")
        // A database T3 has changed: real, but without the tables Dictate expects.
        guard schema else { execute("CREATE TABLE something_else (id TEXT)"); return }
        execute("""
            CREATE TABLE orchestration_v2_projection_messages (message_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
              run_id TEXT, node_id TEXT, role TEXT NOT NULL, streaming INTEGER NOT NULL, created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL, payload_json TEXT NOT NULL, search_text TEXT)
            """)
        execute("""
            CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
              ordinal INTEGER NOT NULL, provider TEXT NOT NULL, provider_thread_id TEXT, status TEXT NOT NULL,
              requested_at TEXT NOT NULL, completed_at TEXT, payload_json TEXT NOT NULL, provider_instance_id TEXT)
            """)
    }
    deinit { sqlite3_close(db); try? FileManager.default.removeItem(at: url) }

    func execute(_ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }

    static func stamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    func message(_ role: String, _ text: String, run: String, streaming: Bool = false, at date: Date = Date()) {
        let payload = String(data: try! JSONSerialization.data(withJSONObject: ["text": text]), encoding: .utf8)!
            .replacingOccurrences(of: "'", with: "''")
        execute("""
            INSERT INTO orchestration_v2_projection_messages VALUES ('\(UUID())', 'thread-1', '\(run)', NULL, '\(role)',
              \(streaming ? 1 : 0), '\(Self.stamp(date))', '\(Self.stamp(date))', '\(payload)', NULL)
            """)
    }
    func run(_ id: String, _ status: String) {
        execute("""
            INSERT OR REPLACE INTO orchestration_v2_projection_runs VALUES ('\(id)', 'thread-1', 1, 'claude', NULL,
              '\(status)', '\(Self.stamp())', NULL, '{}', NULL)
            """)
    }
}

@MainActor
private func watcher(_ fake: FakeT3) -> T3Replies {
    T3Replies(database: T3Database(url: fake.url), poll: .milliseconds(10), matchWindow: .seconds(2),
              turnLimit: .seconds(2))
}

@MainActor
private func waitFor(_ condition: () -> Bool) async {
    for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
}

@Test @MainActor func readsTheFinalAnswerWhenTheTurnCompletes() async {
    let fake = FakeT3()
    let replies = watcher(fake)
    var heard: [String] = []
    replies.onReply = { heard.append($0) }
    replies.watch(pasted: "Can you check the  build?")
    // You send it with more text around the dictation, a moment after the paste.
    try? await Task.sleep(for: .milliseconds(30))
    fake.message("user", "Hey. Can you check the build?\nThanks", run: "run-1")
    fake.run("run-1", "running")
    fake.message("assistant", "Checking now.", run: "run-1")
    fake.message("assistant", "The build passes.", run: "run-1", streaming: true, at: Date().addingTimeInterval(1))
    try? await Task.sleep(for: .milliseconds(50))
    #expect(heard.isEmpty)
    // The answer finishes streaming and the turn completes.
    fake.execute("UPDATE orchestration_v2_projection_messages SET streaming = 0 WHERE streaming = 1")
    fake.run("run-1", "completed")
    // The watch ends just after it closes the database.
    await waitFor { !heard.isEmpty && !replies.isWatching }
    #expect(heard == ["The build passes."])
    #expect(!replies.isWatching)
}

@Test @MainActor func cancelledTurnsReadNothing() async {
    let fake = FakeT3()
    let replies = watcher(fake)
    var heard: [String] = []
    replies.onReply = { heard.append($0) }
    replies.watch(pasted: "Stop that")
    fake.message("user", "Stop that", run: "run-2")
    fake.run("run-2", "running")
    fake.message("assistant", "Partial.", run: "run-2")
    fake.run("run-2", "cancelled")
    await waitFor { !replies.isWatching }
    #expect(!replies.isWatching)
    #expect(heard.isEmpty)
}

@Test @MainActor func endedTurnsStopTheWatchAtOnce() async {
    // T3 also writes `rolled_back`; the watch must end then, not poll until the turn limit.
    for status in ["cancelled", "failed", "interrupted", "rolled_back"] {
        let fake = FakeT3()
        let replies = T3Replies(database: T3Database(url: fake.url), poll: .milliseconds(10), matchWindow: .seconds(2),
                                turnLimit: .seconds(60))
        replies.watch(pasted: "Undo that")
        fake.message("user", "Undo that", run: "run-3")
        fake.run("run-3", status)
        await waitFor { !replies.isWatching }
        #expect(!replies.isWatching, "still watching after \(status)")
        replies.cancel()
    }
}

@Test @MainActor func messagesFromBeforeThePasteDontMatch() async {
    let fake = FakeT3()
    fake.message("user", "Same words", run: "old", at: Date().addingTimeInterval(-60))
    fake.run("old", "completed")
    fake.message("assistant", "Old answer.", run: "old", at: Date().addingTimeInterval(-50))
    let replies = watcher(fake)
    var heard: [String] = []
    replies.onReply = { heard.append($0) }
    replies.watch(pasted: "Same words")
    try? await Task.sleep(for: .milliseconds(150))
    #expect(heard.isEmpty)
    #expect(replies.isWatching)
    replies.cancel()
}

@Test @MainActor func aNewDictationReplacesTheWatch() async {
    let fake = FakeT3()
    let replies = watcher(fake)
    var heard: [String] = []
    replies.onReply = { heard.append($0) }
    replies.watch(pasted: "First question")
    replies.watch(pasted: "Second question")
    fake.message("user", "First question", run: "a")
    fake.run("a", "completed")
    fake.message("assistant", "Answer A.", run: "a")
    fake.message("user", "Second question", run: "b")
    fake.run("b", "completed")
    fake.message("assistant", "Answer B.", run: "b")
    await waitFor { !heard.isEmpty }
    #expect(heard == ["Answer B."])
}

@Test @MainActor func aMissingTableTurnsAutoReadOff() async {
    let fake = FakeT3(schema: false)
    let replies = watcher(fake)
    replies.watch(pasted: "Hello there")
    await waitFor { replies.disabled && !replies.isWatching }
    #expect(replies.disabled)
    #expect(!replies.isWatching)
    // Off for the session: later dictations don't start a watch.
    replies.watch(pasted: "Again")
    #expect(!replies.isWatching)
}

@Test func recentRunsReportsStatusAndReplyLength() async throws {
    let fake = FakeT3()
    fake.message("user", "Q", run: "r")
    fake.run("r", "completed")
    fake.message("assistant", "Twelve chars", run: "r")
    let runs = try await T3Database(url: fake.url).recentRuns()
    #expect(runs.map(\.status) == ["completed"])
    #expect(runs.first?.finalReplyLength == 12)
}
