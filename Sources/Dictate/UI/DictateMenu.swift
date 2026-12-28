import AppKit
import DictateCore
import SwiftUI

struct MenuBarLabel: View {
    let model: DictationModel
    var body: some View {
        if model.conversations?.isRecording == true {
            Image(systemName: "record.circle.fill").accessibilityLabel("Recording conversation")
        } else {
            label
        }
    }
    @ViewBuilder private var label: some View {
        switch model.state {
        case .recording: Image(systemName: "waveform.circle.fill")
        case .transcribing, .cleaning: Image(systemName: "ellipsis.circle")
        case .failed: Image(systemName: "exclamationmark.circle")
        case .idle, .copied, .notice:
            Image(systemName: Installation.current.isPreview ? "flask.fill" : "waveform")
                .accessibilityLabel(Installation.current.name)
        }
    }
}

struct OpenSettingsButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…") {
            openWindow(id: "settings")
            NSApp.activate()
        }.keyboardShortcut(",")
    }
}

struct DictateMenu: View {
    @Bindable var model: DictationModel
    let navigation: SettingsNavigation
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if Installation.current.isPreview {
            Text(model.waitingForDictate ? "Preview paused · Dictate has Fn" : "Dictate Preview")
            Button("Preview Profile…") {
                navigation.query = ""
                navigation.pane = .preview
                openWindow(id: "settings")
                NSApp.activate()
            }
            Divider()
        }
        if let conversations = model.conversations, conversations.isRecording {
            Button("Stop Recording Conversation") { conversations.stop() }
            Divider()
        }
        if model.reader.isActive {
            Button("Stop Reading") { model.reader.stop() }
            Divider()
        }
        if model.permissions.microphone != .granted {
            Button("Allow Microphone…") { model.requestMicrophone() }
        }
        if !model.permissions.accessibility {
            Button("Allow Accessibility…") { model.requestAccessibility() }
        }
        if model.fnHasSystemAction {
            Button("Set 🌐 Key to Do Nothing…") { model.openKeyboardSettings() }
        }
        if needsChatGPT {
            Button("Sign In to ChatGPT for Cleanup…") { model.signInWithChatGPT() }
        }
        if !model.permissions.ready || model.fnHasSystemAction || needsChatGPT { Divider() }

        if !model.isReady, case .idle = model.state { Text("Loading speech model…") }
        if case .failed(let message) = model.state { Text(message) }
        if case .copied(let message) = model.state { Text(message) }
        if case .notice(let message) = model.state { Text(message) }

        if model.conversations?.isRecording != true && !model.waitingForDictate {
            Text("Hold fn to dictate, double-tap to go hands-free")
            Text("Hold fn + shift to edit selected text")
            Text("Press fn + option to read the selection")
            Divider()
            if !model.reader.isActive {
                Button("Read Selection") { model.readAloud() }
            }
            Picker("Voice", selection: $model.settings.readVoice) {
                ForEach(ReadVoice.allCases) { voice in Text(voice.name).tag(voice) }
            }
            Toggle("Read T3 Replies Aloud", isOn: $model.settings.readT3Replies)
        }
        Divider()
        Button("Conversations…") {
            openWindow(id: "conversations")
            NSApp.activate()
        }
        .disabled(model.conversations == nil)
        Menu("Edit Selection") {
            ForEach(EditPreset.allCases) { preset in
                Button(preset.rawValue) { model.editSelection(preset) }
            }
        }
        Button("Copy Last Dictation") { model.copyLast() }
            .disabled(model.lastResult == nil)
        if model.history.count > 1 {
            Menu("Recent") {
                ForEach(model.history.prefix(8)) { entry in
                    Button(preview(entry.text)) { copy(entry.text) }
                }
            }
        }
        Divider()
        if !model.proposedRules.isEmpty || !model.suggestions.isEmpty {
            Button("Review Learning Suggestions…") {
                navigation.query = ""
                navigation.pane = .learning
                openWindow(id: "settings")
                NSApp.activate()
            }
        }
        Button(Installation.current.isPreview ? "About Dictate Preview" : "About Dictate Alpha") {
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(options: [.applicationName: Installation.current.isPreview ? "Dictate Preview" : "Dictate Alpha"])
        }
        #if OfficialUpdates
        CheckForUpdates()
        #endif
        OpenSettingsButton()
        SwitchApp(model: model)
        Button("Quit \(Installation.current.name)") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    /// Without a ChatGPT sign-in, cleanup can't run and raw transcripts get pasted.
    private var needsChatGPT: Bool {
        guard model.settings.cleanupEnabled else { return false }
        switch model.chatGPTSignInStatus {
        case .signedIn, .signingIn: return false
        case .signedOut, .planUsageDisabled, .failed: return true
        }
    }

    private func preview(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > 48 ? String(line.prefix(47)) + "…" : line
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
