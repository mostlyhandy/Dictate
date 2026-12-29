import AppKit
import DictateCore
import Observation
import SwiftUI

private final class RecordingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// What the pill shows. Transcribing, cleaning and loading the voice read as one "working" beat.
enum HUDPhase: Equatable {
    case hidden, listening(handsFree: Bool), working, speaking, paused, message(String, failed: Bool)

    /// Dictation outranks reading, a playing read outranks a message, and a paused read sits under both.
    static func current(state: DictationState, reader: Reader.Phase, showMessage: Bool) -> HUDPhase {
        switch state {
        case .recording(let handsFree): return .listening(handsFree: handsFree)
        case .transcribing, .cleaning: return .working
        default: break
        }
        switch reader {
        case .speaking: return .speaking
        case .loading: return .working
        case .idle, .paused: break
        }
        if showMessage, let message = message(state) { return message }
        return reader == .paused ? .paused : .hidden
    }

    static func message(_ state: DictationState) -> HUDPhase? {
        switch state {
        case .failed(let message): .message(message, failed: true)
        case .copied(let message), .notice(let message): .message(message, failed: false)
        case .idle, .recording, .transcribing, .cleaning: nil
        }
    }
}

@MainActor
final class RecordingHUDController {
    static let size = NSSize(width: 420, height: 72)
    private let model: DictationModel
    private let panel: RecordingPanel
    private var observing = false
    private var hiding: Task<Void, Never>?
    private var messageTimer: Task<Void, Never>?
    private var lastState: DictationState = .idle
    private var showMessage = false
    private let display = HUDDisplay()

    init(model: DictationModel) {
        self.model = model
        panel = RecordingPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: RecordingHUD(model: model, display: display))
    }
    func start() { observing = true; observe() }
    func stop() { observing = false; panel.orderOut(nil) }

    private func observe() {
        guard observing else { return }
        var state = DictationState.idle, reader = Reader.Phase.idle
        withObservationTracking {
            state = model.state
            reader = model.reader.phase
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        if state != lastState {
            lastState = state
            // A new message shows for three seconds; the dictation state itself stays as it is.
            messageTimer?.cancel()
            showMessage = HUDPhase.message(state) != nil
            if showMessage {
                messageTimer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled, let self else { return }
                    self.showMessage = false
                    self.show(HUDPhase.current(state: self.lastState, reader: self.model.reader.phase, showMessage: false))
                }
            }
        }
        show(HUDPhase.current(state: state, reader: reader, showMessage: showMessage))
    }

    private func show(_ phase: HUDPhase) {
        hiding?.cancel()
        if phase != .hidden, !panel.isVisible { position(); panel.orderFrontRegardless() }
        display.phase = phase
        if phase == .hidden {
            // Let the pill animate out before the panel goes away.
            hiding = Task { [panel] in
                try? await Task.sleep(for: .milliseconds(250))
                if !Task.isCancelled { panel.orderOut(nil) }
            }
        }
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let frame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: frame.midX - Self.size.width / 2, y: frame.minY + 10))
    }
}

/// The phase the pill renders. Separate from the model so an error can be shown,
/// then dismissed, without changing dictation state.
@Observable @MainActor
final class HUDDisplay {
    var phase: HUDPhase = .hidden
}

private struct RecordingHUD: View {
    let model: DictationModel
    let display: HUDDisplay

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
            if display.phase != .hidden {
                pill
                    .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: RecordingHUDController.size.width, height: RecordingHUDController.size.height)
        .animation(.spring(duration: 0.32, bounce: 0.25), value: display.phase)
    }

    private var pill: some View {
        HStack(spacing: 8) {
            switch display.phase {
            case .listening(let handsFree):
                if handsFree {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.7))
                        .transition(.scale.combined(with: .opacity))
                }
                if let warning = model.microphoneWarning {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(warning).font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                } else {
                    Waveform(model: model)
                }
                // Agent is the default; only a different style is worth a glance.
                if model.activeEdit {
                    Text("Edit")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                } else if model.activeStyle != .agent {
                    Text(model.activeStyle.rawValue)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }
            case .working:
                WorkingDots()
                if model.state == .transcribing && !model.isReady {
                    Text("Preparing speech recognition…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                }
            case .speaking:
                SpeakingBars(reader: model.reader)
                Ticker(reader: model.reader)
                if model.settings.readSpeed != 1 {
                    Text(String(format: "%.1f×", model.settings.readSpeed))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.7))
                        .monospacedDigit()
                }
            case .paused:
                Image(systemName: "pause.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(width: 18)
                Ticker(reader: model.reader).opacity(0.5)
            case .message(let message, let failed):
                Circle().fill(failed ? Color(red: 1, green: 0.36, blue: 0.33) : .white.opacity(0.6)).frame(width: 6, height: 6)
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 340)
            case .hidden:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
        .background {
            Capsule().fill(.black.opacity(0.86))
            Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
        .padding(.bottom, 14)
    }
}

/// Bars scroll right to left: the newest level enters on the right.
private struct Waveform: View {
    static let count = 13
    let model: DictationModel
    private var levels = SwiftUI.State(initialValue: [Float](repeating: 0, count: Waveform.count))

