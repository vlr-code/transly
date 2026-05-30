import AppKit
import Combine

/// NSPanel subclass tuned for the Transly window. The key bits:
///   • `canBecomeKey = true` — the panel becomes key when the user clicks
///     into the source text view (needed for ⌘V / typing / undo to work).
///   • `canBecomeMain = false` — it's not a document window; we don't want
///     the system listing it in "Window → …" menus.
///   • `cancelOperation` — handles Esc when the panel is the key window
///     (the global key monitor only sees keys destined for *other* apps).
final class TranslationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// One window, one HUD, two open-modes. There is no separate "popup" — the
/// hotkey just opens or refreshes this same window. The size and positioning
/// differ between modes:
///
///   • **hotkey** — compact (640×420), anchored near the cursor, floating level
///   • **menu**   — larger  (720×540), centered, normal level
///
/// If the window is already visible when a trigger fires, we **never** reopen.
/// We just push the new clipboard/translation content into the existing HUD,
/// preserving the user's current size & position. That's the whole point of
/// it being one window.
@MainActor
final class TranslationWindowController: NSWindowController, NSWindowDelegate {

    private static let hotkeySize = NSSize(width: 640, height: 420)
    private static let menuSize   = NSSize(width: 720, height: 540)
    private static let minSize    = NSSize(width: 560, height: 380)

    /// Sum of all vertical paddings + gaps + header + actions row that surround
    /// the source/target blocks. The block height in our layout is:
    ///   `(contentHeight - fixedVerticalOverhead) / 2`
    /// because source and target have an equal-height constraint.
    /// Breakdown:
    ///   2 × panelPadding (28)      = 56
    ///   trafficLightClearance      = 14
    ///   header (avatar height)     = 56
    ///   gap header → source        = 22
    ///   gap source → target        = 14
    ///   gap target → actions       = 16
    ///   action button height       = 44
    ///                                = 222
    private static let fixedVerticalOverhead: CGFloat = 222

    private let coordinator: TranslationCoordinator
    private var hud: TranslationHUDView!
    private var debounceWorkItem: DispatchWorkItem?
    private var clickAwayMonitor: Any?
    private var keyMonitor: Any?
    private var settingsSubscription: AnyCancellable?
    /// The app that owned the keyboard focus when we last opened the window
    /// from the hotkey path. We re-activate it on dismiss so the user is back
    /// where they started (DeepL / Raycast pattern). Captured *before* we
    /// call `NSApp.activate`, otherwise we'd just see ourselves.
    private var previousFrontmostApp: NSRunningApplication?

    private var alternativesPopover: NSPopover?
    private var alternativesController: AlternativesPopoverController?
    /// Snapshot of the selected range at the moment we requested
    /// alternatives — used so the model's slow reply lands in the right
    /// place even if the user moves the cursor while it thinks.
    private var alternativesSnapshotRange: NSRange?
    private var alternativesSnapshotPhrase: String = ""

