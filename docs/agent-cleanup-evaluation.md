# Agent cleanup regression checks

Run `swift test --no-parallel --filter agentEdit` from the checkout. The tests use scripted replies, a fixed vocabulary and temporary preferences. They do not sign in, read your history or contact a service.

## Paired replies

For every input, the [test](../Tests/DictateCoreTests/AgentEditEvaluationTests.swift) sends the intended revision and a deliberately flawed revision through Agent cleanup separately. A retry receives the same proposed text. The assertion compares the finished text, including local filler removal and straight quotes.

- [Reference pairs](../eval/quality.json) cover approval, spelling, correction and number formatting. Some originals already match the intended result.
- [Mixed edits](../Tests/DictateCoreTests/Fixtures/agent-edits.json) combine a useful change with a mistake. The set emphasizes count formatting to isolate the effect of a second edit.
- [Prose pairs](../Tests/DictateCoreTests/Fixtures/agent-prose.json) include less regular sentences and an identifier that resembles a count.

For a faithful proposal, require the intended text without fallback. For a flawed proposal, allow the finished original, the intended text or an explicitly reviewed partial result. A partial result must leave the affected wording intact. Reject any unrecognized combination. The printed recovery counts exclude unchanged originals. Keep the groups separate. These are stress cases and cannot estimate live error rates.

## Why the complete text matters

The hybrid case starts with “Maybe export the draft. Keep the original.” The proposed rewrite says “Keep the original. Export the draft.” Combining the first original sentence with the second proposal would produce “Maybe export the draft. Export the draft.” A check for “maybe” alone would miss the lost instruction and the new unconditional command.

The passage tests cover 119, 120, 299, 300, 649 and 650 words with a changed instruction or a missing reply. At 120 and 650 words they exercise failure in both the first and last passage. Check that valid improvements survive elsewhere and that the original is preserved when nothing useful can be recovered.

Other tests exercise literal text, cursor context, retries, custom styles and text-free statistics. These checks do not exercise speech recognition or physical paste. See [live verification](quality.md#repeatable-checks) for optional synthetic checks with a signed-in account.