    init(model: DictationModel) { self.model = model }

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<Self.count, id: \.self) { index in
                Capsule()
                    .fill(.white.opacity(0.92))
                    .frame(width: 3, height: height(levels.wrappedValue[index]))
            }
        }
        .frame(height: 18)
        .animation(.linear(duration: 1.0 / 30), value: levels.wrappedValue)
        .onChange(of: model.inputLevel) { _, level in
            var next = levels.wrappedValue
            next.removeFirst()
            next.append(level)
            levels.wrappedValue = next
        }
    }

    private func height(_ level: Float) -> CGFloat {
        // Speech sits around 0.5–0.8 on the -60…0 dB scale; stretch that range so it reads.
        let shaped = max(0, min(1, (CGFloat(level) - 0.25) / 0.6))
        return 3 + shaped * 15
    }
}

/// Speaking bars open out from the center, where listening bars scroll in from the right:
/// the one cue that says who's talking.
private struct SpeakingBars: View {
    static let count = 9
    let reader: Reader

    var body: some View {
        TimelineView(.animation) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            // Same shaping as the microphone bars, so a voice and a speaker look alike.
            let level = max(0, min(1, (CGFloat(reader.outputLevel) - 0.25) / 0.6))
            HStack(spacing: 2.5) {
                ForEach(0..<Self.count, id: \.self) { index in
                    let distance = abs(CGFloat(index) - CGFloat(Self.count - 1) / 2) / (CGFloat(Self.count - 1) / 2)
                    let wobble = 0.6 + 0.4 * (sin(time * (6 + Double(index) * 1.3) + Double(index) * 2.1) + 1) / 2
                    Capsule()
                        .fill(.white.opacity(0.92))
                        .frame(width: 3, height: 3 + level * 15 * (1 - distance * 0.7) * wobble)
                }
            }
            .frame(height: 18)
        }
    }
}

/// One line of the clause being read. It glides with the voice: the focal point moves through each
/// word over the time Kokoro spends saying it, instead of jumping word to word.
///
/// Word positions are measured from the font, not read back from layout. A layout preference fed
/// back into the offset looped every frame at clause changes and saturated the CPU (November 18).
private struct Ticker: View {
    static let width: CGFloat = 220
    /// The spoken word's center sits at the middle of the line, where the eye rests.
    static let focus: CGFloat = 0.5
    static let spacing: CGFloat = 4
    static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    let reader: Reader

    var body: some View {
        let words = reader.currentClause?.words ?? []
        let current = min(reader.wordIndex, max(0, words.count - 1))
        let centers = Self.centers(of: words)
        HStack(spacing: Self.spacing) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                Text(word)
                    .foregroundStyle(.white.opacity(index < current ? 0.55 : index == current ? 1 : 0.32))
            }
        }
        .font(Font(Self.font))
        .lineLimit(1)
        .fixedSize()
        .animation(.easeOut(duration: 0.18), value: current)
        .offset(x: Self.width * Self.focus - glide(current: current, centers: centers))
        // Ticks arrive 30 times a second; animating across each keeps the motion continuous.
        .animation(.linear(duration: 1.0 / 30), value: reader.playhead)
        .id(reader.clauseIndex)
        .transition(.opacity)
        .frame(width: Self.width, alignment: .leading)
        .clipped()
        .mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.16),
                                   .init(color: .black, location: 0.84), .init(color: .clear, location: 1)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .animation(.easeInOut(duration: 0.25), value: reader.clauseIndex)
    }

    /// Each word's center from the line's leading edge, laid out as the HStack lays them out.
    /// Cached for the active clause so 30 Hz playhead ticks don't re-measure every word with AppKit.
    @MainActor private static var cachedWords: [String] = []
    @MainActor private static var cachedCenters: [CGFloat] = []

    @MainActor static func centers(of words: [String]) -> [CGFloat] {
        if words == cachedWords { return cachedCenters }
        var x: CGFloat = 0
        let computed = words.map { word in
            let width = ceil((word as NSString).size(withAttributes: [.font: font]).width)
            defer { x += width + spacing }
            return x + width / 2
        }
        cachedWords = words
        cachedCenters = computed
        return computed
    }

    /// Where the focal point sits: partway from this word's center to the next one's, by how far through
    /// the word the voice is.
    private func glide(current: Int, centers: [CGFloat]) -> CGFloat {
        guard centers.indices.contains(current) else { return 0 }
        let here = centers[current], starts = reader.wordStarts
        guard current + 1 < centers.count, starts.indices.contains(current + 1) else { return here }
        let span = starts[current + 1] - starts[current]
        guard span > 0 else { return here }
        let progress = max(0, min(1, (reader.playhead - starts[current]) / span))
        return here + (centers[current + 1] - here) * CGFloat(progress)
    }
}

private struct WorkingDots: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    let wave = (sin((t * 2 * .pi / 0.9) - Double(index) * 0.7) + 1) / 2
                    Circle()
                        .fill(.white)
                        .frame(width: 5, height: 5)
                        .opacity(0.3 + 0.7 * wave)
                        .scaleEffect(0.8 + 0.25 * wave)
                }
            }
            .frame(width: 44, height: 18)
        }
    }
}
