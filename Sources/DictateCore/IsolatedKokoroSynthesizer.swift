import Darwin
import Foundation
import Synchronization

/// Length-prefixed binary/JSON framing over dedicated pipes between `Dictate.app` and `Dictate --tts-worker`.
public enum TTSWorkerProtocol {
    public struct Request: Codable, Sendable, Equatable {
        public enum Op: String, Codable, Sendable { case prepare, synthesize, shutdown }
        public let op: Op
        public let warm: Bool?
        public let text: String?
        public let voice: ReadVoice?
        public let speed: Float?

        public init(op: Op, warm: Bool? = nil, text: String? = nil, voice: ReadVoice? = nil, speed: Float? = nil) {
            self.op = op; self.warm = warm; self.text = text; self.voice = voice; self.speed = speed
        }
    }

    public struct Response: Codable, Sendable, Equatable {
        public let ok: Bool
        public let error: String?
        public let sampleCount: Int
        public let wordStarts: [Double]?
        public let synthMs: Double?
        public let footprintMB: Int?

        public init(ok: Bool, error: String? = nil, sampleCount: Int = 0, wordStarts: [Double]? = nil,
                    synthMs: Double? = nil, footprintMB: Int? = nil) {
            self.ok = ok; self.error = error; self.sampleCount = sampleCount
            self.wordStarts = wordStarts; self.synthMs = synthMs; self.footprintMB = footprintMB
        }
    }

    public enum FrameError: Error, Equatable {
        case eof
        case invalidLength(Int)
        case ioError(Int32)
    }

    /// Cap header size at 1 MB and PCM payload at 256 MB (~45 min of 24 kHz mono Float32) to prevent corrupt-frame OOM.
    static let maxHeaderBytes = 1_048_576
    static let maxSampleCount = 64_000_000

    public static func writeRequest(_ request: Request, to fd: Int32) throws {
        let header = try JSONEncoder().encode(request)
        try writeLengthPrefixed(header, to: fd)
    }

    public static func readRequest(from fd: Int32) throws -> Request {
        let header = try readLengthPrefixed(from: fd, maxBytes: maxHeaderBytes)
        return try JSONDecoder().decode(Request.self, from: header)
    }

    public static func writeResponse(_ response: Response, samples: [Float] = [], to fd: Int32) throws {
        let header = try JSONEncoder().encode(response)
        try writeLengthPrefixed(header, to: fd)
        if !samples.isEmpty {
            try samples.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                try writeAll(base, count: raw.count, to: fd)
            }
        }
    }

    public static func readResponse(from fd: Int32) throws -> (Response, [Float]) {
        let header = try readLengthPrefixed(from: fd, maxBytes: maxHeaderBytes)
        let response = try JSONDecoder().decode(Response.self, from: header)
        guard response.sampleCount >= 0, response.sampleCount <= maxSampleCount else {
            throw FrameError.invalidLength(response.sampleCount)
        }
        if response.sampleCount == 0 { return (response, []) }
        var samples = [Float](repeating: 0, count: response.sampleCount)
        let byteCount = response.sampleCount * MemoryLayout<Float>.size
        try samples.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            try readExact(base, count: byteCount, from: fd)
        }
        return (response, samples)
    }

    private static func writeLengthPrefixed(_ data: Data, to fd: Int32) throws {
        var len = UInt32(data.count).littleEndian
        try withUnsafeBytes(of: &len) { raw in
            try writeAll(raw.baseAddress!, count: 4, to: fd)
        }
        if !data.isEmpty {
            try data.withUnsafeBytes { raw in
                try writeAll(raw.baseAddress!, count: data.count, to: fd)
            }
        }
    }

    private static func readLengthPrefixed(from fd: Int32, maxBytes: Int) throws -> Data {
        var lenLE: UInt32 = 0
        try withUnsafeMutableBytes(of: &lenLE) { raw in
            try readExact(raw.baseAddress!, count: 4, from: fd)
        }
        let len = Int(UInt32(littleEndian: lenLE))
        guard len > 0, len <= maxBytes else { throw FrameError.invalidLength(len) }
        var data = Data(count: len)
        try data.withUnsafeMutableBytes { raw in
            try readExact(raw.baseAddress!, count: len, from: fd)
        }
        return data
    }

    private static func writeAll(_ pointer: UnsafeRawPointer, count: Int, to fd: Int32) throws {
        var written = 0
        while written < count {
            let n = Darwin.write(fd, pointer.advanced(by: written), count - written)
            if n > 0 { written += n; continue }
            if n == -1, errno == EINTR { continue }
            throw FrameError.ioError(errno)
        }
    }

    private static func readExact(_ pointer: UnsafeMutableRawPointer, count: Int, from fd: Int32) throws {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, pointer.advanced(by: offset), count - offset)
            if n > 0 { offset += n; continue }
            if n == 0 { throw FrameError.eof }
            if n == -1, errno == EINTR { continue }
            throw FrameError.ioError(errno)
        }
    }
}

