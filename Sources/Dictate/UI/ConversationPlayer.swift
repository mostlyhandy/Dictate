import AVFoundation
import DictateCore
import SwiftUI

@Observable @MainActor
final class ConversationPlayer {
    private var audio: AVAudioPlayer?
    private var timer: Timer?
    var position: Double = 0
    var playing = false
    var speed: Float = 1 { didSet { audio?.rate = speed } }
    var waveform: [Float] = []
    var failure: String?

    func load(_ item: Conversation) async {
        do {
            let audio = try AVAudioPlayer(contentsOf: item.audio)
            audio.enableRate = true
            audio.rate = speed
            self.audio = audio
            if let cached = item.document.waveform { waveform = cached }
            else { waveform = try await item.waveform() }
        } catch {
            if !Task.isCancelled { failure = "Couldn’t open the saved audio." }
        }
    }

    func seek(_ seconds: Double, play: Bool = false) {
        guard let audio else { return }
        position = max(0, min(seconds, audio.duration))
        audio.currentTime = position
        if play && !playing { toggle() }
    }

    func toggle() {
        guard let audio else { return }
        if playing { pause(); return }
        if position >= audio.duration { seek(0) }
        guard audio.play() else { failure = "Playback could not start."; return }
        playing = true
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let audio = self.audio else { return }
                if audio.isPlaying { self.position = audio.currentTime }
                else { self.pause(); self.position = audio.duration }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func pause() {
        audio?.pause()
        timer?.invalidate()
        timer = nil
        playing = false
    }
}

struct PlaybackBar: View {
    let item: Conversation
    @Bindable var player: ConversationPlayer
    let bookmark: (Double) -> Void

    var body: some View {
        VStack(spacing: 10) {
            if let failure = player.failure { Text(failure).foregroundStyle(.secondary) }
            HStack(spacing: 14) {
                Text(Passage.time(player.position)).foregroundStyle(.primary)
                waveform
                Text(Passage.time(item.duration)).foregroundStyle(.secondary)
            }.font(.callout.monospacedDigit())
            HStack(spacing: 12) {
                Picker("Speed", selection: $player.speed) {
                    ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { speed in
                        Text("\(speed.formatted())×").tag(speed)
                    }
                }.labelsHidden().frame(width: 78).help("Playback speed")
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 18) {
                    Button("Back ten seconds", systemImage: "gobackward.10") { player.seek(player.position - 10) }
                        .help("Back ten seconds")
                    Button(player.playing ? "Pause" : "Play",
                           systemImage: player.playing ? "pause.circle.fill" : "play.circle.fill") {
                        player.toggle()
                    }
                    .font(.system(size: 38))
                    .help(player.playing ? "Pause" : "Play")
                    Button("Forward ten seconds", systemImage: "goforward.10") { player.seek(player.position + 10) }
                        .help("Forward ten seconds")
                }.font(.system(size: 19, weight: .medium)).buttonStyle(.plain)
                HStack(spacing: 10) {
                    Button("Toggle bookmark", systemImage: "bookmark") { bookmark(player.position) }
                        .help("Add or remove bookmark here")
                    Menu {
                        if item.document.bookmarks.isEmpty { Text("No bookmarks") }
                        ForEach(item.document.bookmarks, id: \.self) { time in
                            Button(Passage.time(time)) { player.seek(time, play: true) }
                        }
                    } label: {
                        Label("Bookmarks", systemImage: "list.bullet")
                    }.fixedSize().help("Jump to a bookmark")
                }.frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            }.labelStyle(.iconOnly)
        }.padding(.horizontal, 24).padding(.vertical, 14).background(.bar)
    }

    private var waveform: some View {
        let duration = max(0.001, item.duration)
        let progress = min(1, max(0, player.position / duration))
        return GeometryReader { proxy in
            ConversationWaveform(peaks: player.waveform, progress: progress)
                .padding(.vertical, 5)
                .overlay {
                    Canvas { context, size in
                        for time in item.document.bookmarks {
                            let x = time / duration * size.width
                            context.fill(Path(CGRect(x: x - 0.75, y: 5, width: 1.5, height: size.height - 10)),
                                         with: .color(.orange))
                            context.fill(Path(ellipseIn: CGRect(x: x - 3, y: 0, width: 6, height: 6)), with: .color(.orange))
                        }
                        let x = progress * size.width
                        context.fill(Path(roundedRect: CGRect(x: x - 1, y: 0, width: 2, height: size.height), cornerRadius: 1),
                                     with: .foreground)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    player.seek(item.duration * value.location.x / max(proxy.size.width, 1))
                })
        }
        .frame(height: 42)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(Passage.time(player.position))
        .accessibilityAdjustableAction { direction in player.seek(player.position + (direction == .increment ? 5 : -5)) }
    }
}

/// Keep the full time range visible at both thumbnail and player widths.
struct ConversationWaveform: View {
    let peaks: [Float]
    let progress: Double

    var body: some View {
        Canvas { context, size in
            guard !peaks.isEmpty else { return }
            let count = min(peaks.count, max(1, Int(size.width / 3)))
            let step = size.width / CGFloat(count)
            var unplayed = context
            unplayed.opacity = 0.45
            for i in 0..<count {
                let range = (i * peaks.count / count)..<((i + 1) * peaks.count / count)
                let value = peaks[range].reduce(0, +) / Float(range.count)
                let height = max(2, CGFloat(value) * size.height)
                let center = (CGFloat(i) + 0.5) * step
                let width = min(3, step * 0.62)
                let rect = CGRect(x: center - width / 2, y: (size.height - height) / 2, width: width, height: height)
                let bar = Path(roundedRect: rect, cornerRadius: width / 2)
                if center < progress * size.width {
                    context.fill(bar, with: .color(.accentColor))
                } else {
                    unplayed.fill(bar, with: .foreground)
                }
            }
        }
    }
}
