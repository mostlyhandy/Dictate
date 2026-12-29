import DictateCore
import SwiftUI

struct CleanupPane: View {
    @Bindable var model: DictationModel
    private var confirmingReset = SwiftUI.State(initialValue: false)

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    SettingsDescription(title: "ChatGPT Account", detail: accountDetail)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                    switch model.chatGPTSignInStatus {
                    case .signedOut:
                        Button("Sign In…") { model.signInWithChatGPT() }
                    case .signingIn:
                        ProgressView().controlSize(.small)
                    case .signedIn, .planUsageDisabled:
                        Button("Sign Out") { model.signOutOfChatGPT() }
                    case .failed:
                        Button("Retry") { model.signInWithChatGPT() }
                    }
                }
                .id(SettingsMatch.Target.account)
                Toggle(isOn: $model.settings.cleanupEnabled) {
                    Text("Clean up dictation automatically")
                    Text("Use the wording and tone you choose in Styles.")
                }
                .id(SettingsMatch.Target.cleanup)
            }
            Section {
                privacyRow("On this Mac", "Speech recognition runs locally. Microphone audio stays on this Mac.", "mic")
                privacyRow("Sent to OpenAI", "Cleanup sends the transcript, nearby cursor text when available, your dictionary, applicable corrections and style instructions.", "text.alignleft")
                    .id(SettingsMatch.Target.privacy)
                privacyRow("Separate requests", "Editing a selection, cleaning a history entry and summarizing a conversation still send text when automatic cleanup is off.", "hand.raised")
            } header: {
                Text("Privacy")
            } footer: {
                Text("Sign out to disable all ChatGPT requests.")
            }
            Section {
                let stats = model.cleanupMetrics
                LabeledContent("Cleanups", value: "\(stats.attempts)")
                if stats.attempts > 0 {
                    LabeledContent("Average cleanup time", value: String(format: "%.2f s", stats.meanMs / 1000))
                    LabeledContent("Extra passes after rejection", value: "\(stats.retries)")
                    LabeledContent("Fully recovered after retry", value: "\(stats.recovered)")
                    LabeledContent("Partially cleaned", value: "\(stats.partial)")
                    LabeledContent("Used original", value: "\(stats.fallbacks)")
                    if !stats.issues.isEmpty || !stats.failures.isEmpty {
                        DisclosureGroup("Rejected replies and request errors") {
                            ForEach(AgentIssue.allCases, id: \.self) { issue in
                                if let count = stats.issues[issue] {
                                    LabeledContent(issue.rawValue.capitalized, value: "\(count)")
                                }
                            }
                            ForEach(CleanupFallback.Kind.allCases, id: \.self) { kind in
                                if let count = stats.failures[kind] {
                                    let title = CleanupFallback(kind, "").notice.components(separatedBy: ";")[0]
                                    LabeledContent(title, value: "\(count)")
                                }
                            }
                        }
                    }
                    Button("Reset Statistics…") { confirmingReset.wrappedValue = true }
                        .confirmationDialog("Reset cleanup statistics on this Mac?", isPresented: confirmingReset.projectedValue,
                                            titleVisibility: .visible) {
                            Button("Reset Statistics", role: .destructive) { model.resetCleanupMetrics() }
                        } message: { Text("Your dictation history will stay unchanged.") }
                }
            } header: {
                Text("Agent cleanup statistics").id(SettingsMatch.Target.metrics)
            } footer: {
                Text("Only counts and time are saved on this Mac, even when History is off. A cleanup can include several passages and retries.")
            }
        }
    }

    private var accountDetail: String {
        switch model.chatGPTSignInStatus {
        case .signedOut: "Sign in to use your ChatGPT plan. Until then, Dictate pastes the local transcript."
        case .signingIn: "Finish signing in using your browser."
        case .signedIn(let account): account
        case .planUsageDisabled: "Plan usage is off for this app."
        case .failed(let message): message
        }
    }

    private func privacyRow(_ title: String, _ detail: String, _ symbol: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 20).accessibilityHidden(true)
            SettingsDescription(title: title, detail: detail)
        }.padding(.vertical, 2)
    }
}

struct ReadingPane: View {
    @Bindable var model: DictationModel

    var body: some View {
        Form {
            Section {
                ForEach(ReadVoice.allCases) { voice in
                    HStack {
                        let selected = model.settings.readVoice == voice
                        Button { model.settings.readVoice = voice } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                                Text(voice.name).frame(minWidth: 68, alignment: .leading)
                                Text(voice.accent).foregroundStyle(.secondary).font(.callout)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        Button("Preview", systemImage: "play.circle.fill") { model.previewVoice(voice) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Preview \(voice.name)")
                    }.padding(.vertical, 2)
                }
                .id(SettingsMatch.Target.voice)
                LabeledContent("Speed") {
                    Slider(value: speed, in: Double(DictateSettings.readSpeeds.lowerBound)...Double(DictateSettings.readSpeeds.upperBound),
                           step: 0.1) { Text("Reading speed") }
                        .labelsHidden().frame(maxWidth: 250)
                        .accessibilityValue(speedLabel)
                    Text(speedLabel).monospacedDigit().frame(width: 36, alignment: .trailing)
                }
                .id(SettingsMatch.Target.speed)
            } header: { Text("Voice & Speed") } footer: {
                Text("Press Fn + Option to read a selection aloud. Tap Fn to pause or resume, or press Esc to stop.")
            }
            Section {
                Toggle(isOn: $model.settings.readT3Replies) {
                    Text("Read replies automatically")
                    Text("After you dictate a message, Dictate follows it in the local T3 database and reads the agent’s reply aloud.")
                }
                .id(SettingsMatch.Target.replies)
            } header: { Text("T3 Code") } footer: {
                Text("To hear the latest reply anytime, press Fn + Option with no text selected in T3 Code.")
            }
        }
    }

    private var speedLabel: String { String(format: "%.1f×", model.settings.readSpeed) }

    private var speed: Binding<Double> {
        Binding(get: { Double(model.settings.readSpeed) },
                set: { model.settings.readSpeed = DictateSettings.clampedSpeed(Float($0)) })
    }
}
