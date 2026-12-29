# Privacy and local data

You can dictate and read aloud without an account. Dictate downloads Parakeet for speech recognition and Kokoro for reading on first launch. Both run on your Mac. For offline use after setup, stay signed out of ChatGPT and leave device sync and automatic update checks off.

## What goes to OpenAI?

ChatGPT features use your own [ChatGPT account and plan](https://developers.openai.com/siwc/token-sharing-open-source). Microphone audio stays on your Mac. Signing in enables automatic cleanup if you’ve left its switch on, which is the default.

| Action | Text included in the request |
| --- | --- |
| Automatic cleanup | The recognized text, available text near the cursor, dictionary, applicable corrections, and style instructions |
| Clean Again in History | The original transcript and applicable cleanup settings, without the old cursor context |
| Edit a selection | The selected text, your instruction, dictionary, and applicable style instructions |
| Summarize a conversation | The full selected conversation transcript, including any speaker labels, after you confirm **Send Transcript** |

Turning off automatic cleanup still lets you request edits, clean a history entry again, or summarize a conversation. **Sign out to disable all ChatGPT requests.** In 0.0.1, the account and cleanup controls are in **Settings → General**. In 0.0.2 and later, use **Settings → Cleanup**.

## Other connections

- **Device sync** starts off. [Pairing your Macs](devices.md) lets them read and change dictionary terms, saved rules, and styles over Tailscale. New custom instructions and conflicts need your review. History, recordings, accounts, and pending suggestions stay on each Mac.
- **Updates** in official downloads use Sparkle. Use **Check for Updates…** in the menu or change the automatic options in **Settings → Updates** (**General → Software** in 0.0.1). Both automatic checks and installation start off. Checks fetch a signed feed from GitHub. GitHub and its download providers see connection information including your IP address. Dictate sends no transcripts, profile, pairing details, or system report to check for updates.
- **T3 Code** features use local Accessibility and the local T3 database. Automatic reply reading and [learning from corrections](quality.md#learning-from-t3-corrections) start off. Only suggestions you approve become dictionary entries or rules. Approved changes can sync to paired Macs or be included in cleanup requests.

## What Dictate saves

Dictate stores its files in `~/Library/Application Support/Mostly Handy/Dictate`. In Finder, press **⇧⌘G** and paste that path.

- **History** saves original and revised text, the target app, timing and failure details. In **Settings → History** in 0.0.2 and later, turn off **Save dictation history** to stop saving new entries. Copy Last keeps the latest result in memory until you quit. This switch leaves cleanup, learning, existing history and conversation recordings alone.
- **Keep history** defaults to **Forever**. Choose 24 hours, 7 days or 30 days to permanently remove older dictations on this Mac. Dictate checks when you confirm, at launch and once a minute while open. Expand a row to delete one entry, or choose **Clear All…** (**Clear** in 0.0.1). Deletion resets pending suggestions. Saved rules, conversations and backups stay.
- **Cleanup failures** in older entries can include the rejected reply or words from around the cursor on disk. Since 0.0.2, Dictate hides those details and omits them from new entries. Delete the old entries to remove them from the history file.
- **Agent cleanup statistics** in source builds store totals and elapsed time in this app’s local preferences, even with History off. They contain no transcripts, cursor text, account identifiers or individual timestamps. They stay out of device sync. Use **Settings → Cleanup → Reset Statistics** to clear them. When History is on, entries can also show retries, partial cleanup and reasons for rejection.
- **Conversations** have separate audio and transcript files. Since 0.0.2, Dictate also saves edits, speaker labels, notes and bookmarks. System audio is opt-in for each recording. Speaker detection may download models from Hugging Face. Highlights and on-device summaries stay local. [Manage conversations](conversations.md).
- **Reading diagnostics** include app names, counts, timing, memory, and process events. They omit text previews and worker output.
- **Credentials and pairing secrets** use separate local Keychain entries. Exported profiles are plain JSON. Protect them like personal documents.

Dictate uses the clipboard to paste and to read selections. It tries to restore the previous contents. Clipboard managers and other apps with clipboard access may retain copies.