/// Entry point for `Dictate --tts-worker`: runs `KokoroSynthesizer` in an isolated child process.
/// Any stray stdout writes from Core ML / FluidAudio are routed to stderr so the binary frame pipe
/// stays clean. Exits immediately on EOF if the parent exits or crashes.
public enum TTSWorkerServer {
    public static func run(synthesizer: any ReadSynthesizer = KokoroSynthesizer()) async -> Int32 {
        _ = signal(SIGPIPE, SIG_IGN)
        // Reserve a private copy of stdout for protocol replies, then point fd 1 at stderr so
        // third-party prints can never corrupt the binary pipe.
        let replyFD = dup(STDOUT_FILENO)
        guard replyFD >= 0 else { return 1 }
        _ = dup2(STDERR_FILENO, STDOUT_FILENO)
        defer { close(replyFD) }

        while true {
            let request: TTSWorkerProtocol.Request
            do {
                request = try TTSWorkerProtocol.readRequest(from: STDIN_FILENO)
            } catch TTSWorkerProtocol.FrameError.eof {
                return 0
            } catch {
                return 1
            }

            switch request.op {
            case .shutdown:
                try? TTSWorkerProtocol.writeResponse(
                    TTSWorkerProtocol.Response(ok: true, footprintMB: ProcessMemory.footprintMB()),
                    to: replyFD
                )
                return 0
            case .prepare:
                do {
                    try await synthesizer.prepare(warm: request.warm ?? false)
                    try TTSWorkerProtocol.writeResponse(
                        TTSWorkerProtocol.Response(ok: true, footprintMB: ProcessMemory.footprintMB()),
                        to: replyFD
                    )
                } catch {
                    try? TTSWorkerProtocol.writeResponse(
                        TTSWorkerProtocol.Response(ok: false, error: error.localizedDescription,
                                                   footprintMB: ProcessMemory.footprintMB()),
                        to: replyFD
                    )
                }
            case .synthesize:
                guard let text = request.text, let voice = request.voice else {
                    try? TTSWorkerProtocol.writeResponse(
                        TTSWorkerProtocol.Response(ok: false, error: "Missing text or voice"),
                        to: replyFD
                    )
                    continue
                }
                let speed = request.speed ?? 1.0
                let start = ContinuousClock.now
                do {
                    let speech = try await synthesizer.synthesize(text, voice: voice, speed: speed)
                    let elapsed = ContinuousClock.now - start
                    let ms = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
                    try TTSWorkerProtocol.writeResponse(
                        TTSWorkerProtocol.Response(ok: true, sampleCount: speech.samples.count,
                                                   wordStarts: speech.wordStarts, synthMs: ms,
                                                   footprintMB: ProcessMemory.footprintMB()),
                        samples: speech.samples,
                        to: replyFD
                    )
                } catch {
                    try? TTSWorkerProtocol.writeResponse(
                        TTSWorkerProtocol.Response(ok: false, error: error.localizedDescription,
                                                   footprintMB: ProcessMemory.footprintMB()),
                        to: replyFD
                    )
                }
            }
        }
    }
}

