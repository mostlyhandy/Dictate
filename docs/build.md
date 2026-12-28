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

Local builds share the official download’s data folder and Keychain services. Back up your data before switching builds. Use a separate macOS user for experiments with untrusted changes.

## Which settings do I have?

The source build has a search field in the sidebar. Press **⌘F**, type a setting such as “speed,” and press Return to go there.

| Setting | 0.0.1 alpha download | Current source build |
| --- | --- | --- |
| Microphone and Accessibility | General → Permissions | General |
| ChatGPT account and cleanup | General | Cleanup |
| Reading voice and speed | General → Reading | Reading |
| Learn from T3 corrections | Dictionary | Learning |
| Automatic updates | General → Software | The Updates pane shows the version. Rebuild from source to update. |

<img src="images/reading-source.png" width="720" alt="Reading settings in the source build with sidebar search, voice previews, speed, and optional reply reading">

For signing, notarization, and update verification, see the [release guide](releases.md).
