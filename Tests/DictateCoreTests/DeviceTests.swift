import Foundation
import Testing
@testable import DictateCore

private func stores(_ body: (DictateStorage, DictateStorage) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(DictateStorage(directory: directory.appending(path: "one")), DictateStorage(directory: directory.appending(path: "two")))
}

@Test func profileOfflineUnionDeletionAndRestart() throws {
    try stores { air, mini in
        try air.saveDictionary(["Mac", "Camera"])
        try mini.saveDictionary(["Mac", "Project"])
        var rules = Personalization()
        rules.accept(.writing(.casual))
        try air.savePersonalization(rules)
        let original = try air.snapshot()
        let merged = try mini.integrate(original)
        #expect(merged.1.isEmpty)
        _ = try air.integrate(merged.0)
        #expect(try Set(air.dictionary()) == ["Mac", "Project", "Camera"])
        #expect(try mini.personalization() == rules)
        // Offline modifications on each Mac, including an external dictionary.txt edit.
        try "Mac\nProject\n".write(to: air.dictionaryURL, atomically: true, encoding: .utf8)
        try mini.saveDictionary(["Mac", "Camera", "Project", "Extra"])
        var styles = try mini.styles()
        styles.tone["Email"] = .professional
        try mini.saveStyles(styles)
        try mini.savePersonalization(Personalization())
        let restarted = try DictateStorage(directory: air.directory)
        let stale = try mini.snapshot()
        let update = try mini.integrate(restarted.snapshot())
        _ = try restarted.integrate(update.0)
        _ = try restarted.integrate(stale)
        _ = try restarted.integrate(original)
        #expect(try Set(restarted.dictionary()) == ["Mac", "Project", "Extra"])
        #expect(try restarted.personalization().rules.isEmpty)
        #expect(try restarted.styles().tone["Email"] == .professional)
        #expect(try restarted.snapshot() == restarted.snapshot())
    }
}

