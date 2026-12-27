import Foundation
import Testing
@testable import DictateCore

private func texts(_ source: String) -> [String] { ReadText.clauses(from: source).map(\.text) }

@Test func sentencesBecomeClausesAndLongOnesSplitNearTheMiddle() {
    #expect(texts("Hey, quick one before tomorrow. Sounds good!") == ["Hey, quick one before tomorrow.", "Sounds good!"])
    #expect(texts("Legal signed off on the new onboarding flow, but they want the consent copy moved above the fold.")
        == ["Legal signed off on the new onboarding flow,", "but they want the consent copy moved above the fold."])
    // No clause mark to split at: the long sentence stays whole.
    let long = "The pull request fixes a race condition in the audio engine when the microphone is unplugged mid-recording."
    #expect(texts(long) == [long])
}

@Test func numbersAndDecimalsAreNeverSplit() {
    #expect(texts("Revenue grew 23 percent to 4,200,000 dollars and churn fell from 6.1 to 3.8 percent over the full year.")
        == ["Revenue grew 23 percent to 4,200,000 dollars and churn fell from 6.1 to 3.8 percent over the full year."])
    #expect(texts("The meeting moved to 3:30 PM on March 14th.") == ["The meeting moved to 3:30 PM on March 14th."])
}

@Test func urlsBecomeLinkToHost() {
    #expect(texts("See https://github.com/pingdotgg/t3code for details.") == ["See link to github.com for details."])
    #expect(texts("Docs: (www.example.com/a?b=1).") == ["Docs: link to example.com."])
}

@Test func markdownIsReadAsProse() {
    let source = """
        # Plan
        - **First**, build the reader.
        - Then the `pill`.
        > Quoted _note_
        1. Ship it
        """
    #expect(texts(source) == ["Plan", "First, build the reader.", "Then the pill.", "Quoted note", "Ship it"])
}

@Test func codeBlocksAreSummarized() {
    let source = """
        Run this:
        ```swift
        let a = 1
        let b = 2
        ```
        Done.
        """
    #expect(texts(source) == ["Run this:", "code block, 2 lines.", "Done."])
    #expect(texts("```\nx\n") == ["code block, 1 line."])
}

@Test func emojiAreDroppedButSentenceEndsSurvive() {
    #expect(texts("It's really good 🎉. Ship it 👍🏽") == ["It's really good.", "Ship it"])
    #expect(texts("🎉🎉") == [])
}

@Test func dashesAndAmpersands() {
    #expect(texts("Research & development") == ["Research and development"])
    #expect(texts("The best tools disappear — you stop noticing the keyboard, the cursor and the menus entirely.")
        == ["The best tools disappear, you stop noticing the keyboard,", "the cursor and the menus entirely."])
    #expect(texts("Quick note — the build passed.") == ["Quick note, the build passed."])
}

@Test func sourceRangesPointAtTheOriginalText() {
    let source = "Hi **there**. 👋 See https://x.com, ok?"
    let clauses = ReadText.clauses(from: source)
    let string = source as NSString
    #expect(clauses.map { string.substring(with: $0.sourceRange) } == ["Hi **there**.", "See https://x.com, ok?"])
    // UTF-16 offsets: the emoji before "See" is two units.
    #expect(clauses[1].sourceRange.location == (source as NSString).range(of: "See").location)
}

@Test func wordTimingFollowsLettersAndPauses() {
    let starts = ReadText.wordStarts(["Hi,", "wonderful", "world."], duration: 2)
    #expect(starts[0] == 0)
    #expect(starts[1] > 0 && starts[2] > starts[1] && starts[2] < 2)
    // The comma's pause gives "Hi," more time than its two letters alone.
    let plain = ReadText.wordStarts(["Hi", "wonderful", "world."], duration: 2)
    #expect(starts[1] > plain[1])
    #expect(ReadText.wordIndex(at: 0, starts: starts) == 0)
    #expect(ReadText.wordIndex(at: starts[2] + 0.01, starts: starts) == 2)
    #expect(ReadText.wordIndex(at: 99, starts: starts) == 2)
    #expect(ReadText.wordStarts([], duration: 1).isEmpty)
}

