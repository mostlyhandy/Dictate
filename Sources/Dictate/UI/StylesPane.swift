import DictateCore
import SwiftUI

// Use explicit SwiftUI.State because Command Line Tools omit the @State macro plugin.
struct StylesPane: View {
    let model: DictationModel
    private var selected = SwiftUI.State(initialValue: DictationStyle.agent)
    private var confirmingRestore = SwiftUI.State(initialValue: false)

    init(model: DictationModel) { self.model = model }

    var body: some View {
        Form {
            Section {
                Picker("Style to edit", selection: selected.projectedValue) {
                    ForEach(DictationStyle.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
                    .id(SettingsMatch.Target.style)
                editor(selected.wrappedValue).id(selected.wrappedValue)
            }
            Section {
                ForEach(model.styles.rules) { rule in
                    ruleRow(rule)
                }
                Button("Add Rule", systemImage: "plus") {
                    model.updateStyles { $0.rules.append(StyleRule(match: "", style: selected.wrappedValue)) }
                }
            } header: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("App Rules")
                    Text("The first matching app name or browser page title wins. Other apps use Agent.")
                        .font(.callout).fontWeight(.regular).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.id(SettingsMatch.Target.rules)
            }
            Button("Restore All Defaults…") { confirmingRestore.wrappedValue = true }
                .id(SettingsMatch.Target.restore)
        }
        .confirmationDialog("Restore default styles?", isPresented: confirmingRestore.projectedValue) {
            Button("Restore Defaults", role: .destructive) { model.updateStyles { $0 = .defaults } }
        } message: {
            Text(Installation.current.isPreview
                ? "This replaces Preview’s app rules, wording, tone and style instructions on this Mac."
                : "This replaces all your app rules, wording, tone and style instructions, including changes on paired Macs.")
        }
    }

    @ViewBuilder private func editor(_ style: DictationStyle) -> some View {
        let wording = setting(style, \.wording, default: .clean)
        Picker(selection: wording) {
            ForEach(Wording.allCases) { Text($0.rawValue).tag($0) }
        } label: {
            Text("Wording")
            switch wording.wrappedValue {
            case .clean: Text("Keep your words and correct punctuation.")
            case .tighten: Text("Trim extra words while keeping your original order.")
            case .restructure: Text("Reorder ideas to improve the flow.")
            }
        }
        Picker("Tone", selection: setting(style, \.tone, default: .asSaid)) {
            ForEach(Tone.allCases) { Text($0.rawValue).tag($0) }
        }
        VStack(alignment: .leading, spacing: 8) {
            Text("Custom Instructions")
            TextEditor(text: instructions(style))
                .accessibilityLabel("Instructions for \(style.rawValue)")
                .font(.body)
                .frame(height: 88)
                .padding(5)
                .background(.background, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(.quaternary))
                .overlay(alignment: .topLeading) {
                    if model.styles.instructions[style.rawValue, default: ""].isEmpty {
                        Text("Optional. For example, keep my sentences short.")
                            .foregroundStyle(.secondary).padding(10)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
    }

    private func ruleRow(_ rule: StyleRule) -> some View {
        HStack(spacing: 12) {
            TextField("App or page title contains", text: binding(rule, \.match), prompt: Text("App or page title contains"))
                .textFieldStyle(.roundedBorder).labelsHidden()
            Picker("Style for \(rule.match)", selection: binding(rule, \.style)) {
                ForEach(DictationStyle.allCases) { Text($0.rawValue).tag($0) }
            }.labelsHidden().frame(width: 112, alignment: .trailing)
            Group {
                Button("Move up", systemImage: "chevron.up") { move(rule, by: -1) }
                    .help("Move rule up")
                    .disabled(rule.id == model.styles.rules.first?.id)
                Button("Move down", systemImage: "chevron.down") { move(rule, by: 1) }
                    .help("Move rule down")
                    .disabled(rule.id == model.styles.rules.last?.id)
                Button("Remove rule", systemImage: "minus.circle") {
                    model.updateStyles { $0.rules.removeAll { $0.id == rule.id } }
                }.help("Remove rule")
            }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }

    private func move(_ rule: StyleRule, by offset: Int) {
        model.updateStyles { styles in
            guard let index = styles.rules.firstIndex(where: { $0.id == rule.id }),
                  styles.rules.indices.contains(index + offset) else { return }
            styles.rules.swapAt(index, index + offset)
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
