import Cocoa
import OSLog

@main
enum TranslyMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        // Hold a strong reference so the delegate isn't released before the runloop starts.
        // NSApplication only holds it weakly.
        objc_setAssociatedObject(app, &TranslyMain.delegateKey, delegate, .OBJC_ASSOCIATION_RETAIN)
        app.delegate = delegate
        app.run()
    }
    private static var delegateKey: UInt8 = 0
}

final class AppDelegate: NSObject, NSApplicationDelegate {

    static let log = Logger(subsystem: "com.mydear.transly", category: "App")

    private var menuBarController: MenuBarController?
    private var coordinator: TranslationCoordinator?
    private var settingsWindowController: SettingsWindowController?
    private var onboardingWindowController: OnboardingWindowController?
    /// Single window for both hotkey-popup and main-window flows.
    private var translationWindowController: TranslationWindowController?

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // Even though we're LSUIElement (no Dock icon), once the user invokes
        // us via the hotkey we activate the app — and at that point macOS
        // routes ⌘C / ⌘V / ⌘X / ⌘A through `NSWindow.performKeyEquivalent`,
        // which walks `NSApp.mainMenu` to find a matching shortcut. Without a
        // main menu the lookup fails, AppKit dispatches to no responder, and
        // the user hears the system beep. Installing a minimal Edit menu
        // wires the standard text-editing shortcuts back up to the
        // first responder (i.e. our NSTextView in the source block).
        installMainMenu()

        let coordinator = TranslationCoordinator()
        self.coordinator = coordinator

        let translationWindow = TranslationWindowController(coordinator: coordinator)
        self.translationWindowController = translationWindow

        // Every translation result — whether triggered by the hotkey, double-⌘C,
        // or live typing in the window — routes to the same window. If it's
        // already visible, the controller refreshes in place; otherwise it
        // opens in hotkey mode near the cursor.
        //
        // `onTranslationStarted` fires immediately on hotkey/double-⌘C so the
        // window opens with a loading indicator instead of waiting for MLX.
        coordinator.onTranslationStarted = { [weak translationWindow] start in
            translationWindow?.beginTranslation(start)
        }
        coordinator.onTranslationReady = { [weak translationWindow] result in
            translationWindow?.presentTranslation(result)
        }

        let menuBar = MenuBarController(coordinator: coordinator)
        menuBar.onShowMainWindow = { [weak translationWindow] in translationWindow?.showFromMenu() }
        menuBar.onShowSettings   = { [weak self] in self?.showSettings() }
        menuBar.onQuit           = { NSApp.terminate(nil) }
        menuBar.install()
        self.menuBarController = menuBar

        coordinator.start()

        // Show onboarding once per install. `Settings.didCompleteOnboarding`
        // gets flipped to true the first time the user dismisses the window.
        if !Settings.shared.didCompleteOnboarding {
            DispatchQueue.main.async { [weak self] in
                self?.showOnboarding()
            }
        }
    }

    private func showOnboarding() {
        guard let coordinator else { return }
        if onboardingWindowController == nil {
            let oc = OnboardingWindowController(coordinator: coordinator)
            oc.onDismiss = { [weak self] in
                Settings.shared.didCompleteOnboarding = true
                self?.onboardingWindowController = nil
                // After "Get Started" → drop straight into the main
                // Translate Window so the user can immediately try the app.
                // Don't bounce activation policy to .accessory in between;
                // the translate window will keep us at .regular.
                self?.translationWindowController?.showFromMenu()
            }
            onboardingWindowController = oc
        }
        NSApp.setActivationPolicy(.regular)
        guard let win = onboardingWindowController?.window else { return }
        Self.centerOnActiveScreen(win)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    private func showSettings() {
        if settingsWindowController == nil, let coordinator {
            settingsWindowController = SettingsWindowController(coordinator: coordinator)
        }
        NSApp.setActivationPolicy(.regular)
        guard let win = settingsWindowController?.window else { return }
        Self.centerOnActiveScreen(win)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Main menu

    private func installMainMenu() {
        let main = NSMenu()

        // The first NSMenuItem at the top level is treated as the app menu by
        // AppKit, regardless of its title. Conventionally empty title.
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Transly",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…",
                        action: #selector(showSettingsFromMenu),
                        keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Transly",
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Transly",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        // Edit menu — this is the one that actually fixes ⌘V. Each item's
        // selector is the same one NSTextView responds to internally, so
        // `performKeyEquivalent` walks up to find the focused text view and
        // dispatches there.
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo",
                         action: Selector(("undo:")),
                         keyEquivalent: "z")
        let redo = NSMenuItem(title: "Redo",
                              action: Selector(("redo:")),
                              keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut",
                         action: #selector(NSText.cut(_:)),
                         keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy",
                         action: #selector(NSText.copy(_:)),
                         keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste",
                         action: #selector(NSText.paste(_:)),
                         keyEquivalent: "v")
        let pasteMatch = NSMenuItem(title: "Paste and Match Style",
                                    action: NSSelectorFromString("pasteAsPlainText:"),
                                    keyEquivalent: "V")
        pasteMatch.keyEquivalentModifierMask = [.command, .shift, .option]
        editMenu.addItem(pasteMatch)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Select All",
                         action: #selector(NSText.selectAll(_:)),
                         keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    @objc private func showSettingsFromMenu() { showSettings() }

    private static func centerOnActiveScreen(_ window: NSWindow) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { window.center(); return }
        let size = window.frame.size
        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2
        )
        window.setFrameOrigin(origin)
    }
}
