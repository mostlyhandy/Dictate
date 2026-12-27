import AppKit
import DictateCore
import SwiftUI

// SwiftUI.State is spelled out because this SDK's @State macro needs a plugin
// that Command Line Tools don't ship.

private enum SettingsPane: String, CaseIterable, Identifiable {
    case general = "General", styles = "Styles", dictionary = "Dictionary", devices = "Devices", history = "History"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .styles: "text.bubble"
        case .dictionary: "character.book.closed"
        case .devices: "desktopcomputer.and.macbook"
        case .history: "clock.arrow.circlepath"
        }
    }
}

struct DictateSettingsView: View {
    let model: DictationModel
    private var pane = SwiftUI.State(initialValue: SettingsPane.general)

    init(model: DictationModel) { self.model = model }

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: pane.projectedValue) { pane in
                Label(pane.rawValue, systemImage: pane.symbol).tag(pane)
                    .badge(pane == .dictionary ? model.proposedRules.count + model.suggestions.count : 0)
            }
            .navigationSplitViewColumnWidth(170)
        } detail: {
            switch pane.wrappedValue {
            case .general: GeneralPane(model: model)
            case .styles: StylesPane(model: model)
            case .dictionary: DictionaryPane(model: model)
            case .devices:
                if let devices = model.devices { DevicesPane(devices: devices) }
                else { Text(model.devicesError ?? "Dictate is starting.").padding() }
            case .history: HistoryPane(model: model)
            }
        }
        .frame(width: 660, height: 460)
        // An accessory app's windows open behind the frontmost app unless it activates.
        .onAppear { NSApp.activate() }
    }
}

private struct GeneralPane: View {
    @Bindable var model: DictationModel

