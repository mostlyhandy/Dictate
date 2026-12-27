import AVFoundation
import Testing
@testable import DictateCore

private func inputBuffer(sampleRate: Double, channelLevels: [Float]) throws -> AVAudioPCMBuffer {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                          channels: AVAudioChannelCount(channelLevels.count), interleaved: false))
    let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_024))
    input.frameLength = input.frameCapacity
    let channels = try #require(input.floatChannelData)
    for channel in channelLevels.indices {
        for frame in 0..<Int(input.frameLength) { channels[channel][frame] = channelLevels[channel] }
    }
    return input
}

@Test func captureDownmixesEitherStereoChannel() throws {
    for channel in 0..<2 {
        let input = try inputBuffer(sampleRate: 16_000, channelLevels: channel == 0 ? [0.5, 0] : [0, 0.5])

        // Exercise the same conversion and silence gate as the microphone tap.
        let capture = try CaptureBuffer(inputFormat: input.format)
        for _ in 0..<16 { capture.append(input) }
        let samples = try capture.finish()
        #expect(samples.count >= 4_800)
        let containsAudio = AudioCapture.hasAudio(samples)
        #expect(containsAudio, "Microphone audio on channel \(channel + 1) must survive downmixing")
    }
}

@Test func capturePreservesSamplesAcrossFormatChange() throws {
    let monoInput = try inputBuffer(sampleRate: 16_000, channelLevels: [0.25])
    let previous = try CaptureBuffer(inputFormat: monoInput.format)
    for _ in 0..<16 { previous.append(monoInput) }
    let prefix = try previous.finish()
    #expect(!prefix.isEmpty)

    let stereoInput = try inputBuffer(sampleRate: 48_000, channelLevels: [0, -0.5])
    let replacement = try CaptureBuffer(inputFormat: stereoInput.format, preserving: prefix)
    for _ in 0..<32 { replacement.append(stereoInput) }
    let recorded = try replacement.finish()
    let prefixIsIntact = recorded.starts(with: prefix)
    let suffixContainsAudio = AudioCapture.hasAudio(Array(recorded.dropFirst(prefix.count)))
    #expect(prefixIsIntact)
    #expect(suffixContainsAudio)

    // A late callback from the removed tap cannot add audio after its buffer was drained.
    previous.append(monoInput)
    let lateSamples = try previous.finish()
    #expect(lateSamples.isEmpty)
}