@Test func conflictingNamesAndRemoteInstructionsNeedAChoice() throws {
    try stores { air, mini in
        var a = Personalization(), b = Personalization()
        a.accept(.pronunciation(heard: "luminor", spelling: "Luminar", topic: .photography))
        b.accept(.pronunciation(heard: "luminor", spelling: "Luminur", topic: .photography))
        try air.savePersonalization(a)
        try mini.savePersonalization(b)
        let incoming = try mini.snapshot()
        let issues = try air.integrate(incoming).1
        #expect(issues.count == 1)
        #expect(try air.personalization() == a)
        let result = try air.integrate(incoming, choice: (#require(issues.first), false))
        #expect(result.1.isEmpty)
        _ = try mini.integrate(result.0)
        #expect(try mini.personalization() == a)
        var styles = try mini.styles()
        styles.instructions["Agent"] = "A custom instruction"
        try mini.saveStyles(styles)
        let edited = try mini.snapshot()
        let pending = try air.integrate(edited).1
        #expect(try air.styles().instructions(for: .agent).isEmpty)
        let accepted = try air.integrate(edited, choice: (#require(pending.first), true))
        #expect(try air.styles().instructions(for: .agent) == "A custom instruction")
        #expect(try mini.integrate(accepted.0).1.isEmpty)
    }
}

@Test func invalidProfileDoesNotReplaceLocalFiles() throws {
    try stores { air, mini in
        let local = try air.profile()
        var bad = local
        bad.dictionary.append("Word\nMore")
        #expect(throws: (any Error).self) { try air.restore(bad) }
        var replica = try mini.snapshot()
        replica.records.removeAll()
        #expect(throws: (any Error).self) { try air.integrate(replica) }
        replica = try mini.snapshot()
        replica.records["unexpected"] = .init(value: .term("Invalid"))
        #expect(throws: (any Error).self) { try air.integrate(replica) }
        #expect(try air.profile() == local)
        #expect(!FileManager.default.fileExists(atPath: air.devicesDirectory.path))
    }
}

@Test @MainActor func portableBackupContainsOnlyApprovedProfile() throws {
    try stores { air, mini in
        try air.saveDictionary(["UserName"])
        let manager = try DeviceSync(storage: air)
        #expect(!manager.hosting && !manager.available && manager.connectedHost == nil)
        let file = air.directory.appending(path: "export.json")
        try manager.exportProfile(to: file)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(Set(json.keys) == ["version", "dictionary", "learned", "styles"])
        let receiver = try DeviceSync(storage: mini)
        let original = try mini.profile()
        _ = try receiver.previewImport(file)
        try receiver.finishImport(confirmed: false)
        #expect(try mini.profile() == original)
        _ = try receiver.previewImport(file)
        try receiver.finishImport(confirmed: true)
        #expect(try mini.dictionary() == ["UserName"])
        #expect(try mini.privateRead(DeviceProfile.self, name: "previous-profile.json") == original)
    }
}

@Test func invitationsExpireAreSingleUseAndRevocable() throws {
    var access = DeviceAccess()
    let name = "computer.example.ts.net"
    let start = Date(timeIntervalSince1970: 123)
    #expect(throws: (any Error).self) { try access.invite(host: name) }
    access.hosting = true
    let link = try DeviceLink(access.invite(host: name, now: start))
    #expect(!access.allows(link.invitation, now: start.addingTimeInterval(300)))
    let secret = try access.redeem(link.invitation, name: "other", now: start)
    #expect(access.allows(secret))
    #expect(!access.allows(link.invitation, now: start))
    #expect(throws: (any Error).self) { try access.redeem(link.invitation, name: "other", now: start) }
    #expect(!String(decoding: try JSONEncoder().encode(access), as: UTF8.self).contains(secret))
    access.peers.removeAll()
    #expect(!access.allows(secret))
    for address in ["host.example.com", "localhost", "other@host.example.ts.net", name + "/path", name + ":443", name + ".evil"] {
        #expect(throws: (any Error).self) { try DeviceLink("dictate://pair/" + address + "#" + link.invitation) }
    }
}

@Test @MainActor func loopbackRejectsUnpairedRequestsBeforeDispatch() async throws {
    let listener = try DeviceListener()
    defer { listener.stop() }
    let token = try ChatGPTProtocol.randomValue()
    let port = try await listener.start()
    var count = 0
    listener.authorized = { $0 == token }
    listener.handler = { _, _ in count += 1; return .review }
    var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/dictate/v1")))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(DeviceRequest.pair("fixture"))
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    for (key, expected) in [(try ChatGPTProtocol.randomValue(), 403), (token, 200)] {
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == expected)
    }
    #expect(count == 1)
}

@Test func publicProfileIsNeutralAndLearningIsOptIn() throws {
    try stores { air, _ in
        let template = try CleanupPrompt().template + EditPrompt().template
        #expect(try air.dictionary() == ["macOS", "Wi-Fi", "USB-C"])
        for name in ["grey", "Aftershoot", "personal workspace"] {
            #expect(!template.contains(name))
            #expect(try !air.dictionary().contains(name))
        }
        let settings = DictateSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        #expect(!settings.suggestSpellings && !settings.readT3Replies)
    }
}

@Test func publisherExitsWhenParentPipeCloses() async throws {
    let pipe = Pipe()
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["10"]
    let supervisor = Task { try await Tailnet.supervise(child, input: pipe.fileHandleForReading) }
    for _ in 0..<100 where !child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    #expect(child.isRunning)
    try pipe.fileHandleForWriting.close()
    let code = try await supervisor.value
    #expect(code != 0)
    #expect(!child.isRunning)
}

@Test @MainActor func listenerStopNotifiesHostOnceAndSeparateFromAccessDenials() async throws {
    let listener = try DeviceListener()
    defer { listener.stop() }
    var stops = 0
    listener.onStop = { stops += 1 }
    listener.authorized = { _ in true }
    listener.handler = { _, _ in throw DeviceProfile.invalid }
    let port = try await listener.start()
    var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/dictate/v1")))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(DeviceRequest.pair("fixture"))
    request.setValue("Bearer " + (try ChatGPTProtocol.randomValue()), forHTTPHeaderField: "Authorization")
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let (_, response) = try await session.data(for: request)
    #expect((response as? HTTPURLResponse)?.statusCode == 503)
    listener.stop()
    listener.stop()
    #expect(stops == 1)
}

@Test func personalAliasesAreOnlyProtectedWhenConfigured() {
    let text = "Fix the Lightroom export after shoot."
    #expect(DictationQuality.risk(raw: text, reply: text) == nil)
    #expect(DictationQuality.risk(raw: text, reply: text, dictionary: ["Aftershoot"]) != nil)
}
