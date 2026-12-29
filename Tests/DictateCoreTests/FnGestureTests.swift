import Testing
@testable import DictateCore

@Test func holdAndTimingEdges() {
    for duration in [0.250, 0.251, 5.0] {
        var gesture = FnGesture()
        #expect(gesture.handle(.down, at: 0) == [.start])
        #expect(gesture.handle(.up, at: duration) == [.finish])
        #expect(gesture.state == .idle)
    }
    var gesture = FnGesture()
    #expect(gesture.handle(.up, at: 0) == [])
    #expect(gesture.handle(.down, at: 0) == [.start])
    #expect(gesture.handle(.down, at: 0.01) == [])
    #expect(gesture.handle(.up, at: 0.249) == [])
    #expect(gesture.handle(.tick, at: 0.599) == [])
    #expect(gesture.handle(.tick, at: 0.600) == [.cancel])
}

@Test func doubleTapLatchesUntilNextPress() {
    for delay in [0.0, 0.349, 0.350] {
        var gesture = FnGesture()
        #expect(gesture.handle(.down, at: 0) == [.start])
        #expect(gesture.handle(.up, at: 0.1) == [])
        #expect(gesture.handle(.down, at: 0.1 + delay) == [.latch])
        #expect(gesture.handle(.up, at: 0.5) == [])
        #expect(gesture.handle(.otherKey, at: 1) == [])
        #expect(gesture.handle(.down, at: 2) == [.finish])
        #expect(gesture.handle(.up, at: 3) == [])
    }
}

@Test func lateSecondTapStartsFreshRecording() {
    var gesture = FnGesture()
    _ = gesture.handle(.down, at: 0)
    _ = gesture.handle(.up, at: 0.1)
    #expect(gesture.handle(.down, at: 0.451) == [.cancel, .start])
    #expect(gesture.handle(.up, at: 0.9) == [.finish])
}

@Test func escapeCancelsEveryRecordingState() {
    for stage in 0...2 {
        var gesture = FnGesture()
        _ = gesture.handle(.down, at: 0)
        if stage > 0 { _ = gesture.handle(.up, at: 0.1) }
        if stage > 1 { _ = gesture.handle(.down, at: 0.2) }
        #expect(gesture.handle(.escape, at: 0.3) == [.cancel])
        #expect(gesture.handle(.up, at: 0.4) == [])
        #expect(gesture.handle(.tick, at: 1) == [])
        #expect(gesture.handle(.down, at: 2) == [.start])
    }
}

@Test func fnShortcutCancelsAndDoesNotRestartUntilRelease() {
    var gesture = FnGesture()
    _ = gesture.handle(.down, at: 0)
    #expect(gesture.handle(.otherKey, at: 0.1) == [.cancel])
    #expect(gesture.handle(.down, at: 0.2) == [])
    #expect(gesture.handle(.up, at: 0.3) == [])
    #expect(gesture.handle(.down, at: 0.4) == [.start])
    _ = gesture.handle(.up, at: 0.5)
    _ = gesture.handle(.down, at: 0.6)
    #expect(gesture.handle(.otherKey, at: 0.7) == [.cancel])
}

@Test func interruptedMonitorPreservesActiveHoldAndEscape() {
    for event in [FnGesture.Event.up, .escape] {
        var gesture = FnGesture()
        _ = gesture.handle(.down, at: 0)
        #expect(gesture.interrupted(fnHeld: true, at: 3).isEmpty)
        #expect(gesture.state == .held(since: 0))
        switch event {
        case .up: #expect(gesture.handle(event, at: 4) == [.finish])
        default: #expect(gesture.handle(event, at: 4) == [.cancel])
        }
    }
}

