import AppKit
import DictateCore
import SwiftUI

enum SettingsPane: String, Identifiable {
    case general = "General", cleanup = "Cleanup", reading = "Reading"
    case styles = "Styles", dictionary = "Dictionary", learning = "Learning"
    case history = "History", devices = "Devices", updates = "Updates", preview = "Preview"

    var id: Self { self }
    var icon: (symbol: String, color: Color) {
        switch self {
        case .general: ("gearshape.fill", .gray)
        case .cleanup: ("wand.and.stars", .indigo)
        case .reading: ("speaker.wave.2.fill", .blue)
        case .styles: ("textformat", .purple)
        case .dictionary: ("book.closed.fill", .orange)
        case .learning: ("lightbulb.fill", .teal)
        case .history: ("clock.arrow.circlepath", .blue)
        case .devices: ("laptopcomputer", .green)
        case .updates: ("arrow.down.circle.fill", .gray)
        case .preview: ("flask.fill", .purple)
        }
    }
}

// The menu can take you straight to pending suggestions, even with Settings open.
@Observable @MainActor
final class SettingsNavigation {
    var pane = SettingsPane.general
    var query = ""
    var newTerm = ""
}

struct DictateSettingsView: View {
    let model: DictationModel
    @Bindable var navigation: SettingsNavigation
    @FocusState private var searching: Bool
    private var jump = SwiftUI.State(initialValue: SettingsMatch.Target?.none)

    init(model: DictationModel, navigation: SettingsNavigation) {
        self.model = model
        self.navigation = navigation
    }

