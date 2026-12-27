import Darwin
import Foundation
import os
import Synchronization

/// Process physical footprint (`phys_footprint`, matching Activity Monitor and macOS jetsam)
/// for either the current process or a child PID.
public enum ProcessMemory {
    public static var physicalMemoryBytes: UInt64 { ProcessInfo.processInfo.physicalMemory }

    public static func footprintBytes(pid: pid_t = getpid()) -> UInt64? {
        if pid == getpid() {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : nil
        }
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? usage.ri_phys_footprint : nil
    }

    public static func footprintMB(pid: pid_t = getpid()) -> Int? {
        footprintBytes(pid: pid).map { Int($0 / 1_048_576) }
    }
}

/// Memory and time guardrails for local TTS reading, scaled to the host's physical RAM.
public struct ReadMemoryLimits: Sendable, Equatable {
    /// Recycle the isolated TTS worker once it crosses this footprint (between reads, or mid-read past +250 MB).
    public let workerSoftMB: Int
    /// Immediately SIGKILL the isolated TTS worker if it crosses this footprint.
    public let workerHardMB: Int
    /// Log a warning snapshot if the Dictate app itself crosses this footprint while reading.
    public let parentSoftMB: Int
    /// Stop reading immediately if the Dictate app itself crosses this footprint while reading.
    public let parentHardMB: Int
    /// Maximum wall time allowed for synthesizing a single clause before killing the worker.
    public let clauseTimeout: Duration
    /// Shut down an idle TTS worker after this long so all Kokoro/Espresso memory returns to macOS.
    public let idleUnload: Duration
    /// Poll interval for the worker memory watchdog.
    public let pollInterval: Duration

    public init(workerSoftMB: Int, workerHardMB: Int, parentSoftMB: Int, parentHardMB: Int,
                clauseTimeout: Duration = .seconds(25), idleUnload: Duration = .seconds(300),
                pollInterval: Duration = .milliseconds(250)) {
        self.workerSoftMB = workerSoftMB
        self.workerHardMB = workerHardMB
        self.parentSoftMB = parentSoftMB
        self.parentHardMB = parentHardMB
        self.clauseTimeout = clauseTimeout
        self.idleUnload = idleUnload
        self.pollInterval = pollInterval
    }

    public static func defaults(physicalMemoryBytes: UInt64 = ProcessMemory.physicalMemoryBytes) -> ReadMemoryLimits {
        let ramMB = Int(physicalMemoryBytes / 1_048_576)
        // On an 8 GB MacBook Air: worker soft 1800 MB, hard 2400 MB; parent soft 1200 MB, hard 1800 MB.
        // Kokoro peaks around ~1.1-1.55 GB on long/varied reads; 2.4 GB catches runaway leaks long before swap thrash.
        let workerSoft = min(2_000, max(1_400, ramMB * 22 / 100))
        let workerHard = min(3_000, max(2_200, ramMB * 30 / 100))
        let parentSoft = min(1_500, max(1_100, ramMB * 15 / 100))
        let parentHard = min(2_400, max(1_700, ramMB * 22 / 100))
        return ReadMemoryLimits(workerSoftMB: workerSoft, workerHardMB: workerHard,
                                parentSoftMB: parentSoft, parentHardMB: parentHard)
    }
}

/// Fatal safety-valve errors that must stop the current read with a clear user message instead of
/// retrying or silently skipping clauses.
public enum ReadGuardError: Error, Sendable, Equatable {
    case workerMemoryLimit(footprintMB: Int, limitMB: Int)
    case workerTimeout(seconds: Int)
    case workerCrashed(status: Int32, signal: Int32?)
    case parentMemoryLimit(footprintMB: Int, limitMB: Int)
    case systemMemoryPressure

    public var userMessage: String {
        switch self {
        case .workerMemoryLimit: "Reading stopped: voice used too much memory"
        case .workerTimeout: "Reading stopped: voice took too long"
        case .workerCrashed: "Reading stopped: voice process exited"
        case .parentMemoryLimit: "Reading stopped: Dictate memory too high"
        case .systemMemoryPressure: "Reading stopped: Mac memory is low"
        }
    }
}

