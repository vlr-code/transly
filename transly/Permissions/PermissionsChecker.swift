import AppKit
import ApplicationServices
import CoreGraphics
import OSLog

/// Permissions we care about in Transly.
///
/// **Accessibility** — needed to observe global ⌘C events via CGEventTap. Without it
/// the double-⌘C trigger cannot fire. (Carbon hotkeys do *not* need this permission,
/// they're owned by the OS — but ⌘C can't be a Carbon hotkey because that would
/// steal copy from every app.)
@MainActor
enum PermissionsChecker {

    private static let log = Logger(subsystem: "com.mydear.transly", category: "Permissions")

    static var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    static func promptAccessibilityIfNeeded() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(opts as CFDictionary)
        log.info("Accessibility prompt requested; trusted=\(self.isAccessibilityGranted, privacy: .public)")
    }

    static func openAccessibilitySettings() {
        promptAccessibilityIfNeeded()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
