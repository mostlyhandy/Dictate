# Dictation tips and advanced settings

## Fix a name or recover the original words

- **A name keeps coming out wrong.** Add the spelling you want in **Settings → Dictionary** and press Return. This gives ChatGPT a hint during cleanup. It doesn’t retrain the speech model. New installs start with a neutral dictionary. Upgrades keep your entries.
- **Cleanup changed what you meant.** Finish dictating, open **Settings → History**, and expand the entry to compare the original transcript with the result. In 0.0.1, hover over the row and use **Copy Raw Transcript**. In 0.0.2 and later, choose **Copy Original**.
- **You want to try cleanup again.** With ChatGPT signed in, **Clean Again and Copy** sends the original words to OpenAI without the old cursor context. A full cleanup replaces the revised text in History and copies it. A partial cleanup is copied and leaves the previous entry unchanged. The original transcript stays available.

See [privacy and local data](privacy.md) for what each request includes.

## Choose how much cleanup can change

In **Settings → Styles**, choose the wording, tone, and instructions for each kind of writing. **Clean** stays close to your words, **Tighten** trims extra words in place, and **Restructure** can change the order. App rules match the app name or a supported browser’s page title. The first matching rule wins. Unmatched apps use the **Agent** style.

### Dictating instructions to coding agents

Dictate uses nearby words to recognize app names, including photo editors and browsers. It treats explicit “Full Send” and “Full Stop” as instructions. If you see a wording notice, check whether the recognizer heard something ambiguous such as “we’ll send”. Dictate never presses Return for you.

Agent cleanup checks instructions in context after removing cursor echoes. It looks for changes to paths, flags, commands, identifiers, quoted text, units, quantities and approvals. Clean, As Said compares the order of words while allowing formatting, contractions, spelling hints and common restarts. A condition moved to another action or a question turned into a command can cause a rejection. Other Agent styles allow more rewording but still check protected details and instructions.

For standalone Agent dictations in Clean, As Said, an independently checked edit can survive even when a different sentence fails. Dictate keeps the original wording where the check failed, checks the combined result and marks partial cleanups in History. When it cannot safely match the parts it keeps the whole original or, if the first pass finished in under 1.5 seconds and half the time budget remains, asks ChatGPT once for a minimal revision. A retry uses the original deadline, can use more plan capacity and must pass the same checks. Ambiguous approval language skips the retry.

If cleanup still fails, Dictate keeps the original transcript with its usual filler removal. History shows the reason. These checks are heuristics. They cannot detect every change in meaning or recover a phrase the recognizer never heard. Review consequential requests before sending.

## Learning from T3 corrections

In **T3 Code**, press **Fn + Option** with no text selected to hear the latest reply. For automatic reading after you dictate a message, enable **Read T3 Replies Aloud** in the Dictate menu. This follows the sent message through the local T3 database. Automatic reading and learning are separate and both start off.

To enable **Learn from T3 corrections**, open **Settings → Dictionary** in the 0.0.1 download or **Settings → Learning** in 0.0.2 and later. After dictating into T3 using Agent style, edit the draft and press Return to send. Dictate looks for a matching passage in your latest visible message through local Accessibility. This works independently of where the T3 thread runs. Sending by mouse, a slow render, switching windows or rewriting several parts of a message can prevent a match.

The same edit in two distinct messages during a session can produce a suggestion. A badge appears beside **Dictionary** in 0.0.1 or **Learning** in 0.0.2 and later. Review the scope before choosing **Remember**.

- **Add** saves a spelling as a dictionary word for cleanup. A spelling correction can qualify even if cleanup introduced the error.
- **Remember** on a pronunciation stores a short recognition error and its corrected name. The error must also appear in the raw transcript. For example, changing “Luminor” to “Luminar” in two photography requests can teach that correction for photography. Rules can also cover development, browser terms or all Agent dictations. A matched rule takes priority over conflicting dictionary hints for that request without editing the dictionary. Corrections apply at word boundaries. Dictate keeps the original transcript and does not retrain the speech model.
- **Remember** on a writing preference guides Agent cleanup in Clean, As Said. Dictate looks for contractions, simpler wording, replacing em dashes with commas, dropping a single sentence's final period and restoring familiar spoken phrases such as “I think”, “maybe” and “if possible”. A phrase preference protects words you spoke and never asks for them to be added. Custom rewrites, Messages, Email and selection edits keep their own instructions.

