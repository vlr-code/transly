import AppKit
import Combine

/// Settings window. Paper-styled, scrollable, with the model list inline (same
/// shape Dictly uses — no separate "manage" window).
///
/// Sections, top to bottom:
///   • Models (scrollable list of `TranslationModelRowView` cards)
///   • Translation (mirror, target language, popup source)
///   • Appearance (font size)
///   • Triggers (double-⌘C toggle, manual hotkey)
///   • Permissions (Accessibility status + open button)
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {

    private let coordinator: TranslationCoordinator

    private let mirrorPopup          = NSPopUpButton()
    private let targetLanguagePopup  = NSPopUpButton()
    private let sourceModePopup      = NSPopUpButton()
    private let doubleCopyCheckbox    = NSButton(checkboxWithTitle: "Translate on double ⌘C",
                                                  target: nil, action: nil)
    private let manualHotkeyCheckbox  = NSButton(checkboxWithTitle: "Translate on manual hotkey",
                                                  target: nil, action: nil)
    private let hotkeyRecorder       = HotkeyRecorderControl(combo: Settings.shared.hotkey)
    private let accessibilityStatus  = NSTextField(labelWithString: "")
    private let fontSizeSlider       = NSSlider(value: 17, minValue: 12, maxValue: 28,
                                                target: nil, action: nil)
    private let fontSizeValueLabel   = NSTextField(labelWithString: "17 pt")

    private let modelsListStack      = NSStackView()
    private let modelsHeaderLabel    = NSTextField(labelWithString: "")
    private let reloadCatalogButton  = NSButton(title: "", target: nil, action: nil)
    private let reloadSpinner        = NSProgressIndicator()
    private var modelRows: [String: TranslationModelRowView] = [:]

    private var subscriptions = Set<AnyCancellable>()

    init(coordinator: TranslationCoordinator) {
        self.coordinator = coordinator
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Transly · Settings"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = DesignTokens.paper
        window.appearance = NSAppearance(named: .aqua)
        window.minSize = NSSize(width: 560, height: 480)
        super.init(window: window)
        window.delegate = self
        buildLayout()
        reflectSettings()
        bindCatalogAndDownloader()
        rebuildModelRows(TranslationModelCatalogService.shared.models.value)
        refreshAllRowStates()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Layout

    private func buildLayout() {
        guard let window, let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = DesignTokens.paper.cgColor

        // Outer scroll so the long card stack always fits.
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let documentView = NSView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = documentView

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 28, bottom: 28, right: 28)
        stack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(stack)

        let modelsCard = makeModelsCard()
        stack.addArrangedSubview(modelsCard)

        let translationCard = makeCard(title: "Translation", rows: [
            makeRow(title: "Download mirror", control: mirrorPopup,
                    help: "Switch to hf-mirror.com if huggingface.co is blocked or unreliable on your network."),
            makeRow(title: "Target language", control: targetLanguagePopup,
                    help: "Default target for double-⌘C popup."),
            makeRow(title: "Popup source",    control: sourceModePopup,
                    help: "Read clipboard contents, or grab the current selection.")
        ])
        stack.addArrangedSubview(translationCard)

        // Appearance card — currently just font size for the HUD blocks.
        fontSizeSlider.target = self
        fontSizeSlider.action = #selector(fontSizeChanged(_:))
        fontSizeSlider.allowsTickMarkValuesOnly = true
        fontSizeSlider.numberOfTickMarks = 17       // 12…28 inclusive
        fontSizeSlider.translatesAutoresizingMaskIntoConstraints = false
        let sliderRow = NSStackView(views: [fontSizeSlider, fontSizeValueLabel])
        sliderRow.orientation = .horizontal
        sliderRow.spacing = 12
        sliderRow.alignment = .centerY
        fontSizeValueLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        fontSizeValueLabel.textColor = DesignTokens.ink
        fontSizeValueLabel.setContentHuggingPriority(.required, for: .horizontal)
        fontSizeSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let appearanceCard = makeCard(title: "Appearance", rows: [
            makeRow(title: "Text size", control: sliderRow,
                    help: "Same size for source and target blocks. 17pt is the default.")
        ])
        stack.addArrangedSubview(appearanceCard)

        // Trigger card.
        doubleCopyCheckbox.target = self
        doubleCopyCheckbox.action = #selector(doubleCopyToggled(_:))

        manualHotkeyCheckbox.target = self
        manualHotkeyCheckbox.action = #selector(manualHotkeyToggled(_:))

        hotkeyRecorder.onChange = { [weak self] combo in
            Settings.shared.hotkey = combo
            self?.coordinator.applySettingsChanged()
        }
        let manualHotkeyRow = NSStackView(views: [
            captionLabel("Hotkey"),
            hotkeyRecorder
        ])
        manualHotkeyRow.spacing = 8
        manualHotkeyRow.alignment = .centerY

        let triggerCard = makeCard(title: "Triggers", rows: [
            doubleCopyCheckbox,
            manualHotkeyCheckbox,
            manualHotkeyRow,
            helpLabel("Double ⌘C requires Accessibility permission. The manual hotkey is optional — click Record and press your shortcut (regular combos like ⌥⌘T, or modifier-only like Fn / right ⌥). Esc cancels recording.")
        ])
        stack.addArrangedSubview(triggerCard)

        // Permissions card.
        let permRow = NSStackView(views: [
            accessibilityStatus,
            NSButton(title: "Open Accessibility…",
                     target: self,
                     action: #selector(openAccessibility(_:)))
        ])
        permRow.spacing = 12
        let permCard = makeCard(title: "Permissions", rows: [permRow])
        stack.addArrangedSubview(permCard)

        mirrorPopup.target = self
        mirrorPopup.action = #selector(mirrorChanged(_:))
        targetLanguagePopup.target = self
        targetLanguagePopup.action = #selector(targetLanguageChanged(_:))
        sourceModePopup.target = self
        sourceModePopup.action = #selector(sourceModeChanged(_:))

        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            documentView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),

            stack.topAnchor.constraint(equalTo: documentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),

            modelsCard.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -56),
            translationCard.widthAnchor.constraint(equalTo: modelsCard.widthAnchor),
            appearanceCard.widthAnchor.constraint(equalTo: modelsCard.widthAnchor),
            triggerCard.widthAnchor.constraint(equalTo: modelsCard.widthAnchor),
            permCard.widthAnchor.constraint(equalTo: modelsCard.widthAnchor)
        ])
    }

    // MARK: - Models card (inline, like Dictly)

    private func makeModelsCard() -> NSView {
        let card = NSView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.backgroundColor = DesignTokens.paperDeep.cgColor
        card.layer?.cornerRadius = DesignTokens.radius
        card.layer?.cornerCurve = .continuous
        card.layer?.borderWidth = 1
        card.layer?.borderColor = DesignTokens.paperBorder.cgColor

        modelsHeaderLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        modelsHeaderLabel.textColor = DesignTokens.ink
        modelsHeaderLabel.stringValue = "Models"

        // Reload-catalog button + spinner (refetches the live HF list).
        reloadSpinner.style = .spinning
        reloadSpinner.controlSize = .small
        reloadSpinner.isDisplayedWhenStopped = false
        reloadCatalogButton.image = NSImage(systemSymbolName: "arrow.clockwise",
                                            accessibilityDescription: "Refresh model catalog")
        reloadCatalogButton.bezelStyle = .regularSquare
        reloadCatalogButton.isBordered = false
        reloadCatalogButton.contentTintColor = DesignTokens.inkMute
        reloadCatalogButton.toolTip = "Refresh model list from HuggingFace"
        reloadCatalogButton.target = self
        reloadCatalogButton.action = #selector(refreshCatalog(_:))
        reloadCatalogButton.translatesAutoresizingMaskIntoConstraints = false
        reloadCatalogButton.widthAnchor.constraint(equalToConstant: 22).isActive = true
        reloadCatalogButton.heightAnchor.constraint(equalToConstant: 22).isActive = true

        let headerSpacer = NSView()
        let header = NSStackView(views: [
            modelsHeaderLabel, headerSpacer, reloadSpinner, reloadCatalogButton
        ])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let helper = NSTextField(wrappingLabelWithString:
            "Curated picks are first; everything else is fetched live from mlx-community on HuggingFace. " +
            "Models are downloaded once and cached in your Documents folder.")
        helper.font = .systemFont(ofSize: 11)
        helper.textColor = DesignTokens.inkMute
        helper.preferredMaxLayoutWidth = 540

        // List container — inset paperDeep with internal scroll. Fixed height
        // (~340pt) so the outer settings stack doesn't grow unbounded when
        // the catalog has many entries.
        modelsListStack.orientation = .vertical
        modelsListStack.alignment = .leading
        modelsListStack.spacing = 10
        modelsListStack.translatesAutoresizingMaskIntoConstraints = false
        modelsListStack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = modelsListStack
        scroll.contentView.drawsBackground = false

        let scrollContainer = NSView()
        scrollContainer.translatesAutoresizingMaskIntoConstraints = false
        scrollContainer.wantsLayer = true
        scrollContainer.layer?.backgroundColor = DesignTokens.paper.cgColor
        scrollContainer.layer?.cornerRadius = DesignTokens.radiusSm
        scrollContainer.layer?.borderWidth = 1
        scrollContainer.layer?.borderColor = DesignTokens.paperBorder.cgColor
        scrollContainer.layer?.masksToBounds = true
        scrollContainer.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: scrollContainer.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: scrollContainer.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: scrollContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: scrollContainer.trailingAnchor),
            scrollContainer.heightAnchor.constraint(equalToConstant: 380)
        ])

        let inner = NSStackView(views: [header, helper, scrollContainer])
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 10
        inner.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        inner.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: card.topAnchor),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor),

            scrollContainer.widthAnchor.constraint(equalTo: inner.widthAnchor, constant: -32),
            modelsListStack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        ])
        return card
    }

    private func rebuildModelRows(_ list: [TranslationModelInfo]) {
        let newIDs = Set(list.map(\.id))
        // Auto-pick the best model that fits the current Mac. The row for
        // that id gets the green "Recommended" pill — gives the user a
        // single clear starting point in a long catalog list.
        let recommendedID = TranslationModelCatalog.recommendedForCurrentMac()?.id

        // Remove rows that disappeared.
        for (id, row) in modelRows where !newIDs.contains(id) {
            modelsListStack.removeArrangedSubview(row)
            row.removeFromSuperview()
            modelRows.removeValue(forKey: id)
        }
        // Detach all so we can re-add in new order.
        for view in modelsListStack.arrangedSubviews {
            modelsListStack.removeArrangedSubview(view)
        }

        let stackInsets = modelsListStack.edgeInsets.left + modelsListStack.edgeInsets.right
        for model in list {
            let row: TranslationModelRowView
            // The recommended flag is fixed at construction, so if the auto-
            // pick changes (e.g. RAM-pressure shift on different launch) we
            // rebuild the affected row.
            let shouldBeRecommended = (model.id == recommendedID)
            if let existing = modelRows[model.id], existing.isRecommended == shouldBeRecommended {
                row = existing
            } else {
                if let stale = modelRows[model.id] { stale.removeFromSuperview() }
                row = TranslationModelRowView(model: model, isRecommended: shouldBeRecommended)
                row.onDownload = { [weak self] m in self?.startDownload(m) }
                row.onUse      = { [weak self] m in self?.useModel(m) }
                row.onDelete   = { [weak self] m in self?.deleteModel(m) }
                modelRows[model.id] = row
            }
            modelsListStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: modelsListStack.widthAnchor,
                                        constant: -stackInsets).isActive = true
        }
        refreshAllRowStates()
    }

    private func refreshAllRowStates() {
        let activeID = Settings.shared.modelID
        for (id, row) in modelRows {
            let dl = ModelDownloader.shared.state(for: id)
            row.apply(rowState(for: id, downloader: dl, isActive: id == activeID))
        }
    }

    private func rowState(for id: String,
                          downloader: ModelDownloader.State,
                          isActive: Bool) -> TranslationModelRowView.State {
        switch downloader {
        case .downloading(let p): return .downloading(progress: p)
        case .error(let msg):     return .error(msg)
        case .ready:              return isActive ? .active : .downloaded
        case .idle:
            if ModelManager.isDownloaded(id) {
                return isActive ? .active : .downloaded
            }
            return .notDownloaded
        }
    }

    // MARK: - Existing cards (translation / appearance / triggers / permissions)

    private func makeCard(title: String, rows: [NSView]) -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = DesignTokens.paperDeep.cgColor
        card.layer?.cornerRadius = DesignTokens.radius
        card.layer?.cornerCurve = .continuous
        card.layer?.borderWidth = 1
        card.layer?.borderColor = DesignTokens.paperBorder.cgColor

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = DesignTokens.ink

        let inner = NSStackView(views: [titleLabel] + rows)
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 10
        inner.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        inner.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: card.topAnchor),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        ])
        return card
    }

    private func makeRow(title: String, control: NSView, help: String) -> NSView {
        let caption = captionLabel(title)
        let helper = helpLabel(help)
        let stack = NSStackView(views: [caption, control, helper])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        return stack
    }

    private func captionLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 12, weight: .medium)
        l.textColor = DesignTokens.ink
        return l
    }

    private func helpLabel(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: 11)
        l.textColor = DesignTokens.inkMute
        l.preferredMaxLayoutWidth = 460
        return l
    }

    // MARK: - Bindings

    private func bindCatalogAndDownloader() {
        TranslationModelCatalogService.shared.models
            .receive(on: RunLoop.main)
            .sink { [weak self] list in self?.rebuildModelRows(list) }
            .store(in: &subscriptions)

        TranslationModelCatalogService.shared.isLoading
            .receive(on: RunLoop.main)
            .sink { [weak self] loading in
                guard let self else { return }
                if loading { self.reloadSpinner.startAnimation(nil) }
                else { self.reloadSpinner.stopAnimation(nil) }
            }
            .store(in: &subscriptions)

        ModelDownloader.shared.states
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshAllRowStates() }
            .store(in: &subscriptions)

        Settings.shared.didChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.refreshAllRowStates() }
            .store(in: &subscriptions)
    }

    // MARK: - Model actions

    private func startDownload(_ model: TranslationModelInfo) {
        ModelDownloader.shared.startDownload(modelID: model.id)
    }

    private func useModel(_ model: TranslationModelInfo) {
        Settings.shared.modelID = model.id
        coordinator.reloadEngine()
    }

    private func deleteModel(_ model: TranslationModelInfo) {
        let alert = NSAlert()
        alert.messageText = "Delete \(model.displayName)?"
        alert.informativeText = "Files will be removed from \(ModelManager.cacheURL(for: model.id).path). You can re-download later."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try ModelManager.delete(model.id)
            ModelDownloader.shared.refresh(modelID: model.id)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func refreshCatalog(_ sender: Any?) {
        TranslationModelCatalogService.shared.refresh()
    }

    // MARK: - Reflect settings into UI

    private func reflectSettings() {
        mirrorPopup.removeAllItems()
        let mirrors: [(String, String)] = [
            ("HuggingFace (default)",   "https://huggingface.co"),
            ("hf-mirror.com",           "https://hf-mirror.com")
        ]
        for (title, url) in mirrors {
            mirrorPopup.addItem(withTitle: title)
            mirrorPopup.lastItem?.representedObject = url
        }
        select(id: Settings.shared.hfEndpoint, in: mirrorPopup)

        targetLanguagePopup.removeAllItems()
        for lang in LanguageCatalog.targetable {
            targetLanguagePopup.addItem(withTitle: lang.displayName)
            targetLanguagePopup.lastItem?.representedObject = lang.code
        }
        select(id: Settings.shared.targetLanguage, in: targetLanguagePopup)

        sourceModePopup.removeAllItems()
        let modes: [(Settings.PopupSourceMode, String)] = [
            (.clipboard, "Clipboard contents"),
            (.selection, "Current selection (simulate ⌘C)")
        ]
        for (mode, title) in modes {
            sourceModePopup.addItem(withTitle: title)
            sourceModePopup.lastItem?.representedObject = mode.rawValue
        }
        select(id: Settings.shared.popupSourceMode.rawValue, in: sourceModePopup)

        doubleCopyCheckbox.state = Settings.shared.doubleCopyEnabled ? .on : .off
        manualHotkeyCheckbox.state = Settings.shared.manualHotkeyEnabled ? .on : .off
        hotkeyRecorder.combo = Settings.shared.hotkey
        hotkeyRecorder.isEnabled = Settings.shared.manualHotkeyEnabled
        fontSizeSlider.doubleValue = Double(Settings.shared.fontSize)
        fontSizeValueLabel.stringValue = "\(Settings.shared.fontSize) pt"

        refreshPermissionStatus()
    }

    private func refreshPermissionStatus() {
        accessibilityStatus.stringValue = PermissionsChecker.isAccessibilityGranted
            ? "Accessibility ✓ granted"
            : "Accessibility ✗ required for double-⌘C"
        accessibilityStatus.textColor = PermissionsChecker.isAccessibilityGranted
            ? DesignTokens.goodInk
            : DesignTokens.danger
        accessibilityStatus.font = .systemFont(ofSize: 12, weight: .medium)
    }

    private func select(id: String, in popup: NSPopUpButton) {
        for item in popup.itemArray where (item.representedObject as? String) == id {
            popup.select(item); return
        }
    }

    // MARK: - Actions

    @objc private func mirrorChanged(_ sender: NSPopUpButton) {
        guard let endpoint = sender.selectedItem?.representedObject as? String else { return }
        Settings.shared.hfEndpoint = endpoint
        TranslationModelCatalogService.shared.refresh()
        coordinator.reloadEngine()
    }

    @objc private func targetLanguageChanged(_ sender: NSPopUpButton) {
        guard let code = sender.selectedItem?.representedObject as? String else { return }
        Settings.shared.targetLanguage = code
    }

    @objc private func sourceModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let mode = Settings.PopupSourceMode(rawValue: raw) else { return }
        Settings.shared.popupSourceMode = mode
    }

    @objc private func doubleCopyToggled(_ sender: NSButton) {
        Settings.shared.doubleCopyEnabled = (sender.state == .on)
        coordinator.applySettingsChanged()
    }

    @objc private func manualHotkeyToggled(_ sender: NSButton) {
        let on = (sender.state == .on)
        Settings.shared.manualHotkeyEnabled = on
        // Dim the recorder when the feature is off so it's clear it won't
        // fire — and disable the Record button so the user can't accidentally
        // configure a binding that wouldn't trigger anything.
        hotkeyRecorder.isEnabled = on
        coordinator.applySettingsChanged()
    }

    @objc private func openAccessibility(_ sender: Any?) {
        PermissionsChecker.openAccessibilitySettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshPermissionStatus()
        }
    }

    @objc private func fontSizeChanged(_ sender: NSSlider) {
        let pts = Int(sender.doubleValue.rounded())
        Settings.shared.fontSize = pts
        fontSizeValueLabel.stringValue = "\(pts) pt"
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
