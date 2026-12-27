import Foundation
import Synchronization
import Testing
@testable import DictateCore

/// Returns one sample per character of the clause, and records every call in order.
private final class FakeSynthesizer: ReadSynthesizer {
    let calls = Mutex<[(text: String, voice: ReadVoice, speed: Float)]>([])
    let failing: Set<String>
    let failAll: Bool
    let delays: [String: Duration]
    init(failing: Set<String> = [], failAll: Bool = false, delays: [String: Duration] = [:]) {
        self.failing = failing; self.failAll = failAll; self.delays = delays
    }
    func prepare(warm: Bool) async throws {}
    func synthesize(_ text: String, voice: ReadVoice, speed: Float) async throws -> Speech {
        calls.withLock { $0.append((text, voice, speed)) }
        if let delay = delays[text] { try await Task.sleep(for: delay) }
        if failAll || failing.contains(text) { throw DictateError.message("no") }
        return Speech(samples: [Float](repeating: 0.1, count: text.count * 100))
    }
    var texts: [String] { calls.withLock { $0.map(\.text) } }
}

@MainActor
private final class FakeOutput: ReadOutput {
    var level: Float = 0.5
    var playedSamples = 0
    var onRouteChange: (() -> Void)?
    var silenced = 0
    var scheduled: [(count: Int, fadeIn: Bool, completion: @MainActor @Sendable () -> Void)] = []
    var failSchedule = false
    var stops: [Double] = []
    var playing = false
    func schedule(_ samples: [Float], fadeIn: Bool, completion: @escaping @MainActor @Sendable () -> Void) throws {
        if failSchedule { throw DictateError.message("no device") }
        scheduled.append((samples.count, fadeIn, completion))
    }
    func play() { playing = true }
    func silence() { silenced += 1 }
    func stop(fade: Double) async { stops.append(fade); playing = false; scheduled = []; playedSamples = 0 }
    /// Plays the oldest scheduled buffer to its end.
    func finishNext() {
        guard !scheduled.isEmpty else { return }
        let next = scheduled.removeFirst()
        playedSamples += next.count
        next.completion()
    }
}

@MainActor
private func settle(_ condition: () -> Bool = { false }) async {
    for _ in 0..<200 where !condition() { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
}

private let threeSentences = "One two. Three four. Five six. Seven eight."

@Test @MainActor func readsClausesInOrderAndFinishes() async {
    let synth = FakeSynthesizer(), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output)
    #expect(reader.read(threeSentences))
    await settle { output.scheduled.count == 3 }
    #expect(reader.phase == .speaking)
    #expect(output.playing)
    #expect(output.scheduled.first?.fadeIn == true)
    #expect(output.scheduled.dropFirst().allSatisfy { !$0.fadeIn })
    // Lookahead: three clauses ready while the first plays, the fourth waits for the voice to move on.
    #expect(synth.texts == ["One two.", "Three four.", "Five six."])
    output.finishNext()
    try? await Task.sleep(for: .milliseconds(60))  // the ticker moves clauseIndex on
    await settle { output.scheduled.count == 3 }
    #expect(synth.texts == ["One two.", "Three four.", "Five six.", "Seven eight."])
    for _ in 0..<3 { output.finishNext() }
    await settle { reader.phase == .idle }
    #expect(reader.phase == .idle)
}

@Test @MainActor func aFailedClauseIsSkipped() async {
    let synth = FakeSynthesizer(failing: ["Three four."]), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output)
    reader.read("One two. Three four. Five six.")
    await settle { output.scheduled.count == 2 }
    #expect(output.scheduled.map(\.count) == [800, 900])
    output.finishNext(); output.finishNext()
    await settle { reader.phase == .idle }
    #expect(reader.phase == .idle)
}

@Test @MainActor func aVoiceThatWontLoadFailsWithAMessage() async {
    let reader = Reader(synthesizer: FakeSynthesizer(failAll: true), output: FakeOutput())
    var message: String?
    reader.onFailure = { message = $0 }
    reader.read("One two. Three four.")
    await settle { message != nil }
    #expect(message == "Couldn't load the reading voice")
    #expect(reader.phase == .idle)
}

@Test @MainActor func pauseKeepsThePlaceAndResumeRestartsTheClause() async {
    let synth = FakeSynthesizer(), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output)
    reader.read(threeSentences)
    await settle { output.scheduled.count == 3 }
    output.finishNext()
    try? await Task.sleep(for: .milliseconds(60))
    #expect(reader.clauseIndex == 1)
    reader.pause()
    #expect(reader.phase == .paused)
    // Silent before pause returns, so a recording opening next never hears the voice.
    #expect(output.silenced == 1)
    await settle { output.stops.count == 1 }
    #expect(output.stops == [0])
    reader.resume()
    await settle { !output.scheduled.isEmpty }
    #expect(reader.phase == .speaking)
    #expect(output.scheduled.first?.count == "Three four.".count * 100)
    #expect(output.scheduled.first?.fadeIn == true)
}

