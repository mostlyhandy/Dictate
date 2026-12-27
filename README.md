# Dictate

Hold **Fn**, speak, and release to paste into the focused app. Double-tap Fn to keep recording hands-free and press Escape to cancel. Dictate never sends your message. Press **Fn + Option** to read selected text aloud.

I built Dictate because I wanted a dictation tool that fit how I work. I use it every day and share the source in case it makes someone else’s life easier. I maintain it in my spare time. Feedback and contributions are welcome, but I can’t promise support or a release schedule.

## Install Dictate for Mac

**[Download Dictate 0.0.1 alpha](https://github.com/mostlyhandy/Dictate/releases/download/v0.0.1-alpha/Dictate-0.0.1-arm64.zip)** · Apple Silicon · macOS 26 or later · [Release notes](https://github.com/mostlyhandy/Dictate/releases/tag/v0.0.1-alpha)

This is **early alpha software**. Verify important text before sending it. Keep independent backups of important recordings and profiles.

1. Unzip the download. Quit any running copy of Dictate, drag **Dictate.app** into Applications and open it. The app lives in the menu bar.
2. Allow time for the first launch to download speech and reading models. In macOS Keyboard settings, set the Globe key to **Do Nothing**.
3. Open **Dictate → Settings → General**. Grant Microphone for recording and Accessibility for global shortcuts, text access and paste. Try a short sentence in a blank document.

The download is signed and notarized. For future releases, use **Check for Updates…** in the menu or turn on automatic checks in Settings. See the [changelog](CHANGELOG.md) for version history.

## Build on your Mac

Building from source requires Swift 6.2 or later. Install Xcode or Apple’s Command Line Tools with the macOS SDK. From a trusted checkout, run

```sh
swift test --no-parallel
scripts/build-app.sh --stage
open build/Dictate.app
```

Follow steps 2 and 3 above to finish setup.

The build script signs locally with an ad hoc signature unless you set `DICTATE_SIGN_IDENTITY` to your Developer ID Application identity. Rebuilding can require renewing macOS permissions. Local builds omit the updater. Rebuild from trusted source to upgrade. Use a separate macOS user for experiments with untrusted changes.

## Choose what leaves your Mac

Speech recognition and reading run locally with Parakeet and Kokoro. After the models download, you can dictate and read offline. No Mostly Handy account is required. Leave ChatGPT signed out and device sync off for local use.

- **Updates in official downloads** use Sparkle. Check manually in the menu or enable automatic checks and installation in Settings → General. Both start off. Checks fetch a signed feed from GitHub. GitHub and its download providers see ordinary connection information including your IP address. Dictate sends no transcripts, profile, pairing details or system report to check for updates. The [release guide](docs/releases.md) explains verification and recovery.
- **Optional cleanup** uses your own [ChatGPT account and plan](https://developers.openai.com/siwc/token-sharing-open-source). Dictate sends recognized text, applicable instructions, your dictionary and available nearby cursor text to OpenAI. A failed cleanup keeps the recognized words with local filler removal. Review important dictations.
- **Selection edits**, **Clean Again** and [conversation summaries](docs/conversations.md) are separate online actions. Turning off automatic cleanup leaves those actions available when signed in. Editing sends selected text and an instruction. Summarizing sends the chosen conversation transcript after confirmation. Microphone audio stays local.
- **Optional T3 Code integration** can read the latest reply using local Accessibility or follow a sent message through the local T3 database. [Learning](docs/quality.md) compares Agent pastes with the visible message you send after Return. Automatic reply reading and learning start off. Only approved suggestions become rules or terms.
- **Optional [device sync](docs/devices.md)** shares your approved profile between paired Macs over Tailscale. It starts off. Pair only your own devices. A client can change dictionary entries and styles. You review incoming instruction text and conflicts.

## Local data

Dictate uses `~/Library/Application Support/Mostly Handy/Dictate`. History includes raw and revised text, the target app and failure details. **Clear History** clears dictations, leaving conversation recordings, profiles, diagnostics and backups intact. Manage recorded audio and transcripts in Finder. Reading diagnostics include the app name, counts, timing, memory and process events. They omit text previews and worker output.

Dictate uses the clipboard to paste and to read selections. It tries to restore the previous contents. Clipboard managers and other apps with clipboard access may retain copies. ChatGPT credentials and pairing secrets use separate local Keychain entries. Exported profiles are plain JSON. Protect them like personal documents.

## Contributing and reporting problems

Read the [contributing guide](https://github.com/mostlyhandy/.github/blob/main/CONTRIBUTING.md). Use [Ideas](https://github.com/orgs/mostlyhandy/discussions/categories/ideas) for suggestions and [Q&A](https://github.com/orgs/mostlyhandy/discussions/categories/q-a) for questions. Use a made-up example for bug reports. Keep recordings, transcripts, profiles, diagnostic logs and pairing links out of public reports. [Report security concerns privately](https://github.com/mostlyhandy/.github/blob/main/SECURITY.md).

Dictate is [MIT licensed](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md) for dependencies and model credits.
