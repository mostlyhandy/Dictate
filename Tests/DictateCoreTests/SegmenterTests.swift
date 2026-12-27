import Foundation
import Testing
@testable import DictateCore

private func audio(_ seconds: Double, level: Float = 0.1) -> [Float] {
    [Float](repeating: level, count: Int((seconds * 16_000).rounded()))
}

private func segment(_ samples: [Float], chunkSize: Int) -> [[Float]] {
    var segmenter = AudioSegmenter()
    var segments: [[Float]] = []
    for offset in stride(from: 0, to: samples.count, by: chunkSize) {
        segments += segmenter.append(Array(samples[offset..<min(samples.count, offset + chunkSize)]))
    }
    let tail = segmenter.finish()
    if !tail.isEmpty { segments.append(tail) }
    return segments
}

@Test func segmenterWaitsForEightSecondsThenACompletePause() {
    var segmenter = AudioSegmenter()
    #expect(segmenter.append(audio(7, level: 0)).isEmpty)
    #expect(segmenter.append(audio(1)).isEmpty)
    #expect(segmenter.append(audio(0.34, level: 0)).isEmpty)
    let cut = segmenter.append(audio(0.01, level: 0))
    #expect(cut.count == 1)
    #expect(cut.first?.count == 130_560) // 8.16 s, within silence and on an 80 ms frame boundary
    #expect(cut.first?.suffix(2_560).allSatisfy { $0 == 0 } == true)
    #expect(segmenter.finish() == audio(0.19, level: 0))
    #expect(segmenter.finish().isEmpty)
}

@Test func segmenterNeverCutsSustainedSpeechOrBriefWordGaps() {
    var segmenter = AudioSegmenter()
    #expect(segmenter.append(audio(12)).isEmpty)
    #expect(segmenter.append(audio(0.34, level: 0)).isEmpty)
    #expect(segmenter.append(audio(0.02)).isEmpty)
    #expect(segmenter.append(audio(0.34, level: 0)).isEmpty)
    #expect(segmenter.append(audio(5)).isEmpty)
    #expect(segmenter.finish().count == audio(17.70).count)
}

@Test func segmenterPreservesEverySampleAcrossChunksAndCuts() {
    let samples = audio(8.1) + audio(0.5, level: 0.001) + audio(8.2, level: 0.2)
        + audio(0.5, level: 0) + audio(0.08, level: -0.1)
    let expected = segment(samples, chunkSize: 1_024)
    #expect(expected.count == 3)
    #expect(expected.flatMap { $0 } == samples)
    // Hardware rates and the meter timer deliver different chunk lengths.
    for size in [1, 341, 533, 4096, samples.count] {
        #expect(segment(samples, chunkSize: size) == expected)
    }
    #expect(expected.last?.suffix(1_280) == audio(0.08, level: -0.1).suffix(1_280))
    for finished in expected.dropLast() {
        #expect(finished.count >= 8 * 16_000)
        #expect(finished.count % 1_280 == 0)
        #expect(finished.suffix(1_600).allSatisfy { abs($0) < 0.005 })
    }
}

@Test func segmenterTailAndTextJoin() {
    #expect(segment([], chunkSize: 1024).isEmpty)
    #expect(segment(audio(1.3), chunkSize: 1024) == [audio(1.3)])
    #expect(AudioSegmenter.join([" First phrase. \n", "", "  Second phrase.", " \n ", "Tail."]) == "First phrase. Second phrase. Tail.")
    #expect(AudioSegmenter.join([]).isEmpty)
}
