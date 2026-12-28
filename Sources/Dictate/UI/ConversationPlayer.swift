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
        VStack(spacing: 8) {
            if let failure = player.failure { Text(failure).foregroundStyle(.secondary) }
            HStack {
                Text(Passage.time(player.position))
                waveform
                Text(Passage.time(item.duration))
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                Picker("Speed", selection: $player.speed) {
                    ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { speed in
                        Text("\(speed.formatted())×").tag(speed)
                    }
                }.labelsHidden().frame(width: 80)
                Spacer()
                Button("Back ten seconds", systemImage: "gobackward.10") { player.seek(player.position - 10) }
                Button(player.playing ? "Pause" : "Play",
                       systemImage: player.playing ? "pause.circle.fill" : "play.circle.fill") {
                    player.toggle()
                }.font(.system(size: 32))
                Button("Forward ten seconds", systemImage: "goforward.10") { player.seek(player.position + 10) }
                Spacer()
                Button("Toggle bookmark", systemImage: "bookmark") { bookmark(player.position) }
                    .help("Add or remove bookmark here")
                Menu("Bookmarks", systemImage: "bookmark.square") {
                    if item.document.bookmarks.isEmpty { Text("No bookmarks") }
                    ForEach(item.document.bookmarks, id: \.self) { time in
                        Button(Passage.time(time)) { player.seek(time, play: true) }
                    }
                }.menuStyle(.borderlessButton).fixedSize()
            }.labelStyle(.iconOnly).buttonStyle(.plain).font(.title3)
        }.padding(.horizontal, 22).padding(.vertical, 12).background(.bar)
    }

    private var waveform: some View {
        GeometryReader { proxy in
            Canvas { context, size in
                let width = size.width / CGFloat(max(1, player.waveform.count))
                let duration = max(0.001, item.duration)
                for (i, value) in player.waveform.enumerated() {
                    let x = CGFloat(i) * width
                    let height = max(2, CGFloat(value) * size.height)
                    let rect = CGRect(x: x, y: (size.height - height) / 2, width: max(1, width - 0.6), height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1),
                                 with: .color(x < player.position / duration * size.width ? .accentColor : .secondary.opacity(0.55)))
                }
                for time in item.document.bookmarks {
                    context.fill(Path(CGRect(x: time / duration * size.width, y: 0, width: 2, height: size.height)), with: .color(.orange))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                player.seek(item.duration * value.location.x / max(proxy.size.width, 1))
            })
        }
        .frame(height: 36)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(Passage.time(player.position))
        .accessibilityAdjustableAction { direction in player.seek(player.position + (direction == .increment ? 5 : -5)) }
    }
}
