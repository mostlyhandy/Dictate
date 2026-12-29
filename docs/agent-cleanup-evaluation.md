# Agent cleanup evaluation

Run `swift test --no-parallel --filter agentEdit` from the checkout. The tests use scripted replies and do not sign in, read the active profile, or send anything to a service. Search the output for `Agent eval`. The comparison prints weaknesses in the existing app and experimental policies. A passing run checks the asserted contracts, not the safety of every policy.

## Questions

- Does the final pasted text preserve who should act, what should happen, and under which conditions?
- If a reply changes a protected detail, can we keep a separate valid edit?
- How much good cleanup would a stricter policy discard?

## Replay

Each pair supplies a source, an intended revision, and a deliberately flawed revision. The 19 reference pairs come from [the existing evaluation](../eval/quality.json). The [mixed cases](../Tests/DictateCoreTests/Fixtures/agent-edits.json) each include a useful change beyond the existing local filler removal. They stress rejection and recovery. They deliberately emphasize simple count formatting to isolate the effect of a second edit. Scores describe the fixtures. They cannot estimate how often a user encounters an error.

The current policy runs the real Agent cleanup and local finishing code with a fixed proposal, including on retry. A fixed bad reply simulates a persistent error. It cannot measure how often a retry helps. The other policies are offline experiments on the same proposals.

- **Sentence checks** apply the existing checks to each sentence and to the joined text.
- **Restricted edits** also require a changed sentence to match a transformation derived locally from the original. Ambiguous alignment keeps the original. Sentence splitting here supports controlled single-line examples only.
- **Local formatting** derives a proposal from each original sentence without looking at a reply. It uses the same segmentation, transformations, per-sentence checks and whole-text checks as restricted edits. The difference is whether the model must agree.

All four paths use Agent finishing before comparison. Exact means a change that achieved the annotated target, including punctuation. Preserved means an already-correct original stayed correct. Original means the local fallback when it differs from the target. Unsafe means a known harmful output, including a harmful combination of sentences. Any other output needs separate review, even when the run passes. The mixed and prose sets require a real improvement over the fallback.

The passage probe checks 299, 300, 649 and 650 words with a wrong final instruction or a missing reply. At 650 words it also checks failure in the first passage. The simulation joins passages with paragraph breaks and runs the finalizer once. A separate probe measures changes to literal text in the local finalizer. Neither uses real dictations.

These standalone replays force cleanup with an empty learned profile and a fixed dictionary. They exclude shortcut handling, audio, cursor context, learned preferences, multiline rewrites and delivery to another app.

The [prose set](../Tests/DictateCoreTests/Fixtures/agent-prose.json) was added after narrowing the formatting rules on the mixed set. It tests transfer to less regular sentences, including an identifier that resembles a count. Some inputs were used for the separate prompt comparison. This is a small challenge set, not a random sample. Keep the three groups separate when reporting results.

## How to read the results

Changing a word can matter even if every keyword survives. For example, moving “only” between actions changes which action has a restriction. A condition can also change from “if the check fails” to “if the check passes” without losing the word “if.”

The hybrid case shows a risk specific to partial recovery. The source says “Maybe export the draft. Keep the original.” The proposed rewrite says “Keep the original. Export the draft.” Keeping the first source sentence while accepting the second proposal produces “Maybe export the draft. Export the draft.” The whole-text check still sees “maybe.” The output has lost the instruction to keep the original and gained an unconditional command. A second whole-text check with the same heuristics cannot prove that a combination is safe.

For future candidates, check the text after local finishing, including paths, quoted words and literal answers. Report exact recoveries, unchanged originals, known harmful outputs and every unclassified output. Check faithful replies separately to measure lost cleanup. A policy that always keeps the original will avoid many errors without improving the dictation.
