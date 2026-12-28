# Conversations

Open **Conversations…** from the menu bar. Ask everyone before recording or sharing a transcript.

**Using the 0.0.1 alpha download?** Choose Record to capture the microphone, then Stop and Transcribe. Use Show Audio to find the recording in Finder and Export Text to save a copy. Summarize asks before sending the transcript to ChatGPT. The editor, imports, speaker labels and additional recording options below are in 0.0.2 and later.

## Record or import

Choose **Record…**, pick a microphone and start recording. **Include system audio** starts off for every recording. Turning it on records audio from other apps, including calls and notifications. macOS may ask for Screen & System Audio Recording permission. Dictate requests only audio outputs from ScreenCaptureKit and saves a single mixed audio track. Headphones help avoid echo.

In 0.0.3 and later, choose **Allow System Audio…** if it appears. Enable Dictate under **System Settings → Privacy & Security → Screen & System Audio Recording**. Granting access never starts a recording. To continue with just your microphone, turn off **Include system audio**.

If Dictate is missing from that list or **Start Recording** stays dimmed, finish any other permission prompts. Click **Cancel**, choose **Quit Dictate** from the menu bar and reopen the app. Return to **Record…**, select **Include system audio** and choose **Allow System Audio…** if it appears.

In 0.0.2, the first attempt can stop while macOS asks for permission. Quit and reopen Dictate after granting access, then start a new recording. Check that the timer advances.

Watch the level and timer. Pause omits audio until you resume. A bookmark marks the current position. The live draft shows recent speech and can skip or split words. **Stop** runs a fresh local English transcription of the saved recording. Closing the window or choosing **Stop Recording Conversation** in the menu also stops recording. Fn dictation and reading pause during capture.

**Import…** copies the audio from a local audio or video file supported by macOS. The original stays in place. You can browse and edit other conversations during processing. If transcription is interrupted, select the recording and choose **Transcribe on This Mac**. If one source falls too far behind to mix, Dictate stops and keeps the audio recorded so far. Check the audio after an interruption. Dictate never restarts recording on its own.

## Review and correct

Search the library by title, speaker or spoken words. Star conversations to find them quickly. Use the **…** menu to rename a recording or find its audio in Finder.

Select a passage to hear it. Drag across the waveform, skip ten seconds, change the playback speed or jump to a bookmark. The transcript follows playback. Use the search field beside Transcript to narrow the text. The review button filters for uncertain words when the recognizer supplies timing and confidence estimates. Timestamps are approximate, especially in older recordings.

**… → Detect Speakers** runs locally and may download additional FluidAudio models from Hugging Face on first use. It assigns numbered labels to passages by speech overlap. It doesn’t recognize identities across recordings. Check short exchanges and overlapping speech carefully. Detection can replace names you assigned.

Use the pencil beside a passage to edit the text or assign a speaker. Apply the change to every passage with the same name to rename a speaker. Choose an existing name to merge labels. Use **… → Revision History** to undo a change and the edits that followed it. The original transcript stays on disk.

## Notes and export

- **Local Highlights** selects quotes using keywords. The categories are suggestions.
- **Summarize on Mac** appears when the on-device Apple language model is available. Long transcripts are summarized in sections.
- **Summarize with ChatGPT…** asks before sending the full current transcript, including speaker labels, through your signed-in account. Audio stays on the Mac. Cancelling cannot recall a request already sent. There’s no automatic fallback to ChatGPT.

New notes replace the current set. Select a point to hear the cited passage. Models can make mistakes, including citing the wrong passage. Regenerate notes after editing. Exports omit outdated notes. Export text or Markdown for reading, JSON for structured data, or SRT or WebVTT for captions.

## Storage

The public build uses `~/Library/Application Support/Mostly Handy/Dictate/Conversations`. Each recording has a local audio copy (`.caf`, about 115 MB per hour), its original transcript (`.txt` once transcribed), and a `.conversation.json` file for the current transcript, revisions, notes and bookmarks. Older summaries use `.summary.txt`. Keep these files together. Back up the whole folder before moving files or switching versions.

Clearing dictation history leaves conversations alone. **… → Move to Trash** moves that conversation’s files together into a folder in your Mac’s Trash. To restore, quit Dictate and put the files inside that folder back in Conversations. Imported originals and exported copies are separate. Recordings and edits stay out of device sync.

## Development checks

Run `swift test --no-parallel` for generated audio, imports, interruption recovery, editing, exports and offline summary fixtures. Verify actual recording and ChatGPT behavior separately with consent.
