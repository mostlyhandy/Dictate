# Conversations

Open **Conversations…** from the menu bar. Finish dictation and ask everyone for permission before clicking **Record**. This captures the Mac’s microphone, including sound audible in the room. It does not capture a call’s system audio directly or identify speakers.

The recording indicator and elapsed time appear in the window. Fn dictation pauses while recording. Choose **Stop and Transcribe** in the window or **Stop Recording Conversation** in the menu. Closing the window also ends recording. The local English speech model processes one segment at a time after recording stops. A segment can span up to roughly 24 seconds. Review the timestamps and text before sharing.

**Summarize…** offers a separate confirmation. **Send Transcript** sends the full selected text to ChatGPT using the signed-in account. Microphone audio stays local. The request can time out after 15 seconds without data or 30 seconds overall. Cancelling stops the wait but cannot recall a transcript already sent. If the request fails, the local transcript remains available. This action does not run during recording, on stop or when an item is reopened.

**Export Text…** saves a plain text file containing the transcript and any summary. **Show Audio** reveals the recording in Finder. Dictate stores each conversation in the user’s Application Support folder under `Mostly Handy/Dictate/Conversations`. The audio (`.caf`, about 115 MB per hour), transcript (`.txt`) and optional summary (`.summary.txt`) share an identifier. The folder is separate from dictation history. Clearing dictation history does not clear conversations. Use Finder to manage the files.

If you quit before transcription completes, reopen Conversations, select the recording and choose **Transcribe on This Mac**. The timer shows recorded audio time. After three consecutive one-second checks with no progress, Dictate stops and reports an interruption. An interruption during capture can leave incomplete audio. Check it in Finder before trying to transcribe it. Quitting never restarts a recording automatically.

## Development checks

Run `swift test --filter ConversationTests` for generated audio, interrupted processing, bounded segments, silence, note recovery and an offline summary fixture. Run `swift test` for the full suite. Live microphone capture and ChatGPT service behavior require separate checks with consent.