/// Runs Kokoro synthesis inside a dedicated child process (`Dictate --tts-worker`) guarded by a
/// hard physical-footprint watchdog, per-clause timeout, idle unload, and system memory-pressure
/// response. If Core ML / BNNS ever leaks, hangs, or segfaults, the kernel reclaims 100% of the
/// worker's memory on `SIGKILL` without touching `Dictate.app` or stalling the Mac.
public actor IsolatedKokoroSynthesizer: ReadSynthesizer {
    private final class WorkerHandle: @unchecked Sendable {
        let process: Process
        let pid: pid_t
        let stdinPipe: Pipe
        let stdoutPipe: Pipe
        private let trip = Mutex<ReadGuardError?>(nil)
        private let aborted = Mutex(false)
        private let inFlightSince = Mutex<ContinuousClock.Instant?>(nil)
        private let lastFootprint = Mutex<Int?>(nil)
        private let killed = Mutex(false)

        init(executableURL: URL, arguments: [String]) throws {
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "FORCE_COLOR")
            env.removeValue(forKey: "COLORTERM")
            env.removeValue(forKey: "CLICOLOR_FORCE")
            process.environment = env

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = FileHandle.nullDevice

            try process.run()
            self.process = process
            self.pid = process.processIdentifier
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
        }

        var isRunning: Bool { process.isRunning }
        var inFlightStart: ContinuousClock.Instant? { inFlightSince.withLock { $0 } }
        var guardTrip: ReadGuardError? { trip.withLock { $0 } }
        var wasAborted: Bool { aborted.withLock { $0 } }
        var footprintMB: Int? { lastFootprint.withLock { $0 } }

        func markInFlight(_ active: Bool) {
            inFlightSince.withLock { $0 = active ? ContinuousClock.now : nil }
        }

        func recordFootprint(_ mb: Int?) {
            if let mb { lastFootprint.withLock { $0 = mb } }
        }

        /// Immediately SIGKILL this exact captured worker PID. Leaves parent pipe FDs open until
        /// `deinit` so an in-flight `read()` on `ioQueue` wakes cleanly with EOF rather than racing `close()`.
        func forceKill(reason: ReadGuardError?, abortedByStop: Bool = false) {
            if abortedByStop { aborted.withLock { $0 = true } }
            if let reason {
                trip.withLock { if $0 == nil { $0 = reason } }
            }
            let shouldKill = killed.withLock { already -> Bool in
                if already { return false }
                already = true
                return true
            }
            if shouldKill, process.isRunning {
                Darwin.kill(pid, SIGKILL)
            }
        }

        deinit {
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
        }
    }

    private let executableURL: URL
    private let workerArguments: [String]
    private let limits: ReadMemoryLimits
    private let telemetry: ReadTelemetry?
    private let ioQueue = DispatchQueue(label: "com.mostlyhandy.dictate.tts-worker-io")
    private let watchdogQueue = DispatchQueue(label: "com.mostlyhandy.dictate.tts-worker-watchdog")

    private var worker: WorkerHandle?
    private var warmed = false
    private var needsRecycleWhenIdle = false
    private var watchdogTimer: DispatchSourceTimer?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var idleTask: Task<Void, Never>?
    private var onCriticalPressure: (@Sendable () -> Void)?

    public init(executableURL: URL? = nil, workerArguments: [String] = ["--tts-worker"],
                limits: ReadMemoryLimits = .defaults(), telemetry: ReadTelemetry? = nil) {
        _ = signal(SIGPIPE, SIG_IGN)
        self.executableURL = executableURL
            ?? Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0])
        self.workerArguments = workerArguments
        self.limits = limits
        self.telemetry = telemetry
    }

    deinit {
        watchdogTimer?.cancel()
        pressureSource?.cancel()
        idleTask?.cancel()
        worker?.forceKill(reason: nil)
    }

    public func setMemoryPressureHandler(_ handler: (@Sendable () -> Void)?) {
        onCriticalPressure = handler
        installPressureMonitorIfNeeded()
    }

    public func currentWorkerFootprintMB() -> Int? {
        guard let worker, worker.isRunning else { return nil }
        let mb = ProcessMemory.footprintMB(pid: worker.pid)
        worker.recordFootprint(mb)
        return mb ?? worker.footprintMB
    }

    public func prepare(warm: Bool) async throws {
        installPressureMonitorIfNeeded()
        cancelIdleTimer()
        let handle = try ensureWorker()
        guard !warm || !warmed else {
            scheduleIdleUnload()
            return
        }
        let (response, _) = try await send(
            TTSWorkerProtocol.Request(op: .prepare, warm: warm),
            over: handle,
            timeoutEnabled: false
        )
        guard response.ok else {
            throw DictateError.message(response.error ?? "Failed to load Kokoro worker")
        }
        handle.recordFootprint(response.footprintMB)
        if warm { warmed = true }
        scheduleIdleUnload()
    }

    public func synthesize(_ text: String, voice: ReadVoice, speed: Float) async throws -> Speech {
        installPressureMonitorIfNeeded()
        cancelIdleTimer()
        if needsRecycleWhenIdle {
            await terminateWorker(graceful: true, reason: "soft_memory_recycle")
            needsRecycleWhenIdle = false
        }
        let handle = try ensureWorker()
        let (response, samples) = try await send(
            TTSWorkerProtocol.Request(op: .synthesize, text: text, voice: voice, speed: speed),
            over: handle,
            timeoutEnabled: true
        )
        guard response.ok else {
            throw DictateError.message(response.error ?? "Kokoro synthesis failed")
        }
        warmed = true
        let mb = response.footprintMB ?? ProcessMemory.footprintMB(pid: handle.pid)
        handle.recordFootprint(mb)
        // Soft recycle: once Espresso's dynamic-shape cache grows past the soft ceiling,
        // flag the worker for recycling so memory stays bounded across long reads.
        if let mb, mb >= limits.workerSoftMB {
            needsRecycleWhenIdle = true
            telemetry?.recordIncident(
                event: "worker_soft_limit",
                detail: "Worker footprint \(mb) MB crossed soft limit \(limits.workerSoftMB) MB; recycling next clause",
                workerMB: mb
            )
        }
        scheduleIdleUnload()
        return Speech(samples: samples, wordStarts: response.wordStarts)
    }

    /// Called when the user stops reading. If a clause is still stuck in Core ML / BNNS, wait
    /// briefly for a clean return and otherwise SIGKILL the worker so nothing keeps running or
    /// allocating after stop.
    public func abortInFlight(reason: String) async {
        guard let handle = worker else { return }
        if handle.inFlightStart != nil {
            let deadline = ContinuousClock.now + .milliseconds(350)
            while handle.inFlightStart != nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            if handle.inFlightStart != nil {
                let mb = ProcessMemory.footprintMB(pid: handle.pid) ?? handle.footprintMB
                telemetry?.recordIncident(
                    event: "worker_abort_kill",
                    detail: "Killed busy TTS worker on \(reason) after 350 ms grace",
                    workerMB: mb
                )
                killCurrentWorker(reason: nil, abortedByStop: true)
                return
            }
        }
        if needsRecycleWhenIdle {
            await terminateWorker(graceful: true, reason: "recycle_after_\(reason)")
            needsRecycleWhenIdle = false
        }
    }

    public func unload(reason: String) async {
        cancelIdleTimer()
        await terminateWorker(graceful: true, reason: reason)
    }

    // MARK: - Internals

    private func ensureWorker() throws -> WorkerHandle {
        if let worker, worker.isRunning, worker.guardTrip == nil { return worker }
        killCurrentWorker(reason: nil)
        let handle = try WorkerHandle(executableURL: executableURL, arguments: workerArguments)
        worker = handle
        warmed = false
        needsRecycleWhenIdle = false
        startWatchdog(for: handle)
        return handle
    }

    private func send(_ request: TTSWorkerProtocol.Request, over handle: WorkerHandle,
                      timeoutEnabled: Bool) async throws -> (TTSWorkerProtocol.Response, [Float]) {
        if timeoutEnabled { handle.markInFlight(true) }
        defer { if timeoutEnabled { handle.markInFlight(false) } }

        let inFD = handle.stdinPipe.fileHandleForWriting.fileDescriptor
        let outFD = handle.stdoutPipe.fileHandleForReading.fileDescriptor
        let ioQueue = ioQueue

        do {
            return try await withCheckedThrowingContinuation { continuation in
                ioQueue.async {
                    // Keep `handle` alive until pipe I/O returns so its FDs stay valid.
                    withExtendedLifetime(handle) {
                        do {
                            try TTSWorkerProtocol.writeRequest(request, to: inFD)
                            let result = try TTSWorkerProtocol.readResponse(from: outFD)
                            continuation.resume(returning: result)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } catch {
            // If the watchdog tripped (memory limit, timeout, or pressure), surface that exact guard error.
            if let trip = handle.guardTrip {
                killCurrentWorker(reason: nil)
                throw trip
            }
            if handle.wasAborted {
                killCurrentWorker(reason: nil)
                throw CancellationError()
            }
            // Otherwise the worker died or closed its pipe unexpectedly: capture exit status only.
            let mb = handle.footprintMB
            let (status, sig) = waitForExit(handle)
            killCurrentWorker(reason: nil)
            let crash = ReadGuardError.workerCrashed(status: status, signal: sig)
            telemetry?.recordIncident(
                event: "worker_crashed",
                detail: "TTS worker exited unexpectedly (status=\(status), signal=\(sig.map(String.init) ?? "none"))",
                workerMB: mb,
                exitStatus: status,
                signal: sig
            )
            throw crash
        }
    }

    private func waitForExit(_ handle: WorkerHandle) -> (Int32, Int32?) {
        // Give the process up to 200 ms to report its termination reason.
        let deadline = Date().addingTimeInterval(0.2)
        while handle.process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard !handle.process.isRunning else { return (-1, nil) }
        let sig: Int32? = handle.process.terminationReason == .uncaughtSignal ? handle.process.terminationStatus : nil
        return (handle.process.terminationStatus, sig)
    }

    private func startWatchdog(for handle: WorkerHandle) {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        let pollNs = max(50_000_000, Int(limits.pollInterval.components.seconds) * 1_000_000_000
                         + Int(limits.pollInterval.components.attoseconds / 1_000_000_000))
        timer.schedule(deadline: .now() + .nanoseconds(pollNs), repeating: .nanoseconds(pollNs))
        let limits = limits
        let telemetry = telemetry
        timer.setEventHandler { [weak handle] in
            guard let handle, handle.isRunning else { return }
            if let mb = ProcessMemory.footprintMB(pid: handle.pid) {
                handle.recordFootprint(mb)
                if mb >= limits.workerHardMB {
                    let reason = ReadGuardError.workerMemoryLimit(footprintMB: mb, limitMB: limits.workerHardMB)
                    telemetry?.recordIncident(
                        event: "worker_memory_kill",
                        detail: "SIGKILL worker pid \(handle.pid): \(mb) MB >= hard limit \(limits.workerHardMB) MB",
                        workerMB: mb
                    )
                    handle.forceKill(reason: reason)
                    return
                }
            }
            if let started = handle.inFlightStart, ContinuousClock.now - started >= limits.clauseTimeout {
                let seconds = Int(limits.clauseTimeout.components.seconds)
                let mb = ProcessMemory.footprintMB(pid: handle.pid) ?? handle.footprintMB
                let reason = ReadGuardError.workerTimeout(seconds: seconds)
                telemetry?.recordIncident(
                    event: "worker_timeout_kill",
                    detail: "SIGKILL worker pid \(handle.pid): clause synthesis exceeded \(seconds)s",
                    workerMB: mb
                )
                handle.forceKill(reason: reason)
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func installPressureMonitorIfNeeded() {
        guard pressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: watchdogQueue)
        source.setEventHandler { [weak self] in
            let event = source.data
            Task { await self?.handleMemoryPressure(critical: event.contains(.critical)) }
        }
        source.resume()
        pressureSource = source
    }

    private func handleMemoryPressure(critical: Bool) async {
        guard let handle = worker, handle.isRunning else { return }
        let mb = ProcessMemory.footprintMB(pid: handle.pid) ?? handle.footprintMB
        if critical {
            telemetry?.recordIncident(
                event: "memory_pressure_critical",
                detail: "macOS critical memory pressure: SIGKILL worker pid \(handle.pid)",
                workerMB: mb
            )
            killCurrentWorker(reason: .systemMemoryPressure)
            onCriticalPressure?()
        } else if handle.inFlightStart == nil {
            // Warning pressure while idle: drop the warm worker immediately to hand RAM back to macOS.
            await terminateWorker(graceful: true, reason: "memory_pressure_warning_idle")
        }
    }

    private func scheduleIdleUnload() {
        cancelIdleTimer()
        let delay = limits.idleUnload
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.unloadIfIdle()
        }
    }

    private func unloadIfIdle() async {
        guard let handle = worker, handle.inFlightStart == nil else { return }
        await terminateWorker(graceful: true, reason: "idle_unload")
    }

    private func cancelIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
    }

    private func terminateWorker(graceful: Bool, reason: String) async {
        guard let handle = worker else { return }
        let mb = ProcessMemory.footprintMB(pid: handle.pid) ?? handle.footprintMB
        if graceful, handle.isRunning, handle.inFlightStart == nil {
            let inFD = handle.stdinPipe.fileHandleForWriting.fileDescriptor
            let outFD = handle.stdoutPipe.fileHandleForReading.fileDescriptor
            let ioQueue = ioQueue
            let shutdownDone = Task {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    ioQueue.async {
                        withExtendedLifetime(handle) {
                            try? TTSWorkerProtocol.writeRequest(TTSWorkerProtocol.Request(op: .shutdown), to: inFD)
                            _ = try? TTSWorkerProtocol.readResponse(from: outFD)
                        }
                        cont.resume()
                    }
                }
            }
            // Wait up to 300 ms for clean shutdown, then force kill.
            let deadline = ContinuousClock.now + .milliseconds(300)
            while handle.isRunning, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            shutdownDone.cancel()
        }
        telemetry?.recordIncident(event: "worker_unloaded", detail: "Unloaded TTS worker (\(reason))", workerMB: mb)
        killCurrentWorker(reason: nil)
    }

    private func killCurrentWorker(reason: ReadGuardError?, abortedByStop: Bool = false) {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        if let handle = worker {
            handle.forceKill(reason: reason, abortedByStop: abortedByStop)
        }
        worker = nil
        warmed = false
    }
}
