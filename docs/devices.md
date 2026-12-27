# Personal sync

Use one host Mac and one or more clients. Each Mac keeps a local profile. Dictate never waits for another Mac to finish a dictation. With both apps open, clients exchange changes on startup and about every 30 seconds. The host must be awake for transfers. After a network interruption the next exchange picks up offline edits.

## Pair two Macs

1. Install Tailscale in Applications and connect both Macs to the same private tailnet. Enable MagicDNS and HTTPS there. [Tailscale HTTPS](https://tailscale.com/docs/how-to/set-up-https-certificates) puts the host DNS name in public certificate transparency logs. Use a nonsensitive name. Restrict access to the host port to your devices in your tailnet policy.
2. On the Mac you usually keep open, select **Settings → Devices → Host on This Mac**. Dictate runs a loopback listener and [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve) in the foreground on HTTPS port 9417. It won't replace an existing service. Dictate does not enable Funnel, edit Tailscale policy, or require T3 Code.
3. Choose **Copy Pairing Link** and paste it into **Devices** on your other Mac. Choose **Pair and Merge Profiles**. Keep the link private. It grants one pairing for five minutes. A new link invalidates the old one. Use only a link you just created on your own Mac. Avoid clipboard managers that save sensitive contents.
4. Check **Last exchange** and review proposed changes on both Macs. Use **Revoke** on the host to deny future access. Use **Disconnect** on the client to forget its credential. **Stop Hosting** revokes all peers. Copies already received remain on each Mac.

The design follows [T3 Code's direct pairing model](https://github.com/pingdotgg/t3code/blob/main/docs/user/remote-access.md). It has a separate implementation and credentials. Normal dictation has no dependency on either network service.

## Scope and conflicts

Pairing grants read and write access to the dictionary, saved pronunciations and writing rules, style instructions, tone, wording and ordered app matching rules. These can contain names, jargon or private text. Treat a paired Mac as trusted to edit this data. New remote instruction text needs local review before it affects cleanup. History, recordings, accounts, device permissions, keyboard settings, pending suggestions and examples are excluded. An approved spelling can subsequently travel to OpenAI as part of your dictionary when you use cleanup.

Each field carries a revision counter per device. Changes to different fields merge independently. The ordered list of app rules is one field because its order determines which rule wins. Removing a term or rule retains a revision with no value, so an offline copy can't simply bring it back. A conflicting edit pauses that field for a choice in **Devices**. If the system reports an invalid or oversized profile, reduce the number or length of entries and retry. Version 1 allows 4,096 distinct dictionary entries up to 128 UTF-8 bytes each, 512 learned rules, 128 app rules, and 8 KiB of instructions per style. Keep entries on one line and avoid angle and curly brackets.

## Recovery

**Export** writes a plain JSON backup. **Import** previews instructions and asks before replacing the local profile. Only import trusted files. Restores are local edits and propagate to peers. Disconnect first to keep a restore local. A successful change from import or sync keeps a single previous profile under Devices/previous-profile.json in the app data directory. Save this file elsewhere before further changes if you need it. An interrupted write is replayed from Devices/pending.json on startup unless an independent edit conflicts. In that case, preserve all files, quit Dictate, and compare them before recovery. Do not sync the app support folder through a file sharing tool.

For automated setup with both apps closed, the signed executable supports `--device-host` with redirected output and `--device-pair` with redirected input. Pass the one-time link directly over a private pipe, start the host app, then let the client consume the link. Never put the link in arguments, logs, shell history, or chat. Reopen both apps. The UI is sufficient for normal use.
