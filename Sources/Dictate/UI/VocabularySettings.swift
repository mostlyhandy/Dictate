import DictateCore
import SwiftUI

struct DictionaryPane: View {
    let model: DictationModel
    @Binding var input: String
    private var query = SwiftUI.State(initialValue: "")

    init(model: DictationModel, input: Binding<String>) {
        self.model = model
        _input = input
    }

    private var additions: [String] {
        input.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !model.dictionary.contains($0) }
    }

    var body: some View {
        let search = query.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = model.dictionary.filter { search.isEmpty || $0.localizedStandardContains(search) }
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    TextField("Add a word, name or phrase", text: $input).onSubmit(add)
                    Button("Add", systemImage: "plus", action: add)
                        .buttonStyle(.borderedProminent).disabled(additions.isEmpty)
                }.controlSize(.large).textFieldStyle(.roundedBorder)
                if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && additions.isEmpty {
                    Label("Already in your dictionary.", systemImage: "checkmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text("ChatGPT uses these spellings during cleanup. Each request includes your dictionary.")
                    .font(.callout).foregroundStyle(.secondary)
                    .layoutPriority(1)
            }
            .padding(.bottom, 12)
            HStack {
                Text("Saved Terms").font(.headline)
                Text(terms.count, format: .number).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                SettingsSearch(prompt: "Filter terms", query: query.projectedValue).frame(maxWidth: 205)
            }
            List(terms, id: \.self) { term in
                HStack {
                    Text(term).textSelection(.enabled)
                    Spacer()
                    Button("Remove", systemImage: "minus.circle") { model.removeDictionaryTerm(term) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(term)").help("Remove \(term)")
                }.padding(.vertical, 6)
            }
            .settingsList()
            .overlay {
                if model.dictionary.isEmpty {
                    ContentUnavailableView("No terms yet", systemImage: "book.closed",
                                           description: Text("Add a name or a phrase above."))
                } else if terms.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }.padding(20)
    }

    private func add() {
        let pending = additions
        guard !pending.isEmpty else { return }
        model.addDictionaryTerm(input)
        guard pending.allSatisfy(model.dictionary.contains) else { return }
        input = ""
        query.wrappedValue = ""
    }
}

extension View {
    func settingsList() -> some View {
        listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(.quinary, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

struct SettingsSearch: View {
    let prompt: String
    @Binding var query: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $query).textFieldStyle(.plain).focused($focused)
            if !query.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10).frame(minHeight: 28)
        .background(.quinary, in: Capsule())
        .overlay(Capsule().strokeBorder(focused ? Color.accentColor : Color.secondary.opacity(0.25),
                                        lineWidth: focused ? 2 : 1).allowsHitTesting(false))
    }
}

struct LearningPane: View {
    @Bindable var model: DictationModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.settings.suggestSpellings) {
                    Text("Learn from T3 corrections")
                    Text("After Return, Dictate compares recent Agent dictations with your visible sent message on this Mac. Two matching edits can suggest a change.")
                }
                .id(SettingsMatch.Target.learning)
                if let error = model.learningError { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("Turning this off clears pending suggestions. Saved rules stay active.")
            }
            if model.settings.suggestSpellings || !model.suggestions.isEmpty || !model.proposedRules.isEmpty {
                Section("Review Suggestions") {
                    if model.suggestions.isEmpty && model.proposedRules.isEmpty {
                        Label("No suggestions to review", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.suggestions, id: \.self) { item in
                        HStack {
                            SettingsDescription(title: "\(item.heard) → \(item.spelling)", detail: "Dictionary spelling")
                            Spacer()
                            Button("Dismiss") { model.dismiss(item) }.buttonStyle(.borderless)
                            Button {
                                model.addDictionaryTerm(item.spelling)
                                if model.dictionary.contains(item.spelling) { model.dismiss(item) }
                            } label: { Text("Add").frame(minWidth: 66) }
                        }
                    }
                    ForEach(model.proposedRules, id: \.self) { rule in ruleRow(rule, saved: false) }
                }
            }
            Section {
                if model.personalization.rules.isEmpty {
                    Text("Rules you choose to remember will appear here.").foregroundStyle(.secondary)
                }
                ForEach(model.personalization.rules, id: \.self) { rule in ruleRow(rule, saved: true) }
            } header: { Text("Saved Agent Rules").id(SettingsMatch.Target.saved) } footer: {
                Text("Only approved changes are saved. ChatGPT cleanup requests include your dictionary, corrected words and applicable writing preferences.")
            }
        }
    }

    private func ruleRow(_ rule: LearnedRule, saved: Bool) -> some View {
        HStack {
            SettingsDescription(title: rule.label, detail: rule.scope)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if saved {
                Button("Remove") { model.updateRule(rule, accept: false) }
            } else {
                Button("Dismiss") { model.dismiss(rule) }.buttonStyle(.borderless)
                Button { model.updateRule(rule, accept: true) } label: { Text("Remember").frame(minWidth: 66) }
            }
        }
    }
}