@Test func interruptionsAfterSpeechNeverDispatchPaste() {
    var gesture = FnGesture()
    _ = gesture.handle(.down, at: 0)
    #expect(gesture.handle(.otherKey, at: 0.999) == [.cancel])
    _ = gesture.handle(.up, at: 1)
    _ = gesture.handle(.down, at: 2)
    #expect(gesture.handle(.otherKey, at: 4) == [.interruptedShortcut])
    #expect(gesture.handle(.up, at: 5).isEmpty)
    _ = gesture.handle(.down, at: 6)
    #expect(gesture.handle(.escape, at: 9) == [.cancel])
}

@Test func stalledMicrophoneAndQuietAudioDifferFromDelayedUI() {
    var progress = CaptureProgress(at: 10)
    #expect(progress.warning(newSamples: [], at: 12.9) == nil)
    let stalled = progress.warning(newSamples: [], at: 13)
    #expect(stalled != nil)
    let quiet = progress.warning(newSamples: [0, 0], at: 14)
    #expect(quiet != nil && quiet != stalled)
    #expect(progress.warning(newSamples: [0.01], at: 15) == nil)
    #expect(progress.warning(newSamples: [], at: 18) == stalled)
    #expect(progress.warning(newSamples: [0.01], at: 19) == nil)
    #expect(!progress.missingFrames(sampleCount: 30 * AudioSegmenter.sampleRate, at: 40))
    #expect(progress.missingFrames(sampleCount: 8 * AudioSegmenter.sampleRate, at: 40))
}

@Test func missedReleaseRecoversLocallyOnceAndNeverPastes() {
    var gesture = FnGesture()
    _ = gesture.handle(.down, at: 0)
    #expect(gesture.interrupted(fnHeld: false, at: 5) == [.recover])
    #expect(gesture.state == .idle)
    #expect(gesture.interrupted(fnHeld: false, at: 5.1).isEmpty)
    #expect(gesture.handle(.up, at: 5.2).isEmpty)
    #expect(gesture.handle(.down, at: 6) == [.start])
    #expect(gesture.interrupted(fnHeld: false, at: 6.1) == [.cancel])
}

@Test func interruptDoesNotStopHandsFreeOrLatchAnExpiredTap() {
    var gesture = FnGesture()
    _ = gesture.handle(.down, at: 0)
    _ = gesture.handle(.up, at: 0.1)
    _ = gesture.handle(.down, at: 0.2)
    #expect(gesture.interrupted(fnHeld: false, at: 1).isEmpty)
    #expect(gesture.state == .latched)
    #expect(gesture.handle(.down, at: 2) == [.finish])
    _ = gesture.handle(.up, at: 2.1)
    _ = gesture.handle(.down, at: 3)
    _ = gesture.handle(.up, at: 3.1)
    #expect(gesture.interrupted(fnHeld: false, at: 3.2).isEmpty)
    #expect(gesture.handle(.tick, at: 4) == [.cancel])
}

@Test @MainActor func retryRecognitionOnlyAfterEmptyOrFailedSegments() async throws {
    var retries = 0
    func retry() async throws -> (text: String, milliseconds: Double) {
        retries += 1
        return ("Recovered speech.", 10)
    }
    for outcome in ["Recognized.", "", "error"] {
        let result = try await DictationModel.recognize(finish: {
            if outcome == "error" { throw DictateError.message("segment failed") }
            return SegmentedTranscript(text: outcome, milliseconds: 10, segments: [])
        }, retry: retry)
        #expect(result.text == (outcome == "Recognized." ? outcome : "Recovered speech."))
    }
    #expect(retries == 2)
    do {
        _ = try await DictationModel.recognize(finish: { throw CancellationError() }, retry: retry)
        Issue.record("Cancellation was ignored")
    } catch is CancellationError {}
    #expect(retries == 2)
    do {
        _ = try await DictationModel.recognize(finish: {
            SegmentedTranscript(text: "", milliseconds: 1, segments: [])
        }, retry: { ("", 1) })
        Issue.record("An empty retry would silently discard the recording")
    } catch DictateError.message(let reason) {
        #expect(reason.contains("No speech recognized"))
    }
}
