import AppKit
import DictateCore
import SwiftUI
#if OfficialUpdates
import Sparkle

@MainActor
final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = Updates()
    private weak var model: DictationModel?
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    private var updater: SPUUpdater { controller.updater }
    @Published private(set) var canCheck = false
    @Published private(set) var checks = false
    @Published private(set) var installs = false

    func start(_ model: DictationModel) {
        self.model = model
        updater.userAgentString = "Dictate"
        controller.startUpdater()
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$checks)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$installs)
    }

    func check() { controller.checkForUpdates(nil) }
    func setChecks(_ enabled: Bool) {
        if !enabled { setInstalls(false) }
        updater.automaticallyChecksForUpdates = enabled
    }
    func setInstalls(_ enabled: Bool) { updater.automaticallyDownloadsUpdates = enabled }

    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }

    // Sparkle 2.11.1 SPUInstallerDriver.m (mayUpdateAndRestart) aborts
    // installation before termination on false. Retry when idle. Recheck
    // this behavior when upgrading Sparkle.
    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        model?.readyToRestart == true
    }
}

struct CheckForUpdates: View {
    @ObservedObject private var updates = Updates.shared
    var body: some View {
        Button("Check for Updates…") { updates.check() }.disabled(!updates.canCheck)
    }
}
#endif

struct SoftwareSection: View {
    #if OfficialUpdates
    @ObservedObject private var updates = Updates.shared
    #endif

    var body: some View {
        Section {
            let info = Bundle.main.infoDictionary
            let version = info?["CFBundleShortVersionString"] as? String ?? "Development"
            let build = info?["CFBundleVersion"] as? String ?? "local"
            HStack {
                SettingsSummary(title: "Dictate Alpha", subtitle: "\(version) (\(build))")
                #if OfficialUpdates
                Spacer()
                CheckForUpdates()
                #endif
            }
        } footer: {
            #if OfficialUpdates
            Text("Checks contact GitHub, which sees your network address. Dictate sends no transcripts, profile or system report.")
            #else
            Text("This local build doesn’t check for updates. Rebuild from source to update.")
            #endif
        }
        #if OfficialUpdates
        Section("Automatic Updates") {
            Toggle("Automatically check for alpha updates", isOn: Binding(
                get: { updates.checks }, set: updates.setChecks))
            Toggle("Automatically download and install updates", isOn: Binding(
                get: { updates.installs }, set: updates.setInstalls)).disabled(!updates.checks)
        }
        #endif
    }
}
