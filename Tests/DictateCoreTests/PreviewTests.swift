import Foundation
import Testing
@testable import DictateCore

private func profiles(_ test: (DictateStorage, DictateStorage) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try test(DictateStorage(directory: root.appending(path: "Dictate")),
             DictateStorage(directory: root.appending(path: "Dictate Preview")))
}

@Test func previewIdentityDoesNotReuseAnyOtherInstallation() {
    let preview = Installation(id: "com.mostlyhandy.dictate.preview", personal: false)
    #expect(preview.isPreview && preview.name == "Dictate Preview")
    #expect(preview.service == "com.mostlyhandy.dictate.preview")
    #expect(preview.supportPath == "Mostly Handy/Dictate Preview")
    for id in [Installation.standardID, "org.example.dictate"] {
        let other = Installation(id: id, personal: true)
        #expect(!other.isPreview && other.directory != preview.directory && other.service != preview.service)
    }
    #expect(throws: (any Error).self) { try PreviewTransfer.seed() }
}

@Test func previewSeedingCopiesOnlyApprovedFieldsOnce() throws {
    try profiles { regular, _ in
        try regular.saveDictionary(["Hummingbird"])
        var learned = Personalization()
        learned.accept(.writing(.casual))
        try regular.savePersonalization(learned)
        var styles = StyleSettings.defaults
        styles.tone["Agent"] = .professional
        try regular.saveStyles(styles)
        try regular.privateWrite("fixture", name: "access.json")
        try "test".write(to: regular.historyURL, atomically: true, encoding: .utf8)
        try "audio".write(to: regular.directory.appending(path: "fixture.caf"), atomically: true, encoding: .utf8)
        let destination = regular.directory.deletingLastPathComponent().appending(path: "new")
        try PreviewTransfer.seed(from: regular, into: destination)
        let preview = DictateStorage(existing: destination)
        #expect(try preview.profile() == regular.profile())
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted() ==
            ["dictionary.txt", "personalization.json", "styles.json"])
        try preview.saveDictionary(["Changed"])
        #expect(throws: (any Error).self) { try PreviewTransfer.seed(from: regular, into: destination) }
        #expect(try preview.dictionary() == ["Changed"])
        #expect(try regular.dictionary() == ["Hummingbird"])
    }
}

@Test func returnLearningIsSelectiveAdditiveAndRecoverable() throws {
    try profiles { regular, preview in
        var saved = Personalization(), trial = Personalization()
        saved.accept(.pronunciation(heard: "luminor", spelling: "Luminar", topic: .photography))
        trial.accept(.pronunciation(heard: "luminor", spelling: "Luminur", topic: .photography))
        trial.accept(.writing(.contractions))
        try regular.savePersonalization(saved)
        try preview.savePersonalization(trial)
        try regular.saveDictionary(["Original", "Shared"])
        try preview.saveDictionary(["Shared", "Approved", "Skip"])
        var styles = StyleSettings.defaults
        styles.instructions["Agent"] = "Do not copy"
        try preview.saveStyles(styles)
        let before = try regular.profile()
        let review = try PreviewTransfer.review(.intoDictate, from: preview, to: regular)
        #expect(review.changes.count == 3 && review.conflicts == 1)
        #expect(review.changes.allSatisfy { $0.replacing == nil })
        let selected = Set(review.changes.filter { $0.label != "Skip" }.map(\.id))
        #expect(throws: (any Error).self) { try review.commit([], from: preview, to: regular) { true } }
        #expect(throws: (any Error).self) { try review.commit(["unknown"], from: preview, to: regular) { true } }
        #expect(throws: (any Error).self) { try review.commit(selected, from: preview, to: regular) { false } }
        #expect(try regular.profile() == before)
        try review.commit(selected, from: preview, to: regular) { true }
        #expect(try regular.dictionary() == ["Original", "Shared", "Approved"])
        saved.accept(.writing(.contractions))
        #expect(try regular.personalization() == saved)
        #expect(try regular.styles() == before.styles)
        #expect(try regular.privateRead(DeviceProfile.self, name: "previous-profile.json") == before)
        #expect(try regular.snapshot().materialize(preserving: before).dictionary.contains("Approved"))
        #expect(try preview.dictionary() == ["Shared", "Approved", "Skip"])
        #expect(throws: (any Error).self) { try review.commit(selected, from: preview, to: regular) { true } }
    }
}