    init(coordinator: TranslationCoordinator) {
        self.coordinator = coordinator
        // Standard NSPanel — we *want* the app to activate on click so ⌘V and
        // other system shortcuts route to us. (Earlier attempts at
        // `.nonactivatingPanel` failed: macOS routes keyboard shortcuts to
        // the frontmost app, and a non-activating panel never makes its app
        // frontmost, so ⌘V went to Safari instead of our text view.)
        let window = TranslationPanel(
            contentRect: NSRect(origin: .zero, size: Self.menuSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable,
                        .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Transly"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.minSize = Self.minSize
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.appearance = NSAppearance(named: .darkAqua)
        super.init(window: window)
        window.delegate = self
        window.onCancel = { [weak self] in self?.dismissAndRestoreFocus() }
        buildLayout()
        repositionTrafficLights()
    }

    /// Nudge the close / minimize / zoom buttons 5pt right (and a touch down)
    /// so they don't look pressed against the left edge of our HUD chrome.
    /// AppKit doesn't expose direct positioning, so we move the standard
    /// buttons by frame — called after window construction and after each
    /// resize (the system re-lays them out on resize).
    private func repositionTrafficLights() {
        guard let window else { return }
        let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let buttons = kinds.compactMap { window.standardWindowButton($0) }
        guard let first = buttons.first else { return }
        // Standard spacing between the three glyphs is the gap that AppKit
        // already set up — we just shift their origin.
        let dx: CGFloat = 5
        let dy: CGFloat = -2   // a hair lower so they sit centred in our extra top inset
        for btn in buttons {
            var f = btn.frame
            f.origin.x += dx
            f.origin.y += dy
            btn.frame = f
        }
        _ = first
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Public entry points

    /// Called the *moment* a hotkey-triggered translation starts. Opens the
    /// window immediately with the source text + a loading indicator so the
    /// user gets feedback even if the model takes a beat to respond.
    ///
    /// On first open we size the window tall enough to show the full source
    /// text (capped at 80 % of the screen) — long pastes shouldn't open into
    /// a tiny 420pt panel that hides the prompt the user just copied. When
    /// the window is already visible we leave its frame alone (the user may
    /// have resized or repositioned it intentionally).
    func beginTranslation(_ start: TranslationCoordinator.TranslationStart) {
        guard let window else { return }
        hud.sourceText = start.originalText
        hud.setLanguages(
            sourceCode: displayCode(for: start.sourceLanguageCode),
            targetCode: displayCode(for: start.targetLanguageCode)
        )
        // Hotkey path means we know which app to paste back into — surface
        // the "Replace selection" action.
        hud.setReplaceSelectionAvailable(true)
        hud.setThinking(true, clearTarget: true, deferDisplay: false)

        if window.isVisible {
            window.orderFrontRegardless()
            return
        }
        captureFrontmostAppForLaterRestore()
        configureForHotkeyMode(sourceText: start.originalText)
        positionNearCursor()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        installTransientDismissMonitors()
    }

    /// Called when a translation completes. Drops the loading indicator and
    /// fills in the target. Auto-copies to the clipboard **only** when the
    /// translation was started by the hotkey path — that's the DeepL-style
    /// "I copied it, now translate and replace with translation" flow. For
    /// live-typing in the window we leave the user's clipboard alone, so a
    /// ⌘V to paste their next batch of source isn't blocked by us having
    /// just overwritten the clipboard with the previous translation.
    func presentTranslation(_ result: TranslationCoordinator.TranslationResult) {
        guard let window else { return }
        let alreadyShown = window.isVisible
        applyContent(result: result)
        hud.setThinking(false)

        if result.shouldAutoCopy {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(result.translatedText, forType: .string)
        }

        if alreadyShown {
            window.orderFrontRegardless()
            return
        }
        captureFrontmostAppForLaterRestore()
        configureForHotkeyMode(sourceText: result.originalText)
        positionNearCursor()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        installTransientDismissMonitors()
    }

    /// Called when the user picks "Translate Window…" in the menu. If already
    /// visible, just bring forward (don't disrupt size/position). Otherwise
    /// open in menu mode (larger, centered).
    func showFromMenu() {
        guard let window else { return }
        if window.isVisible {
            NSApp.setActivationPolicy(.regular)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // No "previous app" context when opened from the menu — paste-back
        // would have nowhere to land, so hide the action.
        hud.setReplaceSelectionAvailable(false)
        configureForMenuMode()
        NSApp.setActivationPolicy(.regular)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Window chrome modes

    private func configureForHotkeyMode(sourceText: String = "") {
        guard let window else { return }
        window.level = .floating
        let height = contentHeightFitting(sourceText: sourceText, on: window.screen)
        window.setContentSize(NSSize(width: Self.hotkeySize.width, height: height))
    }

    /// Compute a content height that fits `sourceText` in the source block
    /// without scrolling — up to 80 % of the active screen's visible height.
    /// Empty strings (or `nil` screen) fall back to the default 420 pt.
    private func contentHeightFitting(sourceText: String, on screen: NSScreen?) -> CGFloat {
        let trimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Self.hotkeySize.height }

        // Text rendering width inside the source block at the default 640pt
        // panel: 640 − 56 (panel padding) − 32 (block padding, both sides) − 14
        // (text inset past the left rule) ≈ 538pt.
        let textWidth: CGFloat = Self.hotkeySize.width - 56 - 32 - 14
        let fontSize = CGFloat(Settings.shared.fontSize)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let attr = NSAttributedString(string: trimmed, attributes: [.font: font])
        let textRect = attr.boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        // Block height = text height + 18pt padding top + 18pt bottom.
        let neededBlockHeight = max(80, ceil(textRect.height) + 36)
        // Window content height when source==target height (our equal-height
        // constraint) is overhead + 2 × block.
        let desired = Self.fixedVerticalOverhead + 2 * neededBlockHeight
        let maxAllowed = (screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        return min(max(desired, Self.hotkeySize.height), maxAllowed * 0.80)
    }

    private func configureForMenuMode() {
        guard let window else { return }
        window.level = .normal
        window.setContentSize(Self.menuSize)
    }

    private func positionNearCursor() {
        guard let window else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        else { return }
        let visible = screen.visibleFrame
        var origin = NSPoint(x: mouse.x + 16, y: mouse.y - window.frame.height - 16)
        if origin.x + window.frame.width > visible.maxX {
            origin.x = visible.maxX - window.frame.width - 12
        }
        if origin.y < visible.minY { origin.y = mouse.y + 16 }
        if origin.x < visible.minX { origin.x = visible.minX + 12 }
        window.setFrameOrigin(origin)
    }

    // MARK: - HUD content

    /// Apply a finished translation result to the HUD. **We deliberately do
    /// not touch `hud.sourceText`** — the source is owned either by
    /// `beginTranslation` (hotkey path, fired the moment the trigger
    /// happens) or by the user's keystrokes (live typing in the window).
    /// Either way, by the time we get here it's already authoritative.
    /// Writing `result.originalText` back into the source would *stomp* on
    /// any characters the user typed during the time the engine was busy.
    private func applyContent(result: TranslationCoordinator.TranslationResult) {
        hud.targetText = result.translatedText
        hud.setLanguages(
            sourceCode: displayCode(for: result.sourceLanguageCode),
            targetCode: displayCode(for: result.targetLanguageCode)
        )
    }

    private func buildLayout() {
        guard let window, let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.clear.cgColor

        let hud = TranslationHUDView(mode: .window)
        hud.translatesAutoresizingMaskIntoConstraints = false
        hud.setLanguages(
            sourceCode: displayCode(for: Settings.shared.sourceLanguage),
            targetCode: displayCode(for: Settings.shared.targetLanguage)
        )
        hud.setHotkeyLabel("⌥ C ×2")
        hud.onCopyTranslation = { [weak self] in self?.copyTranslation() }
        hud.onReplaceSelection = { [weak self] in self?.replaceSelectionInSourceApp() }
        hud.onSourceLanguageTapped = { [weak self] in self?.pickLanguage(slot: .source) }
        hud.onTargetLanguageTapped = { [weak self] in self?.pickLanguage(slot: .target) }
        hud.onSwapLanguages = { [weak self] in self?.swapLanguages() }
        hud.onSourceTextChanged = { [weak self] text in self?.scheduleTranslate(text: text) }
        hud.onTargetSelectionStable = { [weak self] phrase in self?.showAlternatives(for: phrase) }
        self.hud = hud

        content.addSubview(hud)
        NSLayoutConstraint.activate([
            hud.topAnchor.constraint(equalTo: content.topAnchor),
            hud.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            hud.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            hud.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])

        // Live-update fonts when the user changes the size in Settings.
        settingsSubscription = Settings.shared.didChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.hud.applyFontSize(Settings.shared.fontSize)
            }
    }

    // MARK: - Languages

    private enum LanguageSlot { case source, target }

    private func pickLanguage(slot: LanguageSlot) {
        let menu = NSMenu()
        let options = slot == .source ? LanguageCatalog.popular : LanguageCatalog.targetable
        for lang in options {
            let item = NSMenuItem(title: lang.displayName,
                                  action: #selector(languageMenuPicked(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = ["slot": slot == .source ? "source" : "target",
                                      "code": lang.code]
            menu.addItem(item)
        }
        let mouse = NSEvent.mouseLocation
        let local = window?.convertPoint(fromScreen: mouse) ?? .zero
        menu.popUp(positioning: nil, at: local, in: window?.contentView)
    }

    /// Swap source and target languages (and their text content) in place,
    /// then re-translate. DeepL-style: clicking the arrow between the two
    /// pills flips the translation direction.
    ///
    /// Edge case: when source is "auto" we silently no-op — auto has no
    /// concrete language to flip into target.
    private func swapLanguages() {
        let oldSource = Settings.shared.sourceLanguage
        let oldTarget = Settings.shared.targetLanguage
        guard oldSource != "auto" else { return }

        Settings.shared.sourceLanguage = oldTarget
        Settings.shared.targetLanguage = oldSource

        // Swap the visible texts too — the user's existing translation is a
        // valid source for the new direction, and the prior source becomes
        // the target (which we'll then immediately re-translate to refresh
        // in case it's stale).
        let prevSource = hud.sourceText
        let prevTarget = hud.targetText
        hud.sourceText = prevTarget
        hud.targetText = prevSource

        hud.setLanguages(
            sourceCode: displayCode(for: Settings.shared.sourceLanguage),
            targetCode: displayCode(for: Settings.shared.targetLanguage)
        )

        // Kick off a fresh translation in the new direction. If the new
        // source is empty, scheduleTranslate is a no-op.
        scheduleTranslate(text: hud.sourceText)
    }

    @objc private func languageMenuPicked(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let slot = info["slot"], let code = info["code"] else { return }
        if slot == "source" {
            Settings.shared.sourceLanguage = code
        } else {
            Settings.shared.targetLanguage = code
        }
        hud.setLanguages(
            sourceCode: displayCode(for: Settings.shared.sourceLanguage),
            targetCode: displayCode(for: Settings.shared.targetLanguage)
        )
        scheduleTranslate(text: hud.sourceText)
    }

    // MARK: - Translate

    private func scheduleTranslate(text: String) {
        debounceWorkItem?.cancel()
        // Empty source — clear any lingering "thinking" indicator and bail.
        // (`coordinator.translate` would otherwise return early without ever
        //  emitting a result, leaving the dim + spinner stuck on screen.)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            hud.setThinking(false)
            return
        }
        // While the user is still typing, signal that a refreshed translation
        // is on the way: the existing target dims and the same big "thinking"
        // indicator appears as in the hotkey path. `deferDisplay: true` waits
        // 200 ms — fast translations finish before any chrome flickers.
        hud.setThinking(true, clearTarget: false, deferDisplay: true)
        let work = DispatchWorkItem { [weak self] in
            Task { [weak self] in await self?.coordinator.translate(text: text) }
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func copyTranslation() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(hud.targetText, forType: .string)
    }

    /// DeepL-style "Replace selection": put the translation on the clipboard,
    /// flip focus back to the app the user invoked us from, then synthesise
    /// a ⌘V keystroke so the translation lands right on top of whatever was
    /// originally selected.
    ///
    /// Prerequisites:
    ///   * `previousFrontmostApp` is set — i.e. we were opened from the
    ///     hotkey, not from the menu (the button hides itself otherwise).
    ///   * Accessibility permission — same one the double-⌘C detector
    ///     already needs to function, so the user has typically already
    ///     granted it by the time they see this button.
    private func replaceSelectionInSourceApp() {
        guard let prev = previousFrontmostApp else { return }
        // Make sure the translation is on the pasteboard. Auto-copy already
        // handles this for the hotkey path, but doing it again is cheap and
        // guards against the user clearing the clipboard between translation
        // and clicking "Replace".
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(hud.targetText, forType: .string)

        // Close our window FIRST so we're not visually in the way, then
        // flip focus back to the source app, then post the keystroke once
        // the focus transition has settled. 150 ms is enough for AppKit /
        // most apps to reclaim first-responder status.
        clearMonitors()
        window?.orderOut(nil)
        prev.activate(options: [])
        previousFrontmostApp = nil

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            Self.postCommandV()
        }
    }

    /// Synthesise a ⌘V key chord. The frontmost app sees the same sequence
    /// the user would have triggered themselves, so any text view, search
    /// bar, or input that accepts paste will accept this too.
    private static func postCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        let vKeyCode: CGKeyCode = 0x09   // kVK_ANSI_V
        if let down = CGEvent(keyboardEventSource: source,
                              virtualKey: vKeyCode, keyDown: true) {
            down.flags = .maskCommand
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: source,
                            virtualKey: vKeyCode, keyDown: false) {
            up.flags = .maskCommand
            up.post(tap: .cghidEventTap)
        }
    }

    private func displayCode(for code: String) -> String {
        code == "auto" ? "AUTO" : code.uppercased()
    }

    // MARK: - Transient mode dismiss monitors

    /// Set up Esc-anywhere dismissal for hotkey-opened panels. We use a
    /// *global* monitor because, even though we just activated the app, the
    /// user might immediately ⌘Tab back to the source app — we still want
    /// Esc in *that* app to close our popup. The `cancelOperation` override
    /// on `TranslationPanel` covers the same path when we're the key app.
    private func installTransientDismissMonitors() {
        clearMonitors()
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 {   // Esc
                MainActor.assumeIsolated { self?.dismissAndRestoreFocus() }
            }
        }
    }

    private func clearMonitors() {
        if let m = clickAwayMonitor { NSEvent.removeMonitor(m); clickAwayMonitor = nil }
        if let m = keyMonitor       { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    /// Snapshot the currently-frontmost app before we activate ourselves, so
    /// we can flip focus back when the popup is dismissed. Skips itself —
    /// no point "restoring" focus to Transly. If the user opened the panel
    /// from inside Transly somehow we just leave the snapshot empty.
    private func captureFrontmostAppForLaterRestore() {
        let current = NSWorkspace.shared.frontmostApplication
        if current?.bundleIdentifier == Bundle.main.bundleIdentifier {
            previousFrontmostApp = nil
        } else {
            previousFrontmostApp = current
        }
    }

    /// Close the panel and (if we were opened from another app) flick focus
    /// back to it. The user is left in the exact context they triggered us
    /// from — same window, same selection, same caret.
    private func dismissAndRestoreFocus() {
        clearMonitors()
        window?.orderOut(nil)
        if let prev = previousFrontmostApp {
            prev.activate(options: [])
            previousFrontmostApp = nil
        }
    }

    // MARK: - Alternatives popover

    private func showAlternatives(for phrase: String) {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 1 else { return }
        // Cap the source phrase length — alternatives only really make sense
        // for a word or short phrase. Bigger selections probably mean the
        // user is just reading.
        guard trimmed.count <= 80 else { return }

        let range = hud.targetSelectedRange
        guard range.length > 0 else { return }
        alternativesSnapshotRange = range
        alternativesSnapshotPhrase = trimmed

        let controller = AlternativesPopoverController()
        controller.configure(phrase: trimmed)
        controller.onPick = { [weak self] alt in self?.applyAlternative(alt) }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: 320, height: 110)

        alternativesController?.view.window?.close()
        alternativesPopover = popover
        alternativesController = controller

        controller.showLoading()

        // Anchor relative to the selection rect inside the target text view.
        let anchorRect = selectionRectInTargetView(for: range)
        popover.show(relativeTo: anchorRect,
                     of: hud.targetView,
                     preferredEdge: .maxY)

        let fullTarget = hud.targetText
        let originalSource = hud.sourceText
        Task { [weak self] in
            guard let self else { return }
            let list = await self.coordinator.suggestAlternatives(
                for: trimmed,
                inFullTranslation: fullTarget,
                originalSource: originalSource
            )
            await MainActor.run {
                // Bail if the user closed the popover or switched contexts.
                guard self.alternativesController === controller else { return }
                if list.isEmpty {
                    controller.showError("No alternatives suggested.")
                } else {
                    controller.showAlternatives(list)
                }
            }
        }
    }

    private func applyAlternative(_ alternative: String) {
        guard let originalRange = alternativesSnapshotRange else { return }
        let tv = hud.targetView
        let current = tv.string as NSString

        // The cached range might no longer be valid (user could have typed
        // into the target while the popover was open). Defend against it.
        guard NSMaxRange(originalRange) <= current.length else {
            dismissAlternatives()
            return
        }
        // Only swap if what's at that range still matches the phrase we
        // showed alternatives for — keeps drive-by edits safe.
        let nowAtRange = current.substring(with: originalRange)
        guard nowAtRange == alternativesSnapshotPhrase else {
            dismissAlternatives()
            return
        }

        // Make the text view first-responder so undo registration latches
        // onto its undo manager. Then drive the replacement through the
        // standard delegate-aware NSText edit cycle plus a direct
        // textStorage write — belt-and-braces because some appearance / key
        // states make `shouldChangeText` flat-out return false.
        if let win = tv.window, win.firstResponder !== tv {
            win.makeFirstResponder(tv)
        }
        let altNS = alternative as NSString
        let shouldChange = tv.shouldChangeText(in: originalRange, replacementString: alternative)
        tv.textStorage?.beginEditing()
        tv.textStorage?.replaceCharacters(in: originalRange, with: alternative)
        tv.textStorage?.endEditing()
        if shouldChange { tv.didChangeText() }
        // Collapse the selection to a zero-length caret at the end of the
        // just-inserted text. If we instead re-selected the replacement
        // (length > 0), the HUD's selection debounce would fire 350 ms
        // later and reopen this very popover for the new selection —
        // pretty bad UX. Caret only is invisible to the debounce guard.
        let caretLocation = originalRange.location + altNS.length
        tv.setSelectedRange(NSRange(location: caretLocation, length: 0))
        dismissAlternatives()
    }

    private func dismissAlternatives() {
        alternativesPopover?.close()
        alternativesPopover = nil
        alternativesController = nil
        alternativesSnapshotRange = nil
        alternativesSnapshotPhrase = ""
    }

    /// Convert a target-text character range into a rectangle in the target
    /// view's coordinate space so the popover can attach to it.
    private func selectionRectInTargetView(for range: NSRange) -> NSRect {
        let tv = hud.targetView
        guard let lm = tv.layoutManager, let tc = tv.textContainer else {
            return tv.bounds
        }
        var actual = NSRange()
        let glyphRange = lm.glyphRange(forCharacterRange: range,
                                        actualCharacterRange: &actual)
        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        let inset = tv.textContainerInset
        return NSRect(
            x: rect.origin.x + inset.width,
            y: rect.origin.y + inset.height,
            width: max(rect.width, 4),
            height: max(rect.height, 4)
        )
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        clearMonitors()
        dismissAlternatives()
        NSApp.setActivationPolicy(.accessory)
    }

    func windowDidResize(_ notification: Notification) {
        // AppKit relays out the traffic lights on resize; re-apply our offset.
        repositionTrafficLights()
    }
}
