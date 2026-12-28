# Dictate alpha releases

Develop on the public main branch. Keep personal data and old private history outside the public repository. Land reviewed fixes normally. Shipping to users is a separate decision. Use Apple Silicon hardware under maintainer control. Keep GitHub Actions disabled.

## Builds

- `scripts/build-app.sh --stage` builds a local app. SwiftPM checks the Sparkle archive checksum at dependency resolution. Only official builds link and embed the updater. Existing source users can [rebuild manually](build.md) or [install the signed download](../README.md).
- `scripts/build-app.sh --personal` stages a build for an existing separately identified Developer ID installation in ~/Applications. It takes that app’s bundle ID and checks the designated code requirement. Its original Dictate data folder, preferences and Keychain services stay in use. Back up the app and profile before replacing it while quit. Never distribute this build.
- Official downloads use com.mostlyhandy.dictate. Upgrades retain that identity, Keychain services, Application Support folder and preferences. They do not import other apps’ data. App versions, sync protocol and stored data versions advance independently. Keep version 1 sync compatible across upgrades or reject unsupported data before writing anything.

## Before a release

1. Bump both version strings in [Info.plist](../scripts/Info.plist). Use 0.0.x during alpha. Build 1 belonged to early source builds. Increment the numeric build on every release. Put the new version first in [the changelog](../CHANGELOG.md) with alpha status, changes, limitations and recovery guidance. Keep README download instructions accurate.
2. Check the [maintainer guide](https://github.com/mostlyhandy/.github/blob/main/MAINTAINERS.md). Use a clean reviewed main checkout on the signing Mac, with GitHub CLI, Bun, Xcode and an unlocked login Keychain. Set DICTATE_SIGN_IDENTITY to the Developer ID Application identity and DICTATE_NOTARY_PROFILE to the existing notarytool profile name. Keep credentials outside Git.
3. Resolve the pinned package with `swift package resolve`. Sparkle’s tools live in .build/artifacts/<checkout-name>/Sparkle/bin. Provision a dedicated signing key **once** with `generate_keys --account com.mostlyhandy.dictate` on the signing Mac. Check it with the same command plus `-p`. Never replace it between releases. Only grant Keychain access to verified Sparkle tools. Keep the key in Keychain. Losing it requires manual reinstallation from a trusted download.
4. Run `bun run scripts/release.ts rehearse` to check packaging with an ephemeral signing key. This signs a local test app and tests feed and archive signatures without submitting to Apple or publishing. Never distribute these artifacts.
5. With release authorization, run `bun run scripts/release.ts prepare`. This clones public main into a new build directory, tests, packages, signs, submits to Apple for notarization, staples and verifies, and prepares a signed feed with embedded release notes. Preserve the candidate and its SHA-256. Do not reuse a build directory after a failed preparation.

## Test the exact candidate before publishing

Sparkle 2.11.1 [checks whether the app can restart](https://github.com/sparkle-project/Sparkle/blob/2.11.1/Sparkle/SPUInstallerDriver.m#L503-L535) before proceeding with installation. If Dictate is busy the attempt is canceled. Finish the recording or other work and check again. Verify this behavior with each Sparkle upgrade.

On a clean supported Mac, verify the ZIP hash, Gatekeeper acceptance, first launch, model download, permission prompts, physical shortcuts, recording, reading and quitting. Inspect bundled notices. Use synthetic profiles. Test a real update from the previous release in isolation with a signed test feed, including deferral during recording. For the first release use a lower-numbered test build. Verify automatic checks start off, manual checks work, opt-in works and damaged archives and feeds fail. Check rules, history, audio, preferences, account and paired devices after restart. Test exchange with an older peer, an offline edit and an unknown format. Record the tested commit, digest, hardware, results and recovery plan privately. Stop if any gate fails.

After those checks and explicit publication approval, run `bun run scripts/release.ts publish <tested-ZIP-SHA256>`. This verifies the prepared candidate, creates a GitHub prerelease and verifies the anonymous download before updating the signed feed on the separate updates branch. Only the app ZIP goes on the release. Confirm the prerelease page and raw feed without signing in and check an installed older copy. GitHub caching can delay availability.

## Recovery

Keep older tags and release assets. If the upload succeeded but the feed push failed, verify the public tag, downloaded digest and signed appcast against the approved candidate. Publish just that verified appcast as a fast-forward on updates after checking for any newer release. Never overwrite an existing tag or force-push a feed. Fix a bad build with a higher number. For personal recovery quit Dictate, keep a separate copy of current data, and restore the previous signed app. Only restore a data backup after checking compatibility and reconciling newer changes. Disconnect sync first if the restore must remain local.
