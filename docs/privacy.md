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

Turning off automatic cleanup still lets you request edits, clean a history entry again, or summarize a conversation. **Sign out to disable all ChatGPT requests.** In 0.0.1, the account and cleanup controls are in **Settings → General**. In the source build, use **Settings → Cleanup**.

## Other connections

- **Device sync** starts off. [Pairing your Macs](devices.md) lets them read and change dictionary terms, saved rules, and styles over Tailscale. New custom instructions and conflicts need your review. History, recordings, accounts, and pending suggestions stay on each Mac.
- **Updates** in official downloads use Sparkle. Use **Check for Updates…** in the menu or change the automatic options in **Settings → General → Software** in 0.0.1. Both automatic checks and installation start off. Checks fetch a signed feed from GitHub. GitHub and its download providers see connection information including your IP address. Dictate sends no transcripts, profile, pairing details, or system report to check for updates.
- **T3 Code** features use local Accessibility and the local T3 database. Automatic reply reading and [learning from corrections](quality.md#learning-from-t3-corrections) start off. Only suggestions you approve become dictionary entries or rules. Approved changes can sync to paired Macs or be included in cleanup requests.

## What Dictate saves

Dictate stores its files in `~/Library/Application Support/Mostly Handy/Dictate`. In Finder, press **⇧⌘G** and paste that path.

- **History** includes original and revised text, the target app, and failure details. Finish dictating before using History. In **Settings → History**, choose **Clear** in 0.0.1 or **Clear All…** in the source build, then confirm **Clear History**. This clears dictations and pending suggestions. It leaves conversation recordings, profiles, diagnostics, and backups intact.
- **Conversations** have separate audio and transcript files. The source build also saves edits, speaker labels, notes and bookmarks. System audio is opt-in for each recording. Speaker detection may download models from Hugging Face. Highlights and on-device summaries stay local. [Manage conversations](conversations.md).
- **Reading diagnostics** include app names, counts, timing, memory, and process events. They omit text previews and worker output.
- **Credentials and pairing secrets** use separate local Keychain entries. Exported profiles are plain JSON. Protect them like personal documents.

Dictate uses the clipboard to paste and to read selections. It tries to restore the previous contents. Clipboard managers and other apps with clipboard access may retain copies.
