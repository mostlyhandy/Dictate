import AppKit
import DictateCore
import Foundation

@MainActor
enum HeadlessCheck {
    static func run(arguments: [String]) async -> Int32 {
        if arguments == ["--seed-preview"] {
            do {
                try PreviewTransfer.seed()
                print("Copied dictionary, saved rules and styles to a new Preview profile.")
                return 0
            } catch { writeError(error.localizedDescription); return 1 }
        }
        if Installation.current.isPreview, arguments.first?.hasPrefix("--device-") == true {
            writeError("Device sync is unavailable in Dictate Preview.")
            return 1
        }
        if arguments == ["--tts-worker"] { return await TTSWorkerServer.run() }
        if arguments.count == 2, arguments[0] == "--device-serve", let port = UInt16(arguments[1]) {
            return await DeviceSync.serveWhileAttached(port: port)
        }
        if arguments == ["--device-host"] || arguments == ["--device-pair"] {
            do { try await DeviceSync.configure(arguments[0]); return 0 }
            catch { writeError((error as? DictateError)?.localizedDescription ?? "Could not set up device sync."); return 1 }
        }
        if arguments.count >= 2, arguments[0] == "--recognize" {
            do {
                let transcriber = ParakeetTranscriber()
                try await transcriber.warm()
                for path in arguments.dropFirst() {
                    let samples = try await transcriber.loadFile(URL(fileURLWithPath: path))
                    let recording = RecordingTranscription(transcriber: transcriber)
                    recording.append(samples)
                    let result = try await recording.finish()
                    let row = Recognition(raw: result.text, asrMs: result.totalMilliseconds)
                    print(String(decoding: try JSONEncoder().encode(row), as: UTF8.self))
                }
                return 0
            } catch { writeError(error.localizedDescription); return 1 }
        }
        if arguments == ["--sign-in"] {
            do {
                let cleaner = ChatGPTCleaner(directory: try DictateStorage().directory)
                try await cleaner.signInWithChatGPT()
                guard cleaner.isSignedIn else {
                    writeError("Signed in, but ChatGPT plan usage was not granted."); return 1
                }
                print("Signed in with ChatGPT.")
                return 0
            } catch { writeError(error.localizedDescription); return 1 }
        }
        if arguments.first == "--clean" { return await clean(arguments: Array(arguments.dropFirst())) }
        if arguments.first == "--edit" { return await edit(arguments: Array(arguments.dropFirst())) }
        if arguments.first == "--read" { return await read(arguments: Array(arguments.dropFirst())) }
        if arguments.first == "--t3-latest" { return await t3Latest(arguments: Array(arguments.dropFirst())) }
        if arguments == ["--t3-runs"] {
            let database = T3Database()
            do {
                for run in try await database.recentRuns() {
                    print("\(run.threadID.prefix(8))  \(run.status.padding(toLength: 11, withPad: " ", startingAt: 0))  \(run.requestedAt)  \(run.completedAt ?? "-")  reply \(run.finalReplyLength.map(String.init) ?? "-")")
                }
                await database.close()
                return 0
            } catch {
                await database.close()
                writeError("T3 database: \(error)"); return 1
            }
        }
        let settings = DictateSettings()
        var count = 1
        guard arguments.count >= 2, arguments[0] == "--transcribe", arguments.count % 2 == 0 else {
            usage()
            return 2
        }
        var seen: Set<String> = []
        for index in stride(from: 2, to: arguments.count, by: 2) {
            guard seen.insert(arguments[index]).inserted else { usage(); return 2 }
            switch arguments[index] {
            case "--repeat":
                guard let value = Int(arguments[index + 1]), value > 0 else { usage(); return 2 }
                count = value
            default: usage(); return 2
            }
        }
        do {
            let pipeline = try DictationPipeline(settings: settings)
            try await pipeline.warm(settings: settings)
            let samples = try await pipeline.transcriber.loadFile(URL(fileURLWithPath: arguments[1]))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            for _ in 0..<count {
                if let result = try await pipeline.process(samples, settings: settings) {
                    print(String(decoding: try encoder.encode(result), as: UTF8.self))
                } else {
                    print("{\"raw\":\"\",\"text\":\"\",\"asrMs\":0,\"cleanupMs\":0,\"fallback\":false}")
                }
            }
            if let segmented = pipeline.lastTranscription {
                let batch = try await pipeline.transcriber.transcribe(samples)
                let comparison = Comparison(batchRaw: batch.text, batchAsrMs: batch.milliseconds,
                    segmentedRaw: segmented.text, releaseWaitMs: segmented.milliseconds,
                    segmentComputeMs: segmented.totalMilliseconds, segments: segmented.segments)
                print(String(decoding: try encoder.encode(["comparison": comparison]), as: UTF8.self))
            }
            return 0
        } catch { writeError(error.localizedDescription); return 1 }
    }
    /// Cleans one raw transcript per line through the live ChatGPT route, for prompt and latency evals.
    private static func clean(arguments: [String]) async -> Int32 {
        guard let path = arguments.first else { usage(); return 2 }
        var effort = "low", promptPath: String?, style = DictationStyle.agent, rewrite: Rewrite?, context: CursorContext?
        var rest = arguments.dropFirst()
        while let flag = rest.popFirst() {
            switch flag {
            case "--effort": guard let value = rest.popFirst() else { usage(); return 2 }; effort = value
            case "--prompt": guard let value = rest.popFirst() else { usage(); return 2 }; promptPath = value
            case "--style": guard let value = rest.popFirst().flatMap(DictationStyle.init(rawValue:)) else { usage(); return 2 }
                style = value
            case "--wording": guard let value = rest.popFirst().flatMap(Wording.init(rawValue:)) else { usage(); return 2 }
                rewrite = Rewrite(wording: value, tone: rewrite?.tone ?? .asSaid)
            case "--tone": guard let value = rest.popFirst().flatMap(Tone.init(rawValue:)) else { usage(); return 2 }
                rewrite = Rewrite(wording: rewrite?.wording ?? .clean, tone: value)
            case "--before": guard let value = rest.popFirst() else { usage(); return 2 }
                context = CursorContext(before: value, after: context?.after ?? "")
            case "--after": guard let value = rest.popFirst() else { usage(); return 2 }
                context = CursorContext(before: context?.before ?? "", after: value)
            default: usage(); return 2
            }
        }
        do {
            let storage = try DictateStorage()
            let prompt = try promptPath.map { CleanupPrompt(template: try String(contentsOfFile: $0, encoding: .utf8)) }
                ?? CleanupPrompt()
            let cleaner = ChatGPTCleaner(directory: storage.directory)
            cleaner.effort = effort
            guard cleaner.isSignedIn else { writeError("Sign in with ChatGPT first."); return 1 }
            let dictionary = try storage.dictionary()
            let styles = try storage.styles()
            let learned = try storage.personalization()
            let instructions = styles.instructions(for: style), rewrite = rewrite ?? styles.rewrite(for: style)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            for raw in try String(contentsOfFile: path, encoding: .utf8).components(separatedBy: .newlines) where !raw.isEmpty {
                let result = await learned.clean(raw, style: style, context: context, cleaner: cleaner, prompt: prompt,
                                                 dictionary: dictionary, instructions: instructions, rewrite: rewrite)
                let text = DictationPipeline.finish(result.text, style: style)
                print(String(decoding: try encoder.encode(CleanRow(raw: raw, text: context?.joined(text) ?? text, cleanupMs: result.milliseconds,
                    firstTokenMs: result.firstTokenMs, fallback: result.fallback, trace: result.trace)), as: UTF8.self))
            }
            return 0
        } catch { writeError(error.localizedDescription); return 1 }
    }
    /// Rewrites a file's text by one instruction through the live ChatGPT route, as Fn+Shift would.
    private static func edit(arguments: [String]) async -> Int32 {
        guard let path = arguments.first else { usage(); return 2 }
        var instruction: String?, style = DictationStyle.agent
        var rest = arguments.dropFirst()
        while let flag = rest.popFirst() {
            switch flag {
            case "--instruction": guard let value = rest.popFirst() else { usage(); return 2 }; instruction = value
            case "--style": guard let value = rest.popFirst().flatMap(DictationStyle.init(rawValue:)) else { usage(); return 2 }
                style = value
            default: usage(); return 2
            }
        }
        guard let instruction else { usage(); return 2 }
        do {
            let pipeline = try DictationPipeline(settings: DictateSettings())
            guard pipeline.chatGPT.isSignedIn else { writeError("Sign in with ChatGPT first."); return 1 }
            let selection = try String(contentsOfFile: path, encoding: .utf8)
            let result = await pipeline.edit(selection, instruction: instruction, style: style)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(CleanRow(raw: instruction, text: result.text, cleanupMs: result.milliseconds,
                firstTokenMs: result.firstTokenMs, fallback: result.fallback)), as: UTF8.self))
            return result.fallback ? 1 : 0
        } catch { writeError(error.localizedDescription); return 1 }
    }
    /// Normalizes, chunks and synthesizes on the reader's code path, then plays or writes the audio.
    private static func read(arguments: [String]) async -> Int32 {
        guard let text = arguments.first else { usage(); return 2 }
        let settings = DictateSettings()
        var voice = settings.readVoice, speed = settings.readSpeed, out: String?, isolated = false
        var rest = arguments.dropFirst()
        while let flag = rest.popFirst() {
            switch flag {
            case "--voice": guard let value = rest.popFirst().flatMap(ReadVoice.init(rawValue:)) else { usage(); return 2 }
                voice = value
            case "--speed": guard let value = rest.popFirst().flatMap(Float.init) else { usage(); return 2 }
                speed = DictateSettings.clampedSpeed(value)
            case "--out": guard let value = rest.popFirst() else { usage(); return 2 }; out = value
            case "--isolated": isolated = true
            default: usage(); return 2
            }
        }
        let clauses = ReadText.clauses(from: text)
        guard !clauses.isEmpty else { writeError("Nothing to read."); return 1 }
        let isolatedSynth = isolated ? IsolatedKokoroSynthesizer() : nil
        let synthesizer: any ReadSynthesizer = isolatedSynth ?? KokoroSynthesizer()
        do {
            let clock = ContinuousClock()
            var started = clock.now
            try await synthesizer.prepare(warm: false)
            print("clauses \(clauses.count)  voice \(voice.rawValue)  speed \(speed)")
            print(String(format: "model load %.0f ms", milliseconds(clock.now - started)))
            var audio: [Float] = [], rows: [String] = []
            for (index, clause) in clauses.enumerated() {
                started = clock.now
                // Like the reader: a clause Kokoro can't synthesize is skipped, not fatal.
                let speech: Speech
                do { speech = try await synthesizer.synthesize(clause.text, voice: voice, speed: speed) }
                catch {
                    rows.append(String(format: "  %2d  failed (%@)  %d chars: %@", index + 1, error.localizedDescription,
                                       clause.text.count, String(clause.text.prefix(60))))
                    continue
                }
                let samples = speech.samples
                let elapsed = milliseconds(clock.now - started)
                let seconds = Double(samples.count) / Reader.sampleRate
                if index == 0 { print(String(format: "first clause synth %.0f ms", elapsed)) }
                // Spoken words Kokoro timed / words on screen; equal means exact highlighting.
                let timed = speech.wordStarts.map { "\($0.count)/\(clause.words.count)" } ?? "est"
                let mb = isolated ? ((await synthesizer.currentWorkerFootprintMB()) ?? -1) : footprintMB()
                rows.append(String(format: "  %2d  %6.0f ms  %5.2f s  %5.1fx  words %@  %4d MB  %@", index + 1, elapsed, seconds,
                                   seconds * 1000 / max(elapsed, 1), timed, mb, clause.text))
                print(rows[rows.count - 1]); fflush(stdout)
                audio += samples
            }
            print(String(format: "total audio %.2f s", Double(audio.count) / Reader.sampleRate))
            if let out {
                try wav(audio).write(to: URL(fileURLWithPath: out))
                print("wrote \(out)")
            } else {
                let reader = Reader(synthesizer: synthesizer, output: SpeechOutput())
                reader.voice = voice; reader.speed = speed
                reader.read(text)
                while reader.isActive { try await Task.sleep(for: .milliseconds(100)) }
            }
            if let isolatedSynth { await isolatedSynth.unload(reason: "headless_done") }
            return 0
        } catch {
            if let isolatedSynth { await isolatedSynth.unload(reason: "headless_error") }
            writeError(error.localizedDescription); return 1
        }
    }
    /// Prints what fn + option would read in the front T3 window, without speaking.
    private static func t3Latest(arguments: [String]) async -> Int32 {
        var dump: String?
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            switch flag {
            case "--dump": guard let value = rest.popFirst() else { usage(); return 2 }; dump = value
            default: usage(); return 2
            }
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: T3Code.bundleID).first else {
            writeError("T3 Code isn't running."); return 1
        }
        guard let capture = await T3Code.capture(pid: app.processIdentifier, bundleURL: app.bundleURL) else {
            writeError("Couldn't read T3 Code's window. Is Accessibility granted to this process?"); return 1
        }
        print(String(format: "elements %d  walk %.0f ms", capture.elements, capture.milliseconds))
        switch capture.reply {
        case .text(let text): print(text)
        case .noReply?: print("(no reply since your last message)")
        case nil: print("(no thread found)")
        }
        if let dump {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do { try encoder.encode(capture.tree).write(to: URL(fileURLWithPath: dump)) }
            catch { writeError(error.localizedDescription); return 1 }
        }
        return capture.reply == nil ? 1 : 0
    }
    /// This process's physical footprint, the number macOS uses for memory pressure.
    private static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
    /// 24 kHz mono 16-bit PCM WAV.
    private static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let rate = UInt32(Reader.sampleRate), bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(rate); append(rate * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(bytes)
        for sample in samples { append(Int16(max(-1, min(1, sample)) * Float(Int16.max))) }
        return data
    }
    private struct Recognition: Encodable {
        let raw: String
        let asrMs: Double
    }
    private struct CleanRow: Encodable {
        let raw: String
        let text: String
        let cleanupMs: Double
        let firstTokenMs: Double?
        let fallback: Bool
        var trace: CleanupTrace?
    }
    private struct Comparison: Encodable {
        let batchRaw: String
        let batchAsrMs: Double
        let segmentedRaw: String
        let releaseWaitMs: Double
        let segmentComputeMs: Double
        let segments: [TranscribedSegment]
    }
    private static func usage() {
        writeError("""
            Usage: Dictate --transcribe <file.wav> [--repeat N]
                   Dictate --recognize <file.wav> [...]
                   Dictate --clean <transcripts.txt> [--effort low] [--prompt cleanup-prompt.md] [--style Agent|Message|Email]
                                   [--wording Clean|Tighten|Restructure] [--tone "As Said"|Friendlier|Professional]
                                   [--before <text before cursor>] [--after <text after cursor>]
                   Dictate --edit <selection.txt> --instruction <text> [--style Agent|Message|Email]
                   Dictate --read <text> [--voice af_heart|bm_george|am_michael|af_bella|bf_emma] [--speed 1.0] [--out file.wav]
                   Dictate --t3-latest [--dump tree.json]
                   Dictate --t3-runs
                   Dictate --sign-in
            """)
    }
    private static func writeError(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data((text + "\n").utf8))
    }
}
