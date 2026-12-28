# Dictate

Hold **Fn**, speak, and release to paste your words where you’re typing. Select text and press **Fn + Option** to hear it read aloud.

**[Download Dictate 0.0.1 alpha](https://github.com/mostlyhandy/Dictate/releases/download/v0.0.1-alpha/Dictate-0.0.1-arm64.zip)** · Apple Silicon · macOS 26 or later · English dictation · [Release notes](https://github.com/mostlyhandy/Dictate/releases/tag/v0.0.1-alpha)

I built Dictate for myself. I spend a lot of time talking to coding agents and working through ideas out loud. I wanted to do that in whatever app I already had open.

I use it every day, so I figured someone else might find it handy too.

Dictate is free and open source. Dictation and reading work offline after the first download. You don’t need an account.

**This is an early alpha.** Check important text before sending it and keep backups of recordings and profiles you care about.

## Get started

1. Unzip the download, quit any running copy of Dictate, and drag **Dictate.app** into Applications. Open it and look for the waveform in your menu bar. The first launch downloads the speech and reading models.
2. In **System Settings → Keyboard**, set the Globe key to **Do Nothing**.
3. In **Dictate → Settings → General**, scroll down to **Permissions**. Allow Microphone for recording and Accessibility for shortcuts, reading selections, and pasting.

Try a sentence in a blank note. Dictate pastes your words without pressing Return or clicking Send.

<img src="docs/images/hands-free.png" width="150" alt="Dictate’s hands-free recording indicator with a lock and waveform">

Double-tap **Fn** to go hands-free. The lock means you’re still recording. Tap **Fn** again to paste, or press **Esc** to cancel.

## Read text aloud

Select text and press **Fn + Option**. Tap **Fn** to pause or resume and **Esc** to stop. Try the voices and adjust the speed in **Settings → General** in 0.0.1.

<img src="docs/images/settings-0.0.1.png" width="660" alt="General settings in Dictate 0.0.1 with ChatGPT signed out, five voice previews, and a speed slider">

## What stays on your Mac

Microphone audio stays on your Mac. **ChatGPT cleanup is optional.** The switch starts on, but cleanup only works after you sign in. It sends your transcript, dictionary, applicable instructions, and available text near the cursor to OpenAI. Stay signed out to keep dictations local.

[Privacy and local data](docs/privacy.md) · [Sync your Macs](docs/devices.md) · [Record a conversation](docs/conversations.md) · [Dictation tips and advanced settings](docs/quality.md)

## Updates and feedback

The download is signed and notarized. Choose **Check for Updates…** in the menu bar. Automatic checks and installation are off by default. [See what’s changed](CHANGELOG.md) or [build from source](docs/build.md).

I work on Dictate in my spare time. Feedback is welcome, but I can’t promise support or a release schedule.

[Report a bug](https://github.com/mostlyhandy/Dictate/issues) with a made-up example. Leave out transcripts, recordings, profiles, logs, and pairing links. [Report security concerns privately](https://github.com/mostlyhandy/.github/blob/main/SECURITY.md).

[Ideas](https://github.com/orgs/mostlyhandy/discussions/categories/ideas) · [Questions](https://github.com/orgs/mostlyhandy/discussions/categories/q-a) · [Contributing](https://github.com/mostlyhandy/.github/blob/main/CONTRIBUTING.md) · [MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
