// swift-tools-version: 6.2
import PackageDescription
import Foundation

// Swift 6.4 Command Line Tools omit TestingMacros on incremental Swift Build runs.
// Resolve the active toolchain, so this also works when Xcode is selected.
func testingPluginSettings() -> [SwiftSetting] {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    process.arguments = ["--find", "swiftc"]
    process.standardOutput = output
    guard (try? process.run()) != nil else { return [] }
    process.waitUntilExit()
    let compiler = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard process.terminationStatus == 0 else { return [] }
    let plugin = URL(fileURLWithPath: compiler).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "lib/swift/host/plugins/testing/libTestingMacros.dylib").path
    return FileManager.default.fileExists(atPath: plugin) ? [.unsafeFlags(["-load-plugin-library", plugin])] : []
}

let package = Package(
    name: "Dictate",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "DictateCore", targets: ["DictateCore"]),
        .executable(name: "Dictate", targets: ["Dictate"]),
    ],
    traits: [.trait(name: "OfficialUpdates")],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio",
                 revision: "0c0f113e8db4b862b19a99ce9fd7c9da73324f5f", traits: []),
    ],
    targets: [
        .binaryTarget(name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628"),
        // Bundle the originals directly. eval/ remains the single source of truth.
        .target(name: "DictateCore", dependencies: ["FluidAudio"], path: ".",
                exclude: ["README.md", "LICENSE", "THIRD_PARTY_NOTICES.md", "docs", "scripts", "Tests", "Sources/Dictate", "build", "Scratch", "Worktrees", "CHANGELOG.md",
                          "eval/private", "eval/record.ts",
                          "eval/quality.json", "eval/quality.ts", "eval/long-quality.txt"],
                sources: ["Sources/DictateCore"],
                resources: [.copy("eval/cleanup-prompt.md"), .copy("eval/edit-prompt.md"), .copy("eval/vocabulary.txt")]),
        .executableTarget(name: "Dictate", dependencies: [
            "DictateCore", .target(name: "Sparkle", condition: .when(traits: ["OfficialUpdates"])),
        ], linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"], .when(traits: ["OfficialUpdates"]))]),
        .testTarget(name: "DictateCoreTests", dependencies: ["DictateCore"], exclude: ["Fixtures"],
                    swiftSettings: testingPluginSettings()),
    ]
)