Dictate considers up to twelve recent pastes from the last thirty minutes. Name suggestions require at least seven words and a capitalized correction. Writing suggestions require at least five words. Sent messages and pending examples stay in memory. **Dismiss** hides a suggestion for the session. Turning learning off, clearing History or quitting discards the pending evidence. Existing dictation History is separate.

Approved rules live in `personalization.json` on this Mac. They stay active until you choose **Remove** under Saved Agent Rules. With optional [device sync](devices.md), saved rules and terms also apply on your paired Macs. Cleanup requests include applicable corrected words, your dictionary and approved writing instructions. Pending evidence is never sent for learning.

## Timing

In 0.0.2 and later, expand an entry in History to see how long it took to dispatch the paste after you released Fn. This includes checking the destination, speech recognition still in progress and any cleanup. The receiving app may take longer to show the result. Older entries and clipboard-only results have no paste time.

A simple, punctuated Agent sentence of up to 18 words can skip the network request. Suspected dictionary errors, learned changes, custom rewrites and text in the middle of a sentence can still require cleanup.

The first launch needs a model download. In 0.0.3 and later, Dictate can start with the same local speech model on the CPU while it prepares to use the Neural Engine after an update. If you finish speaking before the model is ready, the recording indicator shows that speech recognition is still starting. Your words are processed when it’s ready.

After a long idle period, waking the Mac or starting dictation queues a local silent prediction to warm the recognizer. During recording, recognition continues at pauses. Only after release, standalone Agent requests of at least 120 words can run in two parallel passages, or three from 650 words. Splits require sentence boundaries outside protected text. A missing passage uses the original words. The combined text must pass validation before any edits are used. Existing field text, custom rewrites, selected-text edits, messages and email retain a single cleanup. Parallel requests can consume more plan usage.

In source builds, **Settings → Cleanup → Agent cleanup statistics** shows the average time spent on Agent cleanup, the number of extra passes after rejection, full recoveries after retry, partial cleanups and uses of the original. It counts automatic requests and Clean Again attempts. Skips, disabled cleanup and signed-out dictations are excluded. Expand the reasons to see individual rejected replies and request errors. One dictation can have several. Reset Statistics clears the totals without changing History.

## Repeatable checks

- Run `swift test --no-parallel` for deterministic guard, timing, ordering and recovery cases. See [Agent cleanup regression checks](agent-cleanup-evaluation.md) for the paired revisions and passage failures. Include a new pair when fixing a regression.
- Run `scripts/build-app.sh --stage` for a signed candidate without installing it.
- Run `bun run eval/quality.ts build/Dictate.app/Contents/MacOS/Dictate --live` to exercise the signed-in cleaner. It sends synthetic prompts with the active dictionary and style. Compare missing instructions, wording differences, fallbacks and latency across builds. This forces cleanup even for short phrases. The [long case](../eval/long-quality.txt) checks the last instruction after a split.
- To measure recognition separately, install Bun and FFmpeg. Set `MIC` to the name of the input device and use `bun run eval/record.ts Q01 Q02` with the desired case IDs and microphone, then `bun run eval/quality.ts build/Dictate.app/Contents/MacOS/Dictate --recordings`. Supply `--recordings=/absolute/path` to use a separate folder of Q-series WAV files. This mode uses local recognition only. Review the actual spoken references before interpreting script edit distance as word error rate. Unpaced inference time excludes loading and differs from release-to-paste time.

## Recovering interrupted recordings in source builds

If the microphone stops sending samples or the input stays inaudible for three seconds, a warning appears while you’re recording. If recognition fails or returns no words, Dictate tries the available audio once more on this Mac. It does not save a new audio file.

If Dictate detects a missed Fn release or at least three seconds of missing audio, use **Copy Last Dictation** in the menu. The available transcript stays local and may be incomplete. Dictate skips automatic cleanup and paste, and marks the interruption in History when saving is enabled. If another shortcut interrupts a long hold, the recovered text is available in memory only. Escape and brief shortcuts still cancel.

In the default Agent style, Dictate can remove common adjacent stutters locally, such as “I I need the the file.” It keeps the original transcript in History when enabled. A short, otherwise clean sentence may be ready without a network request.
