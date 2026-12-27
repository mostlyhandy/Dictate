import Foundation

/// fn + ⌥ decisions, kept apart from `FnGesture` so dictation's rules stay exactly as they were.
/// Timestamps are monotonic seconds. See ReadChordTests.
public struct ReadChord: Sendable {
    public enum Event: Sendable {
        case fnDown(optionHeld: Bool)
        /// ⌥ went down while fn was held.
        case optionDown
        case fnUp
    }
    public enum Decision: Equatable, Sendable {
        /// Not a read chord: feed the event to `FnGesture` as before.
        case passToGesture
        case read
        /// fn went down first and started a recording; ⌥ followed quickly, so this was a read chord.
        case cancelRecordingAndRead
        /// Part of a read chord already handled: the gesture must not see it.
        case swallow
    }

    /// ⌥ after fn within this long reads instead of cancelling the recording fn started.
    public static let window: TimeInterval = 0.4

    private var pressStarted: TimeInterval?
    private var readPress = false
    public init() {}

    public mutating func reset() { pressStarted = nil; readPress = false }
    /// The fn press now held is a read chord, so its other modifier changes belong to it.
    public var inReadPress: Bool { readPress }

    /// - Parameter recordingFromThisPress: the current fn press started a recording that is still held.
    public mutating func handle(_ event: Event, at time: TimeInterval, recordingFromThisPress: Bool = false) -> Decision {
        switch event {
        case .fnDown(let optionHeld):
            if optionHeld { readPress = true; pressStarted = nil; return .read }
            readPress = false; pressStarted = time
            return .passToGesture
        case .optionDown:
            if readPress { return .swallow }
            // At exactly 400 ms ⌥ still reads, matching FnGesture's inclusive boundaries.
            if let pressStarted, recordingFromThisPress, time - pressStarted <= Self.window + 1e-9 {
                readPress = true
                return .cancelRecordingAndRead
            }
            return .passToGesture
        case .fnUp:
            pressStarted = nil
            if readPress { readPress = false; return .swallow }
            return .passToGesture
        }
    }
}