@Test func kokoroDurationsGiveWordStarts() {
    // BOS (4 frames of silence), "hi" (2+2), space (1), "ðɛɹ," (1+1+1+1), EOS (3): 16 frames over 1.6 s of audio.
    let phonemes = "hi ðɛɹ,"
    let durations: [Int32] = [4, 2, 2, 1, 1, 1, 1, 1, 3]
    let starts = ReadText.spokenWordStarts(phonemes: phonemes, tokens: 9, durations: durations, samples: 38_400)
    #expect(starts == [0.4, 0.9])
    // Tokens that don't line up with the phonemes (a dropped scalar) fall back to the estimate.
    #expect(ReadText.spokenWordStarts(phonemes: phonemes, tokens: 8, durations: Array(durations.dropLast()), samples: 38_400) == nil)
    // Punctuation on its own isn't a word.
    #expect(ReadText.spokenWordStarts(phonemes: "a , b", tokens: 7, durations: [1, 1, 1, 1, 1, 1, 1], samples: 24_000)?.count == 2)
}

@Test func spokenWordsMapOntoWrittenOnesInOrder() {
    #expect(ReadText.align([0, 1, 2], toWords: 3) == [0, 1, 2])
    // "grew 23 percent" is spoken as "grew twenty three percent".
    #expect(ReadText.align([0, 1, 2, 3], toWords: 3) == [0, 1, 2])
    #expect(ReadText.align([0, 1], toWords: 3) == [0, 0, 1])
}

@Test func codeShapedWordsAreReadAsWords() {
    #expect(texts("See Sources/DictateCore/Reader.swift:383 for the fix.") == ["See Reader dot swift line 383 for the fix."])
    #expect(texts("The test national_curriculum_year_codes failed.") == ["The test national curriculum year codes failed."])
    #expect(texts("Reverted commit f0fbacf7 on main.") == ["Reverted commit on main."])
    #expect(texts("Run Dictate --t3-latest now.") == ["Run Dictate t 3 latest now."])
    #expect(texts("The DictationModel.readAloud() method changed.") == ["The Dictation Model read Aloud method changed."])
    #expect(texts("It uses AXUIElementCopyMultipleAttributeValues now.")
        == ["It uses AXUI Element Copy Multiple Attribute Values now."])
    #expect(texts("Set readT3Replies to true.") == ["Set read T 3 Replies to true."])
}

/// From real T3 replies (December 2026) that came out as gibberish.
@Test func agentCodeReferencesReadCleanly() {
    #expect(texts("It reads the windows `{grid, masonry}` (`V/workspace-view/state.ts:119-122`).")
        == ["It reads the windows grid, masonry state dot ts line 119."])
    #expect(texts("See `view_service.rs:4,886-897` and residency `:845`.")
        == ["See view service dot rs line 4 and residency line 845."])
    #expect(texts("**(a)** means a native change.") == ["a means a native change."])
    #expect(texts("Ids look like `thumbnail-grid:${string}` now.") == ["Ids look like thumbnail-grid: string now."])
    #expect(texts("It can't index Readonly<Record<WorkflowMode, Descriptor>>.")
        == ["It can't index Readonly Record Workflow Mode, Descriptor."])
    #expect(texts("Rename it in thread:delegated-task:command%3Amcp%3A4beaac07-0aaa-4f15-920f-201277477a12 today.")
        == ["Rename it in thread delegated-task command mcp today."])
    // Money and times keep their marks.
    #expect(texts("It costs $5 at 3:30.") == ["It costs $5 at 3:30."])
}

@Test func keysAndLabelsAreSpelledForTheVoice() {
    #expect(texts("Press fn + ⌥ to read.") == ["Press F N plus option to read."])
    #expect(texts("Esc stops it in T3 Code.") == ["escape stops it in T 3 Code."])
    #expect(texts("Settings → General → Reading") == ["Settings, General, Reading"])
    #expect(texts("It runs on the M1 Air.") == ["It runs on the M 1 Air."])
}

@Test func ordinaryWordsAndNumbersAreLeftAlone() {
    #expect(texts("On March 14th, revenue grew 4.2 percent in 2026, at 3:30 PM.")
        == ["On March 14th, revenue grew 4.2 percent in 2026, at 3:30 PM."])
    #expect(texts("It's an end-to-end test of C++ code.") == ["It's an end-to-end test of C plus plus code."])
}
