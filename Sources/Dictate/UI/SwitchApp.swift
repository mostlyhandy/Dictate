import AppKit
import DictateCore
import Security
import SwiftUI

/// Each app may quit itself when idle. Never terminate the other copy, including older releases.
struct SwitchApp: View {
    let model: DictationModel
    private let preview = Installation.current.isPreview

    var body: some View {
        if !candidates.isEmpty {
            Button(preview ? "Switch to Dictate" : "Switch to Dictate Preview") {
                Task { await switchApp() }
            }
            .disabled(!model.readyToRestart)
        }
    }

    private var candidates: [URL] {
        guard preview || Bundle.main.bundleIdentifier == Installation.standardID else { return [] }
        let file = preview ? "Dictate.app" : "Dictate Preview.app"
        return [FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications"), URL(filePath: "/Applications")]
            .map { $0.appending(path: file) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func switchApp() async {
        let id = preview ? Installation.standardID : Installation.previewID
        guard let url = candidates.first(where: { Self.trusted($0, id: id) }) else {
            alert("Open the other app from Finder after verifying its developer. Switching requires both apps to be signed by the same Developer ID team.")
            return
        }
        guard model.beginSwitch() else { return }
        do {
            let other = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
            guard other.bundleIdentifier == id, !other.isTerminated else {
                model.cancelSwitch()
                alert("The other app didn’t start. Try opening it from Finder.")
                return
            }
            guard model.readyToRestart else {
                model.cancelSwitch()
                alert("Finish any recording, playback or edits before switching.")
                return
            }
            NSApp.terminate(nil)
        } catch {
            model.cancelSwitch()
            alert(error.localizedDescription)
        }
    }

    private func alert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t switch apps"
        alert.informativeText = message
        NSApp.activate()
        alert.runModal()
    }

    // Restrict the shortcut to a signed companion in Applications, never an arbitrary
    // Launch Services result (e.g. a backup or an old staged copy).
    private static func trusted(_ url: URL, id: String) -> Bool {
        var running: SecCode?
        var own: SecStaticCode?
        var info: CFDictionary?
        var target: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &own) == errSecSuccess, let own,
              SecCodeCopySigningInformation(own, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.wholeMatch(of: /[A-Z0-9]+/) != nil,
              SecStaticCodeCreateWithPath(url as CFURL, [], &target) == errSecSuccess, let target else { return false }
        let rule = "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(target, [], requirement) == errSecSuccess
    }
}
