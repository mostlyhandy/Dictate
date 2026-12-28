import AppKit
import DictateCore
import SwiftUI

@main
enum DictateEntry {
    @MainActor static func main() {
        if CommandLine.arguments.count > 1 {
            Task {
                let code = await HeadlessCheck.run(arguments: Array(CommandLine.arguments.dropFirst()))
                exit(code)
            }
            dispatchMain()
        } else {
            DictateApp.main()
        }
    }
}

@MainActor
struct DictateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        MenuBarExtra {
            DictateMenu(model: delegate.model, navigation: delegate.settingsNavigation)
        } label: {
            MenuBarLabel(model: delegate.model)
        }
        // The Settings scene forces a preferences toolbar over the split view's scrolling content.
        Window(Installation.current.isPreview ? "Dictate Preview Settings" : "Settings", id: "settings") {
            DictateSettingsView(model: delegate.model, navigation: delegate.settingsNavigation)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 820, height: 600)
        .defaultLaunchBehavior(Installation.current.isPreview ? .presented : .suppressed)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(replacing: .appSettings) { OpenSettingsButton() }
        }
        Window("Conversations", id: "conversations") {
            if let library = delegate.model.conversations {
                ConversationsView(model: delegate.model, library: library)
            } else {
                Text("Dictate could not start. Check the menu for details.").padding()
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 990, height: 680)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = DictationModel()
    let settingsNavigation = SettingsNavigation()
    private var hud: RecordingHUDController?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        hud = RecordingHUDController(model: model)
        model.start()
        #if OfficialUpdates
        Updates.shared.start(model)
        #endif
        hud?.start()
    }
    func applicationWillTerminate(_ notification: Notification) {
        hud?.stop()
        model.stop()
    }
}
