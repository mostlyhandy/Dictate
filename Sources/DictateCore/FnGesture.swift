import Foundation

/// Pure gesture decisions; timestamps are monotonic seconds, never wall-clock dates.
public struct FnGesture: Sendable {
    public enum Event: Sendable { case down, up, escape, otherKey, tick }
    public enum Action: Equatable, Sendable { case start, latch, finish, recover, interruptedShortcut, cancel }
    public enum State: Equatable, Sendable {
        case idle, held(since: TimeInterval), provisional(released: TimeInterval), latched
    }
    public private(set) var state: State = .idle
    private var fnDown = false
    public init() {}

    public var deadline: TimeInterval? {
        if case .provisional(let released) = state { return released + 0.350 }
        return nil
    }

    public mutating func reset() { state = .idle; fnDown = false }

    /// If the event tap missed a release, the target is uncertain.
    /// Recover locally and avoid automatically pasting the result.
    mutating func interrupted(fnHeld: Bool, at time: TimeInterval) -> [Action] {
        fnDown = fnHeld
        guard !fnHeld, case .held(let since) = state else { return [] }
        state = .idle
        return time >= since + 0.250 ? [.recover] : [.cancel]
    }

    public mutating func handle(_ event: Event, at time: TimeInterval) -> [Action] {
        var actions: [Action] = []
        // At exactly 350 ms the second press still qualifies.
        if let deadline, time > deadline {
            state = .idle
            actions.append(.cancel)
        }
        switch event {
        case .escape:
            if state != .idle { state = .idle; actions.append(.cancel) }
        case .otherKey:
            if fnDown, state != .idle {
                if case .held(let since) = state, time >= since + 1 {
                    actions.append(.interruptedShortcut)
                } else { actions.append(.cancel) }
                state = .idle
            }
        case .down:
            guard !fnDown else { return actions }
            fnDown = true
            switch state {
            case .idle: state = .held(since: time); actions.append(.start)
            case .provisional: state = .latched; actions.append(.latch)
            case .latched: state = .idle; actions.append(.finish)
            case .held: break
            }
        case .up:
            guard fnDown else { return actions }
            fnDown = false
            if case .held(let since) = state {
                if time >= since + 0.250 { state = .idle; actions.append(.finish) }
                else { state = .provisional(released: time) }
            }
        case .tick: break
        }
        return actions
    }
}