    var body: some View {
        Form {
            Section {
                Toggle("Clean up dictation with ChatGPT", isOn: $model.settings.cleanupEnabled)
                ChatGPTAccountRow(model: model)
                Text("Cleanup sends text, nearby cursor context, dictionary and style to OpenAI. Selection edits, history cleanup and summaries are separate requests. Sign out for local use only.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ReadingSection(model: model)
            SoftwareSection()
            Section("Permissions") {
                PermissionRow(title: "Microphone", granted: model.permissions.microphone == .granted) {
                    model.requestMicrophone()
                }
                PermissionRow(title: "Accessibility", granted: model.permissions.accessibility) {
                    model.requestAccessibility()
                }
                PermissionRow(title: "🌐 key set to Do Nothing", granted: !model.fnHasSystemAction) {
                    model.openKeyboardSettings()
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
    }
}

/// fn + option reads aloud in one of five local Kokoro voices.
private struct ReadingSection: View {
    @Bindable var model: DictationModel

    var body: some View {
        Section {
            ForEach(ReadVoice.allCases) { voice in
                HStack {
                    Button { model.settings.readVoice = voice } label: {
                        HStack(spacing: 8) {
                            Image(systemName: model.settings.readVoice == voice ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(model.settings.readVoice == voice ? Color.accentColor : .secondary)
                            Text(voice.name)
                            Text(voice.accent).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Button { model.previewVoice(voice) } label: { Image(systemName: "play.circle") }
                        .buttonStyle(.borderless)
                        .help("Preview \(voice.name)")
                }
            }
            LabeledContent("Speed") {
                HStack {
                    Slider(value: speed, in: Double(DictateSettings.readSpeeds.lowerBound)...Double(DictateSettings.readSpeeds.upperBound),
                           step: 0.1)
                        .frame(width: 180)
                    Text(String(format: "%.1f×", model.settings.readSpeed))
                        .monospacedDigit()
                        .frame(width: 36, alignment: .trailing)
                }
            }
            Toggle("Read T3 Code replies aloud", isOn: $model.settings.readT3Replies)
        } header: {
            Text("Reading")
        } footer: {
            Text("Press fn + option to read the selection aloud, or in T3 Code the agent's latest reply. Tap fn to pause or resume, Esc to stop. With replies on, Dictate reads the answer after you dictate a message to a T3 agent on this Mac.")
        }
    }

    private var speed: Binding<Double> {
        Binding(get: { Double(model.settings.readSpeed) },
                set: { model.settings.readSpeed = DictateSettings.clampedSpeed(Float($0)) })
    }
}

/// Cleanup runs on the signed-in user's plan; signed out, the raw transcript is pasted.
private struct ChatGPTAccountRow: View {
    let model: DictationModel

    var body: some View {
        LabeledContent("ChatGPT") {
            switch model.chatGPTSignInStatus {
            case .signedOut:
                Button("Sign In…") { model.signInWithChatGPT() }
            case .signingIn:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Finish in your browser").foregroundStyle(.secondary)
                }
            case .signedIn(let account):
                HStack(spacing: 8) {
                    Text(account).foregroundStyle(.secondary)
                    Button("Sign Out") { model.signOutOfChatGPT() }
                }
            case .planUsageDisabled:
                HStack(spacing: 8) {
                    Text("Plan usage is off for this app").foregroundStyle(.secondary)
                    Button("Sign Out") { model.signOutOfChatGPT() }
                }
            case .failed(let message):
                HStack(spacing: 8) {
                    Text(message).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    Button("Retry") { model.signInWithChatGPT() }
                }
            }
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let granted: Bool
    let fix: () -> Void

    var body: some View {
        LabeledContent(title) {
            if granted {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("Fix…", action: fix)
            }
        }
    }
}

private struct StylesPane: View {
    @Bindable var model: DictationModel
    private var confirmingRestore = SwiftUI.State(initialValue: false)

    init(model: DictationModel) { self.model = model }

    var body: some View {
        Form {
            Section {
                ForEach(model.styles.rules) { rule in
                    HStack {
                        TextField("App or page title contains", text: binding(rule, \.match))
                            .labelsHidden()
                        Picker("Style", selection: binding(rule, \.style)) {
                            ForEach(DictationStyle.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button { model.updateStyles { $0.rules.removeAll { $0.id == rule.id } } } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove rule")
                    }
                }
                Button("Add Rule") { model.updateStyles { $0.rules.append(StyleRule(match: "", style: .message)) } }
            } header: {
                Text("Rules")
            } footer: {
                Text("Checked top to bottom against the app's name, and the page title in browsers. Anything unmatched uses Agent. Clean keeps your words; Tighten cuts fluff in your order; Restructure reorders so it flows.")
                    .foregroundStyle(.secondary)
            }
            ForEach(DictationStyle.allCases) { style in
                Section(style.rawValue) {
                    Picker("Wording", selection: setting(style, \.wording, default: .clean)) {
                        ForEach(Wording.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Tone", selection: setting(style, \.tone, default: .asSaid)) {
                        ForEach(Tone.allCases) { Text($0.rawValue).tag($0) }
                    }
                    TextEditor(text: instructions(style))
                        .font(.body)
                        .frame(minHeight: 54)
                        .overlay(alignment: .topLeading) {
                            if model.styles.instructions(for: style).isEmpty {
                                Text("No extra instructions: standard cleanup.")
                                    .foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false)
                            }
                        }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Styles")
        .toolbar {
            Button("Restore Defaults") { confirmingRestore.wrappedValue = true }
        }
        .confirmationDialog("Restore default styles?", isPresented: confirmingRestore.projectedValue) {
            Button("Restore Defaults", role: .destructive) { model.updateStyles { $0 = .defaults } }
        } message: {
            Text("This replaces your rules, wording, tone, and style instructions.")
        }
    }

    private func binding<Value>(_ rule: StyleRule, _ path: WritableKeyPath<StyleRule, Value>) -> Binding<Value> {
        Binding {
            model.styles.rules.first { $0.id == rule.id }?[keyPath: path] ?? rule[keyPath: path]
        } set: { value in
            model.updateStyles { styles in
                if let index = styles.rules.firstIndex(where: { $0.id == rule.id }) { styles.rules[index][keyPath: path] = value }
            }
        }
    }

    private func setting<Value>(_ style: DictationStyle, _ path: WritableKeyPath<StyleSettings, [String: Value]>,
                                default fallback: Value) -> Binding<Value> {
        Binding { model.styles[keyPath: path][style.rawValue] ?? fallback } set: { value in
            model.updateStyles { $0[keyPath: path][style.rawValue] = value }
        }
    }

    private func instructions(_ style: DictationStyle) -> Binding<String> {
        Binding { model.styles.instructions[style.rawValue] ?? "" } set: { text in
            model.updateStyles { $0.instructions[style.rawValue] = text }
        }
    }
}

private struct DictionaryPane: View {
    @Bindable var model: DictationModel
    private var input = SwiftUI.State(initialValue: "")

    init(model: DictationModel) { self.model = model }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Add a word or name", text: input.projectedValue)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .frame(height: 38)
                .onSubmit(add)
            Divider()
            List {
                Section {
                    Toggle("Learn from T3 corrections", isOn: $model.settings.suggestSpellings)
                    Text("After Return, compare recent Agent dictations with your visible sent message on this Mac. Two matching edits suggest a spelling, pronunciation or writing preference. Turning this off clears pending suggestions. Saved rules still apply.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let error = model.learningError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                if !model.suggestions.isEmpty {
                    Section("Suggested dictionary words") {
                        ForEach(model.suggestions, id: \.self) { item in
                            HStack {
                                Text("\(item.heard) → \(item.spelling)")
                                Spacer()
                                Button("Add") {
                                    model.addDictionaryTerm(item.spelling)
                                    if model.dictionary.contains(item.spelling) { model.dismiss(item) }
                                }
                                Button("Dismiss") { model.dismiss(item) }
                            }.buttonStyle(.borderless)
                        }
                    }
                }
                if !model.proposedRules.isEmpty {
                    Section("Suggested Agent rules") {
                        ForEach(model.proposedRules, id: \.self) { rule in
                            ruleRow(rule, saved: false)
                        }
                    }
                }
                if !model.personalization.rules.isEmpty {
                    Section("Saved Agent rules") {
                        ForEach(model.personalization.rules, id: \.self) { rule in
                            ruleRow(rule, saved: true)
                        }
                    }
                }
                Text("Only approved changes are saved. Cleanup requests include your dictionary, corrected words and applicable writing preferences.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Section("My dictionary") {
                    ForEach(model.dictionary, id: \.self) { term in
                        HoverRow {
                            Text(term)
                        } action: { hovering in
                            if hovering {
                                Button { model.removeDictionaryTerm(term) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Remove")
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Dictionary")
        .navigationSubtitle("\(model.dictionary.count) terms")
    }

    private func ruleRow(_ rule: LearnedRule, saved: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(rule.label).fixedSize(horizontal: false, vertical: true)
                Text(rule.scope).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if saved {
                Button("Remove") { model.updateRule(rule, accept: false) }
            } else {
                Button("Remember") { model.updateRule(rule, accept: true) }
                Button("Dismiss") { model.dismiss(rule) }
            }
        }.buttonStyle(.borderless)
    }

    private func add() {
        model.addDictionaryTerm(input.wrappedValue)
        input.wrappedValue = ""
    }
}

private struct HistoryPane: View {
    let model: DictationModel
    private var expanded = SwiftUI.State(initialValue: UUID?.none)
    private var confirmingClear = SwiftUI.State(initialValue: false)

    init(model: DictationModel) { self.model = model }

    var body: some View {
        List(model.history) { entry in
            HoverRow {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.text)
                        .lineLimit(expanded.wrappedValue == entry.id ? nil : 3)
                    if expanded.wrappedValue == entry.id {
                        Text(entry.raw).foregroundStyle(.secondary)
                        Text(details(entry)).font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    expanded.wrappedValue = expanded.wrappedValue == entry.id ? nil : entry.id
                }
            } action: { hovering in
                HStack(spacing: 6) {
                    // A bad cleanup still has his words: copy them as said, or clean them again.
                    Group {
                        Button { model.recleanHistoryEntry(entry) } label: {
                            Image(systemName: "arrow.clockwise").foregroundStyle(.secondary)
                        }
                        .help("Clean Again and Copy")
                        Button { model.copyRaw(entry) } label: {
                            Image(systemName: "waveform").foregroundStyle(.secondary)
                        }
                        .help("Copy Raw Transcript")
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.text, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc").foregroundStyle(.secondary)
                        }
                        .help("Copy")
                    }
                    .buttonStyle(.plain)
                    .opacity(hovering ? 1 : 0)
                    Text(entry.date.formatted(Calendar.current.isDateInToday(entry.date)
                        ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day().hour().minute()))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 3)
        }
        .overlay {
            if model.history.isEmpty {
                Text("Nothing dictated yet").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("History")
        .toolbar {
            Button("Clear") { confirmingClear.wrappedValue = true }
                .disabled(model.history.isEmpty)
        }
        .confirmationDialog("Clear all history?", isPresented: confirmingClear.projectedValue) {
            Button("Clear History", role: .destructive) { model.clearHistory() }
        }
    }

    private func details(_ entry: DictationResult) -> String {
        let seconds = String(format: "%.1f s", entry.audioSeconds)
        let cleanup = entry.skipped ? "cleanup skipped" : "cleanup \(Int(entry.cleanupMs)) ms"
        let fallback = entry.fallback
            ? " · raw transcript pasted" + (entry.fallbackReason.map { ": \($0.detail)" } ?? "") : ""
        let trimmed = entry.trimmedEcho.map { " · cut repeated “\($0)”" } ?? ""
        let place = [entry.app, entry.style.map { "\($0.rawValue) style" }].compactMap { $0 }.joined(separator: " · ")
        return "\(seconds) spoken · speech \(Int(entry.asrMs)) ms · \(cleanup)\(fallback)\(trimmed)\(place.isEmpty ? "" : " · \(place)")"
    }
}

/// A row whose trailing control appears on hover, so idle rows stay quiet.
private struct HoverRow<Content: View, Action: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let action: (Bool) -> Action
    private var hovering = SwiftUI.State(initialValue: false)

    init(@ViewBuilder content: () -> Content, @ViewBuilder action: @escaping (Bool) -> Action) {
        self.content = content()
        self.action = action
    }

    var body: some View {
        HStack(alignment: .top) {
            content.frame(maxWidth: .infinity, alignment: .leading)
            action(hovering.wrappedValue)
        }
        .onHover { hovering.wrappedValue = $0 }
    }
}