    var body: some View {
        let results = SettingsMatch.results(for: navigation.query)
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: $navigation.pane) {
                if navigation.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    destinations([.general, .cleanup, .reading])
                    Section("Personalization") { destinations([.styles, .dictionary, .learning]) }
                    Section("Manage") {
                        destinations(Installation.current.isPreview ? [.history, .preview] : [.history, .devices, .updates])
                    }
                } else if results.isEmpty {
                    Text("No matching settings").foregroundStyle(.secondary)
                } else {
                    ForEach(results) { result in
                        Button { open(result) } label: {
                            HStack(spacing: 9) {
                                icon(result.pane)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(result.title).lineLimit(2)
                                    if result.title != result.pane.rawValue {
                                        Text(result.pane.rawValue).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            .listStyle(.sidebar)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(200)
            .searchable(text: $navigation.query, placement: .sidebar, prompt: "Search settings")
            .searchFocused($searching)
            .background {
                Button("Search Settings") { searching = true }
                    .keyboardShortcut("f").hidden()
            }
        } detail: {
            ScrollViewReader { reader in
                detail
                    .clipped()
                    .navigationTitle(navigation.pane.rawValue)
                    .toolbar(removing: .title)
                    .toolbar {
                        ToolbarItem(placement: .navigation) {
                            Text(navigation.pane.rawValue)
                                .font(.title2.weight(.semibold))
                                .padding(.leading, 12)
                                .accessibilityAddTraits(.isHeader)
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                    .formStyle(.grouped)
                    .onChange(of: jump.wrappedValue, initial: true) {
                        guard let target = jump.wrappedValue else { return }
                        reader.scrollTo(target, anchor: .center)
                        jump.wrappedValue = nil
                    }
            }
        }
        .onSubmit(of: .search) {
            if searching, let first = SettingsMatch.results(for: navigation.query).first { open(first) }
        }
        .frame(minWidth: 730, idealWidth: 820, minHeight: 510, idealHeight: 600)
        // An accessory app's windows open behind the frontmost app unless it activates.
        .onAppear { NSApp.activate() }
    }

    private func open(_ result: SettingsMatch) {
        searching = false
        navigation.query = ""
        navigation.pane = result.pane
        jump.wrappedValue = result.target
    }

    private func icon(_ pane: SettingsPane) -> some View {
        Image(systemName: pane.icon.symbol)
            .resizable().scaledToFit()
            .frame(width: 14, height: 14)
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(pane.icon.color.gradient, in: RoundedRectangle(cornerRadius: 6))
    }

    private func destinations(_ panes: [SettingsPane]) -> some View {
        ForEach(panes) { pane in
            HStack(spacing: 9) {
                icon(pane)
                Text(pane.rawValue)
            }
            .padding(.vertical, 3)
            .tag(pane)
            .badge(pane == .learning ? model.proposedRules.count + model.suggestions.count : 0)
        }
    }

    @ViewBuilder private var detail: some View {
        switch navigation.pane {
        case .general: GeneralPane(model: model)
        case .cleanup: CleanupPane(model: model)
        case .reading: ReadingPane(model: model)
        case .styles: StylesPane(model: model)
        case .dictionary: DictionaryPane(model: model, input: $navigation.newTerm)
        case .learning: LearningPane(model: model)
        case .history: HistoryPane(model: model)
        case .devices:
            if let devices = model.devices { DevicesPane(devices: devices) }
            else { Text(model.devicesError ?? "Dictate is starting.").padding() }
        case .updates: Form { SoftwareSection() }
        case .preview: PreviewPane(model: model)
        }
    }
}

struct SettingsSummary: View {
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: Installation.current.isPreview ? "flask.fill" : "waveform")
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background((Installation.current.isPreview ? Color.purple : .blue).gradient, in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
    }
}

struct SettingsDescription: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(detail).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct GeneralPane: View {
    let model: DictationModel

    var body: some View {
        Form {
            Section {
                SettingsSummary(title: setupTitle, subtitle: setupHint)
                if Installation.current.isPreview {
                    LabeledContent("Dictate Preview") {
                        SwitchApp(model: model)
                    }
                }
                setupRow("Microphone", "Record your voice on this Mac.", "mic",
                         model.permissions.microphone == .granted, "Allowed",
                         model.permissions.microphone == .denied ? "Open Settings…" : "Allow…",
                         model.requestMicrophone)
                    .id(SettingsMatch.Target.microphone)
                setupRow("Accessibility", "Use shortcuts, read selections and paste text.", "accessibility",
                         model.permissions.accessibility, "Allowed", "Open Settings…", model.requestAccessibility)
                    .id(SettingsMatch.Target.accessibility)
                setupRow("Globe Key (Fn)", model.fnHasSystemAction
                         ? "Choose “Do Nothing” for the Globe key in Keyboard settings."
                         : "Use Fn for Dictate shortcuts.", "globe",
                         !model.fnHasSystemAction, "Configured", "Open Keyboard…", model.openKeyboardSettings)
                    .id(SettingsMatch.Target.globe)
            }
            Section("Keyboard Shortcuts") {
                shortcut("Dictate and paste on release", "Hold", ["Fn"])
                shortcut("Dictate hands-free, then tap Fn to paste", "Double-tap", ["Fn"])
                shortcut("Edit selection with ChatGPT", "Hold", ["Fn", "Shift"])
                    .id(SettingsMatch.Target.shortcuts)
                shortcut("Read selection aloud", "Press", ["Fn", "Option"])
                shortcut("Cancel dictation or stop reading", "Press", ["Esc"])
            }
        }
    }

    private var setupTitle: String {
        if model.waitingForDictate { return "Dictate is using Fn" }
        if !model.isReady {
            if case .failed = model.state { return "Speech recognition unavailable" }
            return "Loading speech model…"
        }
        return model.permissions.ready && !model.fnHasSystemAction ? "Ready to dictate" : "Finish setting up Dictate"
    }

    private var setupHint: String {
        if model.waitingForDictate { return PreviewPane.waitingHint }
        if !model.isReady {
            if case .failed(let message) = model.state { return message }
            return "The first launch may take a few minutes while the model downloads."
        }
        return model.permissions.ready && !model.fnHasSystemAction
            ? "Hold Fn to speak. Speech recognition runs on this Mac."
            : "Your speech model is ready. Complete the steps below to use Fn."
    }

    private func setupRow(_ title: String, _ hint: String, _ symbol: String, _ granted: Bool,
                          _ status: String, _ action: String, _ fix: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary)
                .frame(width: 20).accessibilityHidden(true)
            SettingsDescription(title: title, detail: hint)
            Spacer(minLength: 0)
            if granted { ready(status) }
            else { Button(action, action: fix).accessibilityLabel("\(action) for \(title)") }
        }
    }

    private func ready(_ status: String) -> some View {
        HStack(spacing: 6) {
            Text(status).font(.callout).foregroundStyle(.secondary)
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
        }.fixedSize()
    }

    private func shortcut(_ title: String, _ gesture: String, _ keys: [String]) -> some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                Text(gesture).font(.callout).foregroundStyle(.secondary).padding(.trailing, 3)
                ForEach(keys, id: \.self) { key in
                    Text(key).font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 6).frame(minWidth: 31, minHeight: 21)
                        .background(.background, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                }
            }.fixedSize()
        }.accessibilityElement(children: .combine)
    }
}
