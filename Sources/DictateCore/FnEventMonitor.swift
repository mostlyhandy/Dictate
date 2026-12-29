import AppKit
import ApplicationServices
import os

@MainActor
public final class FnEventMonitor {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var timer: Timer?
    private var gesture = FnGesture()
    private var fnDown = false
    private var inputCount: UInt = 0
    private var generation: UInt = 0
    private static let log = Logger(subsystem: "com.mostlyhandy.dictate", category: "Recording")
    var holdStartedAt: TimeInterval? {
        if case .held(let since) = gesture.state { return since }
        return nil
    }
    var userInputCount: UInt? {
        guard let tap, CGEvent.tapIsEnabled(tap: tap) else { return nil }
        return inputCount
    }
    public var onAction: ((FnGesture.Action) -> Void)?
    /// Shift held with Fn, in either order: the dictation is an edit of the selection.
    public var onShift: (() -> Void)?
    /// fn + ⌥: read aloud (or stop reading).
    public var onRead: (() -> Void)?
    var onReturn: (() -> Void)?
    /// A short fn tap ran out with no second press, so dictation discarded it. The reader uses it to pause or resume.
    public var onTap: (() -> Void)?
    /// Esc went down, before dictation sees it. Still passed through to the focused app.
    /// True when fn was just tapped and the gesture is only waiting for a possible second tap.
    public var onEscape: ((Bool) -> Void)?
    private var chord = ReadChord()
    public init() {}

    @discardableResult
    public func start() -> Bool {
        guard tap == nil else { return true }
        let mask = [CGEventType.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            // This tap is scheduled exclusively on the main run loop below.
            MainActor.assumeIsolated {
                let monitor = Unmanaged<FnEventMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.receive(type, event: event)
            }
            // Fn shortcuts must retain their normal behavior in the focused app.
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                         options: .defaultTap, eventsOfInterest: CGEventMask(mask),
                                         callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }
    public func reset() {
        timer?.invalidate(); timer = nil
        gesture.reset()
        chord.reset()
    }
    public func stop() {
        generation &+= 1
        reset()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil; source = nil; fnDown = false
    }

    private func receive(_ type: CGEventType, event: CGEvent) {
        if [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type),
           event.getIntegerValueField(.eventSourceUserData) != DictationPasteboard.syntheticEventTag {
            inputCount &+= 1
        }
        // Opening or closing AVAudioEngine can take longer than the system's
        // event-tap deadline. Return the original event immediately and process
        // snapshots in order. A stopped monitor must not replay queued input.
        let session = generation
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            inputCount &+= 1
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            let down = CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn)
            let time = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == session else { return }
                Self.log.notice("Fn monitor interrupted, held \(down)")
                self.fnDown = down
                if !down { self.chord.reset() }
                for action in self.gesture.interrupted(fnHeld: down, at: time) { self.onAction?(action) }
            }
            return
        }
        guard type == .flagsChanged || type == .keyDown else { return }
        let time = Double(event.timestamp) / 1e9
        let modifiers = type == .flagsChanged
        let keycode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let repeated = !modifiers && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == session else { return }
            self.process(modifiers: modifiers, keycode: keycode, flags: flags, repeated: repeated, at: time)
        }
    }

    private func process(modifiers: Bool, keycode: Int64, flags: CGEventFlags, repeated: Bool, at time: TimeInterval) {
        if modifiers {
            let down = flags.contains(.maskSecondaryFn)
            if down != fnDown {
                fnDown = down
                if down {
                    // ⌥ already held: a read chord, and no recording starts.
                    if chord.handle(.fnDown(optionHeld: flags.contains(.maskAlternate)), at: time) == .read {
                        onRead?(); return
                    }
                    feed(.down, at: time)
                    if flags.contains(.maskShift) { onShift?() }
                } else {
                    if chord.handle(.fnUp, at: time) == .swallow { return }
                    feed(.up, at: time)
                }
            } else if keycode == 56 || keycode == 60 {
                // Shift alone is not a shortcut, so it marks an edit instead of cancelling.
                if down, flags.contains(.maskShift) { onShift?() }
            } else if down, keycode == 58 || keycode == 61 {
                if chord.inReadPress { return }
                guard flags.contains(.maskAlternate) else { feed(.otherKey, at: time); return }
                var recording = false
                if case .held = gesture.state { recording = true }
                switch chord.handle(.optionDown, at: time, recordingFromThisPress: recording) {
                case .cancelRecordingAndRead:
                    // fn came first by a moment: drop the recording it started without a word, then read.
                    timer?.invalidate(); timer = nil
                    gesture.reset()
                    onAction?(.cancel)
                    onRead?()
                case .swallow, .read: break
                case .passToGesture: feed(.otherKey, at: time)
                }
            } else if down, keycode != 63 {
                feed(.otherKey, at: time)
            }
        } else {
            if keycode == 36, !flags.contains(.maskShift), !repeated {
                onReturn?()
            }
            let escape = keycode == 53
            if escape {
                var tapPending = false
                if case .provisional = gesture.state { tapPending = true }
                onEscape?(tapPending)
            }
            feed(escape ? .escape : .otherKey, at: time)
        }
    }

    private func feed(_ event: FnGesture.Event, at time: TimeInterval) {
        var provisional = false
        if case .provisional = gesture.state { provisional = true }
        for action in gesture.handle(event, at: time) {
            onAction?(action)
            // Only the double-tap window running out is a tap; Esc or a shortcut cancels for other reasons.
            if action == .cancel, provisional, event == .tick || event == .down { onTap?() }
        }
        timer?.invalidate(); timer = nil
        if let deadline = gesture.deadline {
            // A press at the exact boundary is still a double tap.
            let delay = max(0.001, deadline - ProcessInfo.processInfo.systemUptime + 0.001)
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.feed(.tick, at: ProcessInfo.processInfo.systemUptime) }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }
}
