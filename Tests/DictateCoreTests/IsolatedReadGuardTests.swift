import Darwin
import Foundation
import Testing
@testable import DictateCore

/// A minimal Python worker that speaks `TTSWorkerProtocol` over stdin/stdout so tests can exercise
/// real process spawning, pipe framing, memory kills, timeouts, stop aborts, and crash recovery
/// without loading Kokoro.
private let fakeWorkerScript = #"""
import json, os, signal, struct, sys, time

def read_exact(fd, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = os.read(fd, n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)

def write_all(fd, data):
    view = memoryview(data)
    written = 0
    while written < len(data):
        n = os.write(fd, view[written:])
        written += n

def read_req():
    hdr_len = read_exact(0, 4)
    if hdr_len is None:
        return None
    n = struct.unpack("<I", hdr_len)[0]
    raw = read_exact(0, n)
    if raw is None:
        return None
    return json.loads(raw.decode("utf-8"))

def write_resp(obj, samples=b""):
    hdr = json.dumps(obj).encode("utf-8")
    write_all(1, struct.pack("<I", len(hdr)))
    write_all(1, hdr)
    if samples:
        write_all(1, samples)

junk = []
while True:
    req = read_req()
    if req is None:
        break
    op = req.get("op")
    if op == "shutdown":
        write_resp({"ok": True, "sampleCount": 0, "footprintMB": 10})
        break
    elif op == "prepare":
        write_resp({"ok": True, "sampleCount": 0, "footprintMB": 12})
    elif op == "synthesize":
        text = req.get("text", "")
        if "BLOAT_MEMORY" in text:
            sys.stderr.write("allocating huge buffer\n")
            sys.stderr.flush()
            # Touch ~80 MB of dirty pages so phys_footprint jumps above the test ceiling.
            buf = bytearray(80 * 1024 * 1024)
            for i in range(0, len(buf), 4096):
                buf[i] = 1
            junk.append(buf)
            time.sleep(5)
        elif "HANGFOREVER" in text:
            sys.stderr.write("simulating wedged BNNS call\n")
            sys.stderr.flush()
            time.sleep(30)
        elif "CRASH_NOW" in text:
            sys.stderr.write("fatal libBNNS simulated fault\n")
            sys.stderr.flush()
            os._exit(42)
        samples = struct.pack("<4f", 0.1, 0.2, 0.3, 0.4)
        write_resp({"ok": True, "sampleCount": 4, "wordStarts": [0.0], "synthMs": 1.0, "footprintMB": 15}, samples)
"""#

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "dictate-guard-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func writeFakeWorker(in dir: URL) throws -> URL {
    let url = dir.appending(path: "fake_worker.py")
    try fakeWorkerScript.write(to: url, atomically: true, encoding: .utf8)
    return url
}

@MainActor
private final class SilentFakeOutput: ReadOutput {
    var level: Float = 0
    var playedSamples = 0
    var onRouteChange: (() -> Void)?
    var scheduledCount = 0
    func schedule(_ samples: [Float], fadeIn: Bool, completion: @escaping @MainActor @Sendable () -> Void) throws {
        scheduledCount += 1
    }
    func play() {}
    func silence() {}
    func stop(fade: Double) async {}
}

@Test func processMemoryMeasuresSelfAndChild() throws {
    let selfBytes = ProcessMemory.footprintBytes()
    #expect((selfBytes ?? 0) > 1_000_000)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
    proc.arguments = ["5"]
    try proc.run()
    defer { Darwin.kill(proc.processIdentifier, SIGKILL); proc.waitUntilExit() }
    let childBytes = ProcessMemory.footprintBytes(pid: proc.processIdentifier)
    #expect((childBytes ?? 0) > 0)
}

@Test func workerProtocolRoundTripsSamplesAndWordStartsOverPipe() throws {
    var fds: [Int32] = [0, 0]
    #expect(pipe(&fds) == 0)
    defer { close(fds[0]); close(fds[1]) }

    let request = TTSWorkerProtocol.Request(op: .synthesize, text: "Hello world.", voice: .george, speed: 1.2)
    try TTSWorkerProtocol.writeRequest(request, to: fds[1])
    let decodedRequest = try TTSWorkerProtocol.readRequest(from: fds[0])
    #expect(decodedRequest == request)

    let samples: [Float] = [0.25, -0.5, 0.75, 0.125]
    let response = TTSWorkerProtocol.Response(ok: true, sampleCount: samples.count, wordStarts: [0.0, 0.3],
                                              synthMs: 42.5, footprintMB: 120)
    try TTSWorkerProtocol.writeResponse(response, samples: samples, to: fds[1])
    let (decodedResponse, decodedSamples) = try TTSWorkerProtocol.readResponse(from: fds[0])
    #expect(decodedResponse == response)
    #expect(decodedSamples == samples)
}

@Test func isolatedWorkerKillsRunawayMemoryAndWritesTelemetry() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let script = try writeFakeWorker(in: dir)
    let logURL = dir.appending(path: "diag.jsonl")
    let telemetry = ReadTelemetry(fileURL: logURL)
    let limits = ReadMemoryLimits(workerSoftMB: 30, workerHardMB: 45, parentSoftMB: 4_000, parentHardMB: 8_000,
                                  clauseTimeout: .seconds(10), idleUnload: .seconds(60), pollInterval: .milliseconds(50))
    let synth = IsolatedKokoroSynthesizer(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                                          workerArguments: [script.path], limits: limits, telemetry: telemetry)
    // Normal clause succeeds first.
    let ok = try await synth.synthesize("Normal clause.", voice: .heart, speed: 1.0)
    #expect(ok.samples.count == 4)

    // Bloating clause must trigger workerMemoryLimit and SIGKILL the worker.
    do {
        _ = try await synth.synthesize("BLOAT_MEMORY", voice: .heart, speed: 1.0)
        Issue.record("Expected workerMemoryLimit")
    } catch let error as ReadGuardError {
        guard case .workerMemoryLimit(let mb, let limit) = error else {
            Issue.record("Unexpected guard error: \(error)"); return
        }
        #expect(mb >= 45)
        #expect(limit == 45)
    }

    let log = try String(contentsOf: logURL, encoding: .utf8)
    #expect(log.contains("worker_memory_kill"))
    #expect(!log.contains("allocating huge buffer"))

    // After the kill, a fresh worker respawns cleanly on the next read.
    let recovered = try await synth.synthesize("Recovered.", voice: .heart, speed: 1.0)
    #expect(recovered.samples.count == 4)
    await synth.unload(reason: "test_done")
}

@Test func isolatedWorkerKillsHungClauseOnTimeout() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let script = try writeFakeWorker(in: dir)
    let logURL = dir.appending(path: "diag.jsonl")
    let telemetry = ReadTelemetry(fileURL: logURL)
    let limits = ReadMemoryLimits(workerSoftMB: 500, workerHardMB: 1_000, parentSoftMB: 4_000, parentHardMB: 8_000,
                                  clauseTimeout: .milliseconds(300), idleUnload: .seconds(60), pollInterval: .milliseconds(50))
    let synth = IsolatedKokoroSynthesizer(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                                          workerArguments: [script.path], limits: limits, telemetry: telemetry)
    do {
        _ = try await synth.synthesize("HANGFOREVER", voice: .heart, speed: 1.0)
        Issue.record("Expected workerTimeout")
    } catch let error as ReadGuardError {
        guard case .workerTimeout = error else {
            Issue.record("Unexpected guard error: \(error)"); return
        }
    }
    let log = try String(contentsOf: logURL, encoding: .utf8)
    #expect(log.contains("worker_timeout_kill"))
    #expect(!log.contains("simulating wedged BNNS call"))
    await synth.unload(reason: "test_done")
}

@Test func isolatedWorkerRecoversAfterUnexpectedCrashAndCapturesStderr() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let script = try writeFakeWorker(in: dir)
    let logURL = dir.appending(path: "diag.jsonl")
    let telemetry = ReadTelemetry(fileURL: logURL)
    let synth = IsolatedKokoroSynthesizer(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                                          workerArguments: [script.path], telemetry: telemetry)
    do {
        _ = try await synth.synthesize("CRASH_NOW", voice: .heart, speed: 1.0)
        Issue.record("Expected workerCrashed")
    } catch let error as ReadGuardError {
        guard case .workerCrashed(let status, _) = error else {
            Issue.record("Unexpected guard error: \(error)"); return
        }
        #expect(status == 42)
    }
    let log = try String(contentsOf: logURL, encoding: .utf8)
    #expect(log.contains("worker_crashed"))
    #expect(!log.contains("fatal libBNNS simulated fault"))

    // Subsequent synthesis spawns a clean worker and succeeds.
    let ok = try await synth.synthesize("Back online.", voice: .heart, speed: 1.0)
    #expect(ok.samples.count == 4)
    await synth.unload(reason: "test_done")
}

@Test @MainActor func readerStopKillsBusyWorkerPromptly() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let script = try writeFakeWorker(in: dir)
    let logURL = dir.appending(path: "diag.jsonl")
    let telemetry = ReadTelemetry(fileURL: logURL)
    let limits = ReadMemoryLimits(workerSoftMB: 500, workerHardMB: 1_000, parentSoftMB: 4_000, parentHardMB: 8_000,
                                  clauseTimeout: .seconds(30), idleUnload: .seconds(60), pollInterval: .milliseconds(50))
    let synth = IsolatedKokoroSynthesizer(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                                          workerArguments: [script.path], limits: limits, telemetry: telemetry)
    let reader = Reader(synthesizer: synth, output: SilentFakeOutput(), telemetry: telemetry, limits: limits)
    #expect(reader.read("HANGFOREVER"))
    try await Task.sleep(for: .milliseconds(150))
    let start = ContinuousClock.now
    reader.stop(fade: 0)
    #expect(reader.phase == .idle)
    // Wait up to 2s for abortInFlight to kill the wedged worker and record telemetry.
    for _ in 0..<40 {
        if let log = try? String(contentsOf: logURL, encoding: .utf8), log.contains("worker_abort_kill") { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    let elapsed = ContinuousClock.now - start
    #expect(elapsed < .seconds(2))
    let log = try String(contentsOf: logURL, encoding: .utf8)
    #expect(log.contains("worker_abort_kill"))
    await synth.unload(reason: "test_done")
}

@Test @MainActor func parentMemoryWatchdogStopsReadAndRecordsIncident() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let logURL = dir.appending(path: "diag.jsonl")
    let telemetry = ReadTelemetry(fileURL: logURL)
    let limits = ReadMemoryLimits(workerSoftMB: 500, workerHardMB: 1_000, parentSoftMB: 100, parentHardMB: 200)

    final class SlowFakeSynth: ReadSynthesizer {
        func prepare(warm: Bool) async throws {}
        func synthesize(_ text: String, voice: ReadVoice, speed: Float) async throws -> Speech {
            try await Task.sleep(for: .seconds(5))
            return Speech(samples: [0.1, 0.2])
        }
    }

    let reader = Reader(synthesizer: SlowFakeSynth(), output: SilentFakeOutput(), telemetry: telemetry,
                        limits: limits, parentFootprintMB: { 250 })
    var failure: String?
    reader.onFailure = { failure = $0 }
    #expect(reader.read("This is a long sentence that stays active while memory spikes."))
    for _ in 0..<30 where failure == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(failure == ReadGuardError.parentMemoryLimit(footprintMB: 250, limitMB: 200).userMessage)
    #expect(reader.phase == .idle)
    let log = try String(contentsOf: logURL, encoding: .utf8)
    #expect(log.contains("parent_memory_limit"))
}

@Test func unpunctuatedLongSentencesSplitAtWordBoundaries() {
    let words = Array(repeating: "alpha", count: 60)
    let sentence = words.joined(separator: " ") + "."
    let clauses = ReadText.clauses(from: sentence)
    #expect(clauses.count > 1)
    #expect(clauses.allSatisfy { $0.text.count <= ReadText.maxUnpunctuatedClauseLength })
    #expect(clauses.flatMap(\.words).count == 60)
}

@Test func telemetryRotatesWhenExceedingMaxBytes() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let logURL = dir.appending(path: "diag.jsonl")
    let telemetry = ReadTelemetry(fileURL: logURL, maxBytes: 2_048)
    for i in 0..<40 {
        telemetry.recordIncident(event: "test_event_\(i)", detail: String(repeating: "x", count: 80))
    }
    let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
    let size = (attrs[.size] as? Int) ?? 0
    #expect(size > 0 && size <= 3_000)
}

@Test func readingIncidentsOmitTextAndRetainDiagnosticCounts() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "diagnostics.jsonl")
    let telemetry = ReadTelemetry(fileURL: file)
    let sentence = "PrivateSentinel is deliberately absent from diagnostics."
    let clause = try #require(ReadText.clauses(from: sentence).first)
    telemetry.recordClause(index: 0, clause: clause, synthMs: 12, audioSeconds: 1, workerMB: 80, pendingBuffers: 0)
    telemetry.recordIncident(event: "test_crash", detail: "Worker exited", exitStatus: 42)
    let log = try String(contentsOf: file, encoding: .utf8)
    #expect(log.contains("recentClauses"))
    #expect(log.contains("synthMs"))
    #expect(log.contains("exitStatus"))
    #expect(!log.contains("PrivateSentinel"))
    #expect(!log.contains("workerStderr"))
}
