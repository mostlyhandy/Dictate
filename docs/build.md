# Build Dictate on your Mac

If you just want to use Dictate, [download the signed alpha](../README.md). The code on `main` can include changes that haven’t shipped yet.

You’ll need an Apple Silicon Mac running macOS 26 or later, Swift 6.2 or later, and the macOS SDK from Xcode or Apple’s Command Line Tools. Quit any running copy of Dictate, then run these commands from a trusted checkout.

```sh
swift test --no-parallel
scripts/build-app.sh --stage
open build/Dictate.app
```

Follow the [setup instructions](../README.md#get-started) for the Globe key and permissions.

The script stages the app in `build/` and signs it locally with an ad hoc signature unless you set `DICTATE_SIGN_IDENTITY` to your Developer ID Application identity. macOS may ask you to grant permissions again after a rebuild.

The default local build shares the official download’s data folder and Keychain services. Back up your data before switching builds.

## Test a feature in Dictate Preview

From a trusted checkout, run `scripts/build-app.sh --preview`. Copy `build/Dictate Preview.app` to your Applications folder alongside Dictate. Preview has a purple icon and a flask in the menu bar. **Settings → Preview** shows the build revision. Rebuild to update it.

Preview uses separate settings, history, recordings, Keychain entries and a local profile. It shares downloaded speech models. It has no device sync or automatic updater. It runs as your macOS user, so use a disposable Mac for untrusted code.

1. Open Preview. Give it Microphone and Accessibility access separately if you want to dictate. ChatGPT sign-in is optional and separate.
2. Only one app takes new Fn shortcuts. When both are open, regular Dictate takes priority. In 0.0.3, finish your work and choose **Quit Dictate** from the waveform menu. Preview takes over automatically. Quitting the Mac that hosts sync pauses exchanges until Dictate reopens.
3. To go back, choose **Switch to Dictate** from the flask menu. Builds with the switch command can open a companion signed by the same Developer ID team in your user or system Applications folder. For an ad hoc build, quit the active app and open the other from Finder.

### Copy selected changes

With regular Dictate closed, open **Settings → Preview**. Choose **Review…** beside **Import from Dictate** to copy dictionary terms, saved rules and styles. Check replacements and custom instructions before importing. Choose **Review…** beside **Send to Dictate** to add selected terms and saved rules back. Conflicting rules, styles, deletions and pending suggestions never go back. Additions can sync to paired Macs and be used for ChatGPT cleanup. Each app keeps its latest recovery copy under `Devices/previous-profile.json` in its own data folder.

For a one-time copy of the whole approved profile, run `"build/Dictate Preview.app/Contents/MacOS/Dictate" --seed-preview` before first launch. This refuses to replace an existing Preview profile. The two folders are `~/Library/Application Support/Mostly Handy/Dictate` and `~/Library/Application Support/Mostly Handy/Dictate Preview`.

## Which settings do I have?

In 0.0.2 and later, look for a search field in the sidebar. Press **⌘F**, type a setting such as “speed,” and press Return to go there.

| Setting | 0.0.1 alpha | 0.0.2 and later |
| --- | --- | --- |
| Microphone and Accessibility | General → Permissions | General |
| ChatGPT account and cleanup | General | Cleanup |
| Reading voice and speed | General → Reading | Reading |
| Learn from T3 corrections | Dictionary | Learning |
| Automatic updates | General → Software | Updates in the download. Rebuild from source to update a local build. |

<img src="images/reading-source.png" width="720" alt="Reading settings in the source build with sidebar search, voice previews, speed, and optional reply reading">

For signing, notarization, and update verification, see the [release guide](releases.md).
