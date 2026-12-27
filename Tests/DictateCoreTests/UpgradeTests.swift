import Foundation
import Testing
@testable import DictateCore

@Test func localBuildsKeepTheirOwnDataNamespace() {
    let standard = Installation(id: "com.mostlyhandy.dictate", personal: true)
    #expect(standard.service == "com.mostlyhandy.dictate")
    #expect(standard.supportPath == "Mostly Handy/Dictate")
    for id in [nil, "org.example.dictate"] {
        let source = Installation(id: id, personal: false)
        #expect(source.service == standard.service)
        #expect(source.supportPath == standard.supportPath)
    }
    let personal = Installation(id: "org.example.dictate", personal: true)
    #expect(personal.service == "org.example.dictate")
    #expect(personal.supportPath == "Dictate")
}

@Test @MainActor func reopeningPreservesLegacyHistoryPreferencesPairingAndRecordings() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try DictateStorage(directory: root)
    let sentence = #"{"id":"A6677092-A370-4941-9207-F74F5130FB43","date":"2026-01-01T00:00:00Z","raw":"test","text":"Test.","audioSeconds":1,"asrMs":70,"cleanupMs":400,"fallback":false}"#
    try Data(sentence.utf8).write(to: original.historyURL)
    let recording = root.appending(path: "Conversations/fixture.wav")
    try FileManager.default.createDirectory(at: recording.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0, 1, 2]).write(to: recording)
    let domain = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    defaults.set(true, forKey: "suggestSpellings")
    defaults.set(false, forKey: "cleanupEnabled")
    var access = DeviceAccess()
    access.hosting = true
    let id = UUID()
    access.peers = [.init(id: id, name: "Fixture", digest: Data(repeating: 0, count: 32))]
    try original.privateWrite(access, name: "access.json")
    let prior = try original.snapshot()

    let updated = try DictateStorage(directory: root)
    let manager = try DeviceSync(storage: updated)
    #expect(manager.hosting && manager.paired[id] == "Fixture")
    #expect(try updated.snapshot() == prior)
    #expect(try updated.history().first?.text == "Test.")
    #expect(try Data(contentsOf: recording) == Data([0, 1, 2]))
    let settings = DictateSettings(defaults: defaults)
    #expect(settings.suggestSpellings && !settings.cleanupEnabled)
}

@Test func versionOnePeerAndUnknownFuturePeer() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let local = try DictateStorage(directory: root)
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/v1-sync.json")
    let request = try JSONDecoder().decode(DeviceRequest.self, from: Data(contentsOf: fixture))
    guard case .sync(var replica) = request else { Issue.record("Missing sync request"); return }
    try local.saveDictionary(["Local"])
    let (current, reviews) = try local.integrate(replica)
    #expect(reviews.isEmpty)
    #expect(try Set(local.dictionary()) == ["Local", "Earlier"])
    #expect(current.version == 1)
    replica.version = 2
    #expect(throws: (any Error).self) { try local.integrate(replica) }
    #expect(try local.snapshot() == current)
    #expect(try Set(local.dictionary()) == ["Local", "Earlier"])
}