/// Bounded JSONL flight recorder for reading sessions (`read-diagnostics.jsonl`).
/// Record counts and timing without retaining the text being read or worker output.
public final class ReadTelemetry: Sendable {
    public struct ClauseRecord: Codable, Sendable, Equatable {
        public let index: Int
        public let chars: Int
        public let words: Int
        public let synthMs: Int?
        public let audioSeconds: Double?
        public let workerMB: Int?
        public let parentMB: Int?
    }

    private struct EventLine: Encodable {
        let timestamp: String
        let event: String
        let app: String?
        let detail: String?
        let reason: String?
        let totalChars: Int?
        let totalClauses: Int?
        let maxClauseChars: Int?
        let clauseIndex: Int?
        let voice: String?
        let speed: Float?
        let parentMB: Int?
        let workerMB: Int?
        let peakParentMB: Int?
        let peakWorkerMB: Int?
        let pendingBuffers: Int?
        let synthMs: Int?
        let audioSeconds: Double?
        let exitStatus: Int32?
        let terminationSignal: Int32?
        let recentClauses: [ClauseRecord]?
    }

    private struct State {
        var recent: [ClauseRecord] = []
        var lastLoggedMB: Int = 0
        var peakParentMB: Int = 0
        var peakWorkerMB: Int = 0
    }

