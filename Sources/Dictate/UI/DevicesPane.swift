import AppKit
import DictateCore
import SwiftUI
import UniformTypeIdentifiers

struct DevicesPane: View {
    let devices: DeviceSync
    private var link = SwiftUI.State(initialValue: "")
    private var notice = SwiftUI.State<String?>(initialValue: nil)
    private var preview = SwiftUI.State<String?>(initialValue: nil)
    private var disconnect = SwiftUI.State(initialValue: false)

    init(devices: DeviceSync) { self.devices = devices }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: devices.hosting ? "desktopcomputer" : "laptopcomputer")
                        .font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
                    SettingsDescription(title: "Personal Sync", detail: devices.status)
                }
                .id(SettingsMatch.Target.sync)
                if let last = devices.lastSync {
                    LabeledContent("Last exchange") { Text(last, style: .relative) }
                }
                if let problem = devices.problem { Text(problem).foregroundStyle(.red) }
                if let message = notice.wrappedValue { Text(message).foregroundStyle(.secondary) }
            } footer: {
                Text("Pair only your own Macs. They share dictionary terms, saved corrections and styles. New custom instructions need your approval. Recordings, history, pending suggestions and accounts stay on this Mac.")
            }
            if let issue = devices.review {
                Section("Review Change") {
                    Text(verbatim: issue).textSelection(.enabled)
                    HStack {
                        Button("Keep This Mac") { devices.resolve(useIncoming: false) }
                        Button("Use Other Mac") { devices.resolve(useIncoming: true) }
                    }
                }
            }
            if devices.hosting {
                Section {
                    LabeledContent("Pair another Mac") {
                        Button("Copy Pairing Link", action: copyLink).disabled(!devices.available)
                    }
                    ForEach(devices.paired.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                        HStack {
                            Text(devices.paired[id] ?? "Mac")
                            Spacer()
                            Button("Revoke", role: .destructive) { devices.revoke(id) }
                        }
                    }
                } header: { Text("Paired Devices") } footer: {
                    Text("Paste the link into Dictate on the other Mac within five minutes. Anyone on your tailnet with this link could pair once. Creating a link expires the previous one.")
                }
            } else if devices.connectedHost == nil {
                Section {
                    LabeledContent("Choose a Mac you usually keep open.") {
                        Button("Host on This Mac") { Task { await devices.enableHost() } }
                    }
                } header: { Text("Set Up a Host") } footer: {
                    Text("Requires Tailscale with MagicDNS and HTTPS. While open, Dictate uses Tailscale Serve on port 9417. The certificate publishes this Mac’s DNS name in public certificate logs. Access stays on your tailnet.")
                }
                Section("Join an Existing Host") {
                    HStack(spacing: 12) {
                        SecureField("Pairing link", text: link.projectedValue, prompt: Text("Paste pairing link"))
                            .textFieldStyle(.roundedBorder).labelsHidden()
                        Button("Pair and Merge Profiles") {
                            let value = link.wrappedValue
                            link.wrappedValue = ""
                            Task {
                                do { try await devices.pair(value) }
                                catch { devices.report(error) }
                            }
                        }.disabled(link.wrappedValue.isEmpty || devices.busy)
                    }
                }
            }
            if devices.hosting || devices.connectedHost != nil {
                Section {
                    if !devices.available {
                        Button(devices.hosting ? "Retry Hosting" : "Sync Now") { Task { await devices.sync() } }
                            .disabled(devices.busy || devices.review != nil)
                    }
                    Button(devices.hosting ? "Stop Hosting…" : "Disconnect…", role: .destructive) {
                        disconnect.wrappedValue = true
                    }
                } footer: {
                    Text("Both apps must be open to sync. Offline edits stay on this Mac until the next exchange.")
                }
            }
            Section("Profile Backup") {
                HStack(spacing: 8) {
                    SettingsDescription(title: "Dictionary, rules and styles", detail: "Exports are plain JSON. Keep them private.")
                    Spacer()
                    Button("Export…", action: exportProfile)
                    Button("Import…", action: selectProfile)
                }
                .id(SettingsMatch.Target.backup)
                if let summary = preview.wrappedValue {
                    Text(verbatim: summary).textSelection(.enabled)
                    Text("Replace your dictionary, learned rules and styles? Changes will sync to paired Macs. A recovery copy stays on this Mac.")
                    HStack {
                        Button("Cancel") { finishImport(false) }
                        Button("Replace Profile", role: .destructive) { finishImport(true) }
                    }
                }
            }
        }
        .confirmationDialog(devices.hosting ? "Revoke all devices and stop hosting?" : "Disconnect from this host?",
                            isPresented: disconnect.projectedValue) {
            Button("Disconnect", role: .destructive) { devices.disconnect(); notice.wrappedValue = nil }
        } message: { Text("Each Mac keeps its profile. You’ll need a new link to reconnect.") }
    }

    private func copyLink() {
        do {
            let value = try devices.invite()
            let board = NSPasteboard.general
            board.clearContents()
            board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
            board.setString(value, forType: .string)
            let count = board.changeCount
            notice.wrappedValue = "Link copied. It expires in five minutes."
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(300))
                if board.changeCount == count { board.clearContents() }
                notice.wrappedValue = nil
            }
        } catch { devices.report(error) }
    }

    private func exportProfile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Dictate Profile.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try devices.exportProfile(to: url); notice.wrappedValue = "Profile exported." }
        catch { notice.wrappedValue = error.localizedDescription }
    }

    private func selectProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        preview.wrappedValue = nil
        do { preview.wrappedValue = try devices.previewImport(url) }
        catch { notice.wrappedValue = error.localizedDescription }
    }

    private func finishImport(_ confirmed: Bool) {
        preview.wrappedValue = nil
        do { try devices.finishImport(confirmed: confirmed) }
        catch { notice.wrappedValue = error.localizedDescription }
    }
}