@Test func previewImportShowsReplacementsAndPreservesOtherEdits() throws {
    try profiles { regular, preview in
        try regular.saveDictionary(["New"])
        try preview.saveDictionary(["Only in Preview"])
        var styles = StyleSettings.defaults
        styles.instructions["Agent"] = "Reviewed instruction"
        styles.tone["Agent"] = .friendlier
        styles.rules = [StyleRule(match: "MyApp", style: .email)]
        try regular.saveStyles(styles)
        let review = try PreviewTransfer.review(.intoPreview, from: regular, to: preview)
        #expect(review.changes.filter { $0.replacing != nil }.count == 3)
        let instruction = try #require(review.changes.first { $0.label.contains("Reviewed instruction") })
        try review.commit([instruction.id], from: regular, to: preview) { true }
        #expect(try preview.styles().instructions(for: .agent) == "Reviewed instruction")
        #expect(try preview.styles().rules == StyleSettings.defaults.rules)
        #expect(try preview.styles().rewrite(for: .agent).tone == .asSaid)
        #expect(try preview.dictionary() == ["Only in Preview"])
        #expect(!FileManager.default.fileExists(atPath: regular.devicesDirectory.path))
    }
}

@Test func staleOrInterruptedTransfersNeverOverwriteEdits() throws {
    try profiles { regular, preview in
        try preview.saveDictionary(["Trial"])
        let review = try PreviewTransfer.review(.intoDictate, from: preview, to: regular)
        let selected = Set(review.changes.map(\.id))
        try regular.saveDictionary(["Later"])
        #expect(throws: (any Error).self) { try review.commit(selected, from: preview, to: regular) { true } }
        #expect(try regular.dictionary() == ["Later"])
        let refreshed = try PreviewTransfer.review(.intoDictate, from: preview, to: regular)
        try preview.saveDictionary(["Changed"])
        #expect(throws: (any Error).self) { try refreshed.commit(selected, from: preview, to: regular) { true } }
        try regular.privateWrite("interrupted", name: "pending.json")
        #expect(throws: (any Error).self) { try PreviewTransfer.review(.intoPreview, from: regular, to: preview) }
        #expect(throws: (any Error).self) { try PreviewTransfer.review(.intoDictate, from: preview, to: regular) }
        #expect(try regular.privateRead(String.self, name: "pending.json") == "interrupted")
        #expect(try regular.dictionary() == ["Later"])
    }
}

@Test @MainActor func previewSwitchHonorsTheRestartGuard() {
    let model = DictationModel()
    model.editingConversation = true
    #expect(!model.beginSwitch())
    model.editingConversation = false
    #expect(model.beginSwitch())
    #expect(!model.beginSwitch())
}

@Test func previewRefusesLinksAndInvalidStoredRules() throws {
    try profiles { regular, preview in
        let link = preview.directory.appending(path: "styles.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: regular.stylesURL)
        #expect(throws: (any Error).self) { try PreviewTransfer.review(.intoDictate, from: preview, to: regular) }
        try FileManager.default.removeItem(at: link)
        try Data("invalid".utf8).write(to: preview.directory.appending(path: "personalization.json"))
        #expect(throws: (any Error).self) { try PreviewTransfer.review(.intoDictate, from: preview, to: regular) }
        #expect(!FileManager.default.fileExists(atPath: regular.devicesDirectory.path))
    }
}

@Test func openingPreviewRecoversAnInterruptedImportWithoutStartingSync() throws {
    try profiles { regular, preview in
        let before = try preview.profile()
        var after = before
        after.dictionary.append("Arrived")
        after.learned.accept(.writing(.casual))
        after.styles.instructions["Agent"] = "Finish this import"
        let device = UUID().uuidString
        var replica = ProfileReplica()
        try replica.capture(after, device: device)
        struct State: Encodable { let device: String; let replica: ProfileReplica }
        struct Pending: Encodable { let before, after: DeviceProfile; let state: State }
        let pending = Pending(before: before, after: after, state: State(device: device, replica: replica))
        try preview.privateWrite(pending, name: "pending.json")
        try preview.saveDictionary(after.dictionary) // The crash occurred after just the first file.
        let identity = Installation(id: Installation.previewID, personal: false)
        let reopened = try DictateStorage(directory: preview.directory, installation: identity)
        #expect(try reopened.profile() == after)
        #expect(try reopened.snapshot() == replica)
        #expect(!FileManager.default.fileExists(atPath: preview.devicesDirectory.appending(path: "pending.json").path))
        #expect(!FileManager.default.fileExists(atPath: preview.devicesDirectory.appending(path: "access.json").path))
        #expect(try PreviewTransfer.review(.intoDictate, from: reopened, to: regular).changes.count == 2)

        try preview.privateWrite(pending, name: "pending.json")
        try preview.saveDictionary(["Independent edit"])
        #expect(throws: (any Error).self) { try DictateStorage(directory: preview.directory, installation: identity) }
        #expect(try preview.dictionary() == ["Independent edit"])
        #expect(FileManager.default.fileExists(atPath: preview.devicesDirectory.appending(path: "pending.json").path))
    }
}