    public let fileURL: URL
    private let maxBytes: Int
    private let state = Mutex(State())
    private let fileLock = Mutex(())
    private let logger = Logger(subsystem: "com.mostlyhandy.dictate", category: "Reader")

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: Installation.current.supportPath).appending(path: "read-diagnostics.jsonl")
    }

    public init(fileURL: URL = ReadTelemetry.defaultURL, maxBytes: Int = 1_048_576) {
        self.fileURL = fileURL
        self.maxBytes = maxBytes
    }

    public func beginRead(app: String?, totalChars: Int, clauses: [ReadClause], voice: ReadVoice, speed: Float,
                          workerMB: Int?) {
        let parentMB = ProcessMemory.footprintMB()
        let maxChars = clauses.map(\.text.count).max() ?? 0
        state.withLock {
            $0.recent = []
            $0.lastLoggedMB = (parentMB ?? 0) + (workerMB ?? 0)
            $0.peakParentMB = parentMB ?? 0
            $0.peakWorkerMB = workerMB ?? 0
        }
        write(EventLine(timestamp: Self.isoNow(), event: "read_start", app: app, detail: nil, reason: nil,
                        totalChars: totalChars, totalClauses: clauses.count, maxClauseChars: maxChars,
                        clauseIndex: nil, voice: voice.rawValue, speed: speed, parentMB: parentMB,
                        workerMB: workerMB, peakParentMB: parentMB, peakWorkerMB: workerMB,
                        pendingBuffers: nil, synthMs: nil, audioSeconds: nil, exitStatus: nil,
                        terminationSignal: nil, recentClauses: nil))
    }

    public func recordClause(index: Int, clause: ReadClause, synthMs: Double?, audioSeconds: Double?,
                             workerMB: Int?, pendingBuffers: Int?) {
        let parentMB = ProcessMemory.footprintMB()
        let record = ClauseRecord(index: index, chars: clause.text.count, words: clause.words.count,
                                  synthMs: synthMs.map { Int($0.rounded()) },
                                  audioSeconds: audioSeconds.map { ($0 * 100).rounded() / 100 },
                                  workerMB: workerMB, parentMB: parentMB)
        let shouldLog: (log: Bool, peakParent: Int, peakWorker: Int) = state.withLock { s in
            s.recent.append(record)
            if s.recent.count > 8 { s.recent.removeFirst(s.recent.count - 8) }
            if let parentMB, parentMB > s.peakParentMB { s.peakParentMB = parentMB }
            if let workerMB, workerMB > s.peakWorkerMB { s.peakWorkerMB = workerMB }
            let combined = (parentMB ?? 0) + (workerMB ?? 0)
            let jumped = abs(combined - s.lastLoggedMB) >= 100
            let slow = (synthMs ?? 0) >= 2_000
            let periodic = index == 0 || (index + 1) % 10 == 0
            if jumped || slow || periodic {
                s.lastLoggedMB = combined
                return (true, s.peakParentMB, s.peakWorkerMB)
            }
            return (false, s.peakParentMB, s.peakWorkerMB)
        }
        guard shouldLog.log else { return }
        write(EventLine(timestamp: Self.isoNow(), event: "clause", app: nil, detail: nil, reason: nil,
                        totalChars: nil, totalClauses: nil, maxClauseChars: nil, clauseIndex: index,
                        voice: nil, speed: nil, parentMB: parentMB, workerMB: workerMB,
                        peakParentMB: shouldLog.peakParent, peakWorkerMB: shouldLog.peakWorker,
                        pendingBuffers: pendingBuffers, synthMs: record.synthMs, audioSeconds: record.audioSeconds,
                        exitStatus: nil, terminationSignal: nil, recentClauses: nil))
    }

    public func recordEnd(reason: String, clauseIndex: Int, totalClauses: Int, workerMB: Int?) {
        let parentMB = ProcessMemory.footprintMB()
        let peaks = state.withLock { s -> (Int, Int) in
            if let parentMB, parentMB > s.peakParentMB { s.peakParentMB = parentMB }
            if let workerMB, workerMB > s.peakWorkerMB { s.peakWorkerMB = workerMB }
            return (s.peakParentMB, s.peakWorkerMB)
        }
        write(EventLine(timestamp: Self.isoNow(), event: "read_end", app: nil, detail: nil, reason: reason,
                        totalChars: nil, totalClauses: totalClauses, maxClauseChars: nil, clauseIndex: clauseIndex,
                        voice: nil, speed: nil, parentMB: parentMB, workerMB: workerMB,
                        peakParentMB: peaks.0, peakWorkerMB: peaks.1, pendingBuffers: nil, synthMs: nil,
                        audioSeconds: nil, exitStatus: nil, terminationSignal: nil, recentClauses: nil))
    }

    /// High-signal snapshot written synchronously on guard trips, worker kills, timeouts, or crashes.
    public func recordIncident(event: String, detail: String, workerMB: Int? = nil,
                               exitStatus: Int32? = nil, signal: Int32? = nil) {
        let parentMB = ProcessMemory.footprintMB()
        let snapshot = state.withLock { s -> ([ClauseRecord], Int, Int) in
            if let parentMB, parentMB > s.peakParentMB { s.peakParentMB = parentMB }
            if let workerMB, workerMB > s.peakWorkerMB { s.peakWorkerMB = workerMB }
            return (s.recent, s.peakParentMB, s.peakWorkerMB)
        }
        logger.error("[\(event, privacy: .public)] \(detail, privacy: .private) parentMB=\(parentMB ?? -1) workerMB=\(workerMB ?? -1)")
        write(EventLine(timestamp: Self.isoNow(), event: event, app: nil, detail: detail, reason: nil,
                        totalChars: nil, totalClauses: nil, maxClauseChars: nil, clauseIndex: nil,
                        voice: nil, speed: nil, parentMB: parentMB, workerMB: workerMB,
                        peakParentMB: snapshot.1, peakWorkerMB: snapshot.2, pendingBuffers: nil,
                        synthMs: nil, audioSeconds: nil, exitStatus: exitStatus, terminationSignal: signal,
                        recentClauses: snapshot.0),
              flushToDisk: true)
    }

    private func write(_ line: EventLine, flushToDisk: Bool = false) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(line) else { return }
        data.append(0x0A)
        fileLock.withLock { _ in
            do {
                let dir = fileURL.deletingLastPathComponent()
                if !FileManager.default.fileExists(atPath: dir.path) {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                }
                if !FileManager.default.fileExists(atPath: fileURL.path) {
                    try Data().write(to: fileURL)
                } else if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                          let size = attrs[.size] as? Int, size > maxBytes {
                    rotate()
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                if flushToDisk { try? handle.synchronize() }
            } catch {
                logger.error("Failed to write read telemetry: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func rotate() {
        guard let existing = try? Data(contentsOf: fileURL), existing.count > maxBytes / 2 else { return }
        let start = existing.count - maxBytes / 2
        let cut = existing[start...].firstIndex(of: 0x0A).map { $0 + 1 } ?? start
        try? Data(existing[cut...]).write(to: fileURL, options: .atomic)
    }

    private static func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
