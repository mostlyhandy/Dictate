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
