# Dictation quality

New installations use a neutral dictionary. Existing personal dictionaries stay intact. Dictate uses nearby words to distinguish photo software and browsers. Explicit Full Send and Full Stop are instructions. Check the wording notice when the recognizer heard something ambiguous such as “we’ll send”. Dictate never presses Return for you.

Agent cleanup checks for changed instructions, conditions, qualifications, known targets and quantities after removing cursor echoes. If a check fails, Dictate keeps the original transcript with its usual filler removal. History shows the reason. These checks are heuristics. They cannot detect every change in meaning or recover a phrase the recognizer never heard. Review consequential requests before sending.

## Learning from T3 corrections

Turn on **Settings → Dictionary → Learn from T3 corrections**. After dictating into T3 using Agent style, edit the draft and press Return to send. Dictate looks for a matching passage in your latest visible message through local Accessibility. This works independently of where the T3 thread runs. Sending by mouse, a slow render, switching windows or rewriting several parts of a message can prevent a match.

The same edit in two distinct messages during a session can produce a suggestion. The menu and the Dictionary badge indicate pending suggestions. Review the scope before choosing **Remember**.

- **Add** saves a spelling as a dictionary word for cleanup. A spelling correction can qualify even if cleanup introduced the error.
- **Remember** on a pronunciation stores a short recognition error and its corrected name. The error must also appear in the raw transcript. For example, changing “Luminor” to “Luminar” in two photography requests can teach that correction for photography. Rules can also cover development, browser terms or all Agent dictations. A matched rule takes priority over conflicting dictionary hints for that request without editing the dictionary. Corrections apply at word boundaries. Dictate keeps the original transcript and does not retrain the speech model.
- **Remember** on a writing preference guides Agent cleanup in Clean, As Said. Dictate looks for contractions, simpler wording, replacing em dashes with commas, dropping a single sentence's final period and restoring familiar spoken phrases such as “I think”, “maybe” and “if possible”. A phrase preference protects words you spoke and never asks for them to be added. Custom rewrites, Messages, Email and selection edits keep their own instructions.

Dictate considers up to twelve recent pastes from the last thirty minutes. Name suggestions require at least seven words and a capitalized correction. Writing suggestions require at least five words. Sent messages and pending examples stay in memory. **Dismiss** hides a suggestion for the session. Turning learning off, clearing History or quitting discards the pending evidence. Existing dictation History is separate.

Approved rules live in `personalization.json` on this Mac. They stay active until you choose **Remove** under Saved Agent rules. With optional [device sync](devices.md), saved rules and terms also apply on your paired Macs. Cleanup requests include applicable corrected words, your dictionary and approved writing instructions. Pending evidence is never sent for learning.

## Timing

After a long idle period, waking the Mac or starting dictation queues a local silent prediction to warm the recognizer. During recording, recognition continues at pauses. Only after release, standalone Agent requests of at least 300 words can run in two parallel passages, or three from 650 words. Splits require sentence boundaries. Each passage and the joined result must pass validation. A single failure preserves the complete raw input. Existing field text, custom rewrites, selected-text edits, messages and email retain a single cleanup. Parallel requests can consume more plan usage.

## Repeatable checks

- Run `swift test --no-parallel` for deterministic guard, timing, ordering and recovery cases. Each row in [the quality set](../eval/quality.json) pairs a permitted revision with a deliberately unsafe revision. Include a new pair when fixing a regression.
- Run `scripts/build-app.sh --stage` for a signed candidate without installing it.
- Run `bun run eval/quality.ts build/Dictate.app/Contents/MacOS/Dictate --live` to exercise the signed-in cleaner. It sends synthetic prompts with the active dictionary and style. Compare missing instructions, wording differences, fallbacks and latency across builds. This forces cleanup even for short phrases. The [long case](../eval/long-quality.txt) checks the last instruction after a split.
- To measure recognition separately, install Bun and FFmpeg. Set `MIC` to the name of the input device and use `bun run eval/record.ts Q01 Q02` with the desired case IDs and microphone, then `bun run eval/quality.ts build/Dictate.app/Contents/MacOS/Dictate --recordings`. Supply `--recordings=/absolute/path` to use a separate folder of Q-series WAV files. This mode uses local recognition only. Review the actual spoken references before interpreting script edit distance as word error rate. Unpaced inference time excludes loading and differs from release-to-paste time.
