import AppKit
import CoreGraphics
import OSLog

/// Watches the global keyboard stream for ⌘C pressed twice in quick succession.
///
/// We can't use Carbon `RegisterEventHotKey` for this — Carbon hotkeys are
/// exclusive, so registering ⌘C would prevent every other app from copying.
/// Instead we attach a *passive* `CGEventTap` on `.listenOnly`, which sees every
/// key event without consuming it.
///
/// Cost: requires Accessibility permission (or `Input Monitoring` on some
/// versions; on macOS 11+ Accessibility is enough for listen-only).
@MainActor
final class DoubleCopyDetector {

    private static let log = Logger(subsystem: "com.mydear.transly", category: "DoubleCopy")
    /// Window within which a second ⌘C counts as a "double". 400 ms is the same
    /// threshold DeepL's macOS app uses; matches the system double-click default.
    private let doubleWindow: TimeInterval = 0.4

    var onDoubleCopy: (() -> Void)?

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// Bare pointer to self for the C callback. We keep `self` alive for the
    /// lifetime of the tap; releasing is handled in `stop()`.
    private var selfRef: Unmanaged<DoubleCopyDetector>?
    private var lastCopyAt: TimeInterval = 0

    func start() {
        stop()
        guard PermissionsChecker.isAccessibilityGranted else {
            Self.log.warning("Cannot start DoubleCopyDetector: Accessibility not granted")
            return
        }

        let mask = (1 << CGEventType.keyDown.rawValue)
        let ref = Unmanaged.passRetained(self)
        selfRef = ref

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: doubleCopyTapCallback,
            userInfo: ref.toOpaque()
        ) else {
            Self.log.error("CGEvent.tapCreate failed — Accessibility likely revoked")
            ref.release()
            selfRef = nil
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.tap = tap
        self.runLoopSource = source
        Self.log.info("DoubleCopyDetector started")
    }

    func stop() {
        if let tap, let source = runLoopSource {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        selfRef?.release()
        selfRef = nil
    }

    deinit {
        if let tap, let source = runLoopSource {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        }
        selfRef?.release()
    }

    fileprivate func handlePotentialCopy() {
        let now = CACurrentMediaTime()
        if now - lastCopyAt <= doubleWindow {
            lastCopyAt = 0
            onDoubleCopy?()
        } else {
            lastCopyAt = now
        }
    }
}

/// C callback for the event tap. Routes ⌘C key-downs back into the Swift
/// detector. Runs on the main thread because we attached to the session tap on
/// the main runloop.
private let doubleCopyTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    // The tap may be disabled by the system (e.g. on permission revoke). The
    // event we receive in that case is just a notification; re-enabling is the
    // detector owner's job. We bail out early for anything that isn't a keyDown.
    guard type == .keyDown, let userInfo else { return Unmanaged.passUnretained(event) }

    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags
    // 0x08 == kVK_ANSI_C. Hardcoding to avoid pulling Carbon into this file.
    if keyCode == 0x08 && flags.contains(.maskCommand) && !flags.contains(.maskShift)
        && !flags.contains(.maskAlternate) && !flags.contains(.maskControl) {
        let detector = Unmanaged<DoubleCopyDetector>.fromOpaque(userInfo).takeUnretainedValue()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                detector.handlePotentialCopy()
            }
        }
    }
    return Unmanaged.passUnretained(event)
}
