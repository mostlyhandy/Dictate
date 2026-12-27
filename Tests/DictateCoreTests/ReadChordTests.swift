import Testing
@testable import DictateCore

@Test func optionHeldFirstReadsWithoutRecording() {
    var chord = ReadChord()
    #expect(chord.handle(.fnDown(optionHeld: true), at: 0) == .read)
    #expect(chord.inReadPress)
    // fn's release belongs to the chord, so dictation never sees an up without a down.
    #expect(chord.handle(.fnUp, at: 0.5) == .swallow)
    #expect(!chord.inReadPress)
    // The next plain fn press dictates as before.
    #expect(chord.handle(.fnDown(optionHeld: false), at: 1) == .passToGesture)
    #expect(chord.handle(.fnUp, at: 2) == .passToGesture)
}

@Test func optionSoonAfterFnCancelsTheRecordingAndReads() {
    for delay in [0.0, 0.2, 0.4] {
        var chord = ReadChord()
        #expect(chord.handle(.fnDown(optionHeld: false), at: 10) == .passToGesture)
        #expect(chord.handle(.optionDown, at: 10 + delay, recordingFromThisPress: true) == .cancelRecordingAndRead)
        #expect(chord.inReadPress)
        #expect(chord.handle(.optionDown, at: 10.5, recordingFromThisPress: false) == .swallow)
        #expect(chord.handle(.fnUp, at: 11) == .swallow)
    }
}

@Test func optionLateInARecordingCancelsItAsBefore() {
    var chord = ReadChord()
    _ = chord.handle(.fnDown(optionHeld: false), at: 0)
    // Past the window, ⌥ is just another key: FnGesture cancels the recording, nothing reads.
    #expect(chord.handle(.optionDown, at: 0.401, recordingFromThisPress: true) == .passToGesture)
    #expect(chord.handle(.fnUp, at: 1) == .passToGesture)
}

@Test func optionWithoutARecordingFromThisPressPasses() {
    // Hands-free recording latched earlier: this fn press finishes it, so ⌥ isn't a read chord.
    var chord = ReadChord()
    _ = chord.handle(.fnDown(optionHeld: false), at: 0)
    #expect(chord.handle(.optionDown, at: 0.1, recordingFromThisPress: false) == .passToGesture)
}

@Test func resetForgetsAChordInProgress() {
    var chord = ReadChord()
    _ = chord.handle(.fnDown(optionHeld: true), at: 0)
    chord.reset()
    #expect(!chord.inReadPress)
    #expect(chord.handle(.fnUp, at: 1) == .passToGesture)
}
