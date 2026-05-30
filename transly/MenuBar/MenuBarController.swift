import AppKit
import Combine

/// Status-bar entry point for Transly. Shows a single template icon (a small
/// "T" glyph from SF Symbols for MVP) with a menu: open main window, settings,
/// quit.
///
/// `coordinator` publishes phase changes so the icon can reflect "loading" /
/// "translating" / "error" — for MVP we just toggle a subtitle in the menu.
@MainActor
final class MenuBarController {

    private weak var coordinator: TranslationCoordinator?
    private let statusItem: NSStatusItem
    private var subscriptions = Set<AnyCancellable>()
    private var statusMenuItem: NSMenuItem?

    var onShowMainWindow: (() -> Void)?
    var onShowSettings: (() -> Void)?
    var onQuit: (() -> Void)?

    init(coordinator: TranslationCoordinator) {
        self.coordinator = coordinator
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    }

    func install() {
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "Transly")
            image?.isTemplate = true
            button.image = image
        }

        let menu = NSMenu()
        let status = NSMenuItem(title: "Transly Ready", action: nil, keyEquivalent: "")
        status.isEnabled = false
        statusMenuItem = status
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Translate Window…",
                                action: #selector(showMain(_:)),
                                keyEquivalent: "t").configured { $0.target = self })
        menu.addItem(NSMenuItem(title: "Settings…",
                                action: #selector(showSettings(_:)),
                                keyEquivalent: ",").configured { $0.target = self })
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "About Transly",
                                action: #selector(about(_:)),
                                keyEquivalent: "").configured { $0.target = self })
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Transly",
                                action: #selector(quit(_:)),
                                keyEquivalent: "q").configured { $0.target = self })
        statusItem.menu = menu

        coordinator?.phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in self?.reflect(phase: phase) }
            .store(in: &subscriptions)
    }

    private func reflect(phase: TranslationCoordinator.Phase) {
        let title: String
        switch phase {
        case .idle:                       title = "Transly Ready"
        case .modelLoading(let p):        title = String(format: "Loading model · %.0f%%", p * 100)
        case .translating:                title = "Translating…"
        case .error(let msg):             title = "Error · \(msg)"
        }
        statusMenuItem?.title = title
    }

    @objc private func showMain(_ sender: Any?) { onShowMainWindow?() }
    @objc private func showSettings(_ sender: Any?) { onShowSettings?() }
    @objc private func quit(_ sender: Any?) { onQuit?() }
    @objc private func about(_ sender: Any?) {
        NSApp.setActivationPolicy(.regular)
        NSApp.orderFrontStandardAboutPanel(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private extension NSMenuItem {
    func configured(_ block: (NSMenuItem) -> Void) -> NSMenuItem {
        block(self); return self
    }
}