@Test @MainActor func stopThenSameTextResumesWithinTenMinutes() async {
    var clock = Date(timeIntervalSince1970: 0)
    let synth = FakeSynthesizer(), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output, now: { clock })
    reader.read(threeSentences)
    await settle { output.scheduled.count == 3 }
    output.finishNext(); output.finishNext()
    try? await Task.sleep(for: .milliseconds(60))
    reader.stop()
    #expect(reader.phase == .idle)
    clock += 599
    reader.read(threeSentences)
    #expect(reader.clauseIndex == 2)
    reader.stop()
    // A different text starts from the top.
    reader.read("Something else entirely.")
    #expect(reader.clauseIndex == 0)
    reader.stop()
    // The original text, after the window: from the top.
    clock += 601
    reader.read(threeSentences)
    #expect(reader.clauseIndex == 0)
}

@Test @MainActor func aSpeedChangeAppliesFromTheNextClauseSynthesized() async {
    let synth = FakeSynthesizer(), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output)
    reader.read(threeSentences)
    await settle { output.scheduled.count == 3 }
    reader.setSpeed(1.5)
    output.finishNext()
    try? await Task.sleep(for: .milliseconds(60))
    await settle { synth.calls.withLock { $0.count } == 4 }
    let speeds = synth.calls.withLock { $0.map(\.speed) }
    #expect(speeds == [1.0, 1.0, 1.0, 1.5])
}

@Test @MainActor func stopCancelsEverything() async {
    let synth = FakeSynthesizer(), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output)
    reader.read(threeSentences)
    await settle { output.scheduled.count == 3 }
    reader.stop()
    await settle { output.stops.count == 1 }
    #expect(output.stops == [0.08])
    #expect(reader.phase == .idle)
    // Late completions from the old read change nothing.
    output.finishNext()
    #expect(reader.phase == .idle)
    #expect(reader.read("") == false)
}

@Test @MainActor func aVoiceThatWontLoadFailsQuicklyOnLongText() async {
    let reader = Reader(synthesizer: FakeSynthesizer(failAll: true), output: FakeOutput())
    var message: String?
    reader.onFailure = { message = $0 }
    reader.read("One. Two. Three. Four. Five. Six. Seven. Eight.")
    await settle { message != nil }
    #expect(message == "Couldn't load the reading voice")
    #expect(reader.phase == .idle)
}

@Test @MainActor func failedClausesMidReadDontStallIt() async {
    let synth = FakeSynthesizer(failing: ["Two two.", "Three three."]), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output)
    reader.read("One one. Two two. Three three. Four four. Five five.")
    await settle { output.scheduled.count == 3 }
    #expect(output.scheduled.map(\.count) == [800, 1000, 1000])
    for _ in 0..<3 { output.finishNext() }
    await settle { reader.phase == .idle }
    #expect(reader.phase == .idle)
}

@Test @MainActor func aGapInTheAudioDoesntRunTheTickerAhead() async {
    let synth = FakeSynthesizer(delays: ["Three four.": .milliseconds(150)]), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output)
    reader.read(threeSentences)
    await settle { output.scheduled.count == 1 }
    output.finishNext()
    // The player's clock runs on while it waits for the slow clause.
    output.playedSamples += 5_000
    await settle { output.scheduled.count >= 1 && synth.texts.count >= 3 }
    try? await Task.sleep(for: .milliseconds(80))
    #expect(reader.clauseIndex == 1)
    #expect(reader.wordIndex == 0)
}

@Test @MainActor func aDeviceChangeRestartsTheCurrentClause() async {
    let synth = FakeSynthesizer(), output = FakeOutput()
    let reader = Reader(synthesizer: synth, output: output)
    reader.read(threeSentences)
    await settle { output.scheduled.count == 3 }
    output.finishNext()
    try? await Task.sleep(for: .milliseconds(60))
    output.onRouteChange?()
    await settle { output.stops.count == 1 && !output.scheduled.isEmpty }
    #expect(reader.phase == .speaking)
    #expect(output.scheduled.first?.count == "Three four.".count * 100)
}

@Test @MainActor func noOutputDevicePausesInPlace() async {
    let synth = FakeSynthesizer(), output = FakeOutput()
    output.failSchedule = true
    let reader = Reader(synthesizer: synth, output: output)
    var message: String?
    reader.onFailure = { message = $0 }
    reader.read(threeSentences)
    await settle { message != nil }
    #expect(reader.phase == .paused)
    #expect(message == "Couldn't play audio; tap fn to resume")
    output.failSchedule = false
    reader.resume()
    await settle { !output.scheduled.isEmpty }
    #expect(reader.phase == .speaking)
}
