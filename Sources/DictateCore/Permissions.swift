import AppKit
import AVFoundation
@preconcurrency import ApplicationServices

public struct PermissionStatus: Equatable, Sendable {
    public enum Microphone: Sendable { case notDetermined, granted, denied }
    public var microphone: Microphone = .notDetermined
    public var accessibility = false
    public var ready: Bool { microphone == .granted && accessibility }
    public init() {}
}

@MainActor
public enum Permissions {
    public static func status() -> PermissionStatus {
        var status = PermissionStatus()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: status.microphone = .granted
        case .notDetermined: status.microphone = .notDetermined
        default: status.microphone = .denied
        }
        status.accessibility = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary)
        return status
    }
    public static func requestMicrophone() async {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        } else { openPane("Privacy_Microphone") }
    }
    public static func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        openPane("Privacy_Accessibility")
    }
    public static var systemAudioAllowed: Bool { CGPreflightScreenCaptureAccess() }
    public static func requestSystemAudio() {
        _ = CGRequestScreenCaptureAccess()
    }
    public static func openSystemAudioSettings() { openPane("Privacy_ScreenCapture") }
    public static func openKeyboardSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
    }
    private static func openPane(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
    public static var fnHasSystemAction: Bool {
        let value = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString)
        // Missing is a system default, not an explicit choice of Do Nothing.
        return (value as? NSNumber)?.intValue != 0
    }
}
