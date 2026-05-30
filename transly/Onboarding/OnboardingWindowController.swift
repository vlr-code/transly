import AppKit
import Combine

/// First-launch (and test) onboarding window. Single page on paper-styled
/// background with three steps the user needs to complete before the app
/// becomes useful:
///   1. Accessibility permission (for double-⌘C global watcher)
///   2. Download the recommended translation model
///   3. A short usage hint
///
/// Closes via the prominent "Get Started" button at the bottom. Behaviour
/// outside this controller treats onboarding as advisory — even if the user
/// skips, the rest of the app keeps working (just less polished).
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {

    private static let windowSize = NSSize(width: 640, height: 760)

    /// Three model picks shown on the onboarding card — Small, Medium,
    /// Large. The user can grab whichever fits their Mac / patience. The
    /// largest one is also flagged as the "Recommended" pick (delegated to
    /// the row view's existing badge).
    private static let onboardingModelIDs = [
        "mlx-community/Qwen2.5-1.5B-Instruct-4bit",      // Small
        "mlx-community/Qwen2.5-3B-Instruct-4bit",        // Medium
        "mlx-community/Qwen2.5-7B-Instruct-4bit"         // Large (recommended)
    ]

    private let coordinator: TranslationCoordinator
    private var subscriptions = Set<AnyCancellable>()

    private let accessibilityStatusLabel = NSTextField(labelWithString: "")
    private let accessibilityButton = NSButton(title: "Open Accessibility…",
                                                target: nil, action: nil)

    private var modelRows: [String: TranslationModelRowView] = [:]
    private var getStartedButton: BrandButton?
    private var getStartedHintLabel: NSTextField?

    /// Fires when the user clicks "Get Started" (or closes the window). The
    /// AppDelegate uses this to flip `Settings.didCompleteOnboarding`,
    /// release the strong reference, and open the translate window.
    var onDismiss: (() -> Void)?

    private let modelPicks: [TranslationModelInfo]
    private let recommendedID: String?

    init(coordinator: TranslationCoordinator) {
        self.coordinator = coordinator
        // Resolve the curated model entries we want to feature.
        self.modelPicks = Self.onboardingModelIDs.compactMap { id in
            TranslationModelCatalog.bundled.first { $0.id == id }
        }
        self.recommendedID = TranslationModelCatalog.recommendedForCurrentMac()?.id

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.windowSize),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Welcome to Transly"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = DesignTokens.paper
        window.appearance = NSAppearance(named: .aqua)
        super.init(window: window)
        window.delegate = self
        buildLayout()
        bindDownloader()
        refreshAccessibility()
        refreshModelState()

        // Poll accessibility every second so the indicator flips to ✓
        // moments after the user grants it in System Settings.
        accessibilityPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor [weak self] in self?.refreshAccessibility() }
        }
    }

    private var accessibilityPollTimer: Timer?
    deinit { accessibilityPollTimer?.invalidate() }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Layout

    private func buildLayout() {
        guard let window, let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = DesignTokens.paper.cgColor

        // Outer scroll — three model picks + the existing step cards
        // overflow the natural window height on standard 13" screens, so
        // the body scrolls if needed.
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

        let hero = makeHero()
        let stepAccess = makeAccessibilityStep()
        let stepModel  = makeModelStep()
        let stepUsage  = makeUsageStep()

        let getStarted = BrandButton(title: "Get Started", variant: .brand, size: .md)
        getStarted.target = self
        getStarted.action = #selector(dismiss(_:))
        self.getStartedButton = getStarted

        // Tiny helper line explaining what's blocking — only shown while the
        // button is disabled.
        let hint = NSTextField(labelWithString: "")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = DesignTokens.inkMute
        hint.alignment = .center
        self.getStartedHintLabel = hint

        let stack = NSStackView(views: [hero, stepAccess, stepModel, stepUsage, getStarted, hint])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 32, left: 32, bottom: 28, right: 32)
        stack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(stack)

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

            stepAccess.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -64),
            stepModel.widthAnchor.constraint(equalTo: stepAccess.widthAnchor),
            stepUsage.widthAnchor.constraint(equalTo: stepAccess.widthAnchor)
        ])
    }

    // MARK: - Hero (title + tagline)

    private func makeHero() -> NSView {
        // Live app icon — same one the user sees in the Dock / About panel.
        // `NSApp.applicationIconImage` falls back to a generic doc icon if
        // we somehow lose the AppIcon asset; not a crash, just a placeholder.
        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 96),
            iconView.heightAnchor.constraint(equalToConstant: 96)
        ])

        let title = NSTextField(labelWithString: "Welcome to Transly")
        title.font = .systemFont(ofSize: 28, weight: .bold)
        title.textColor = DesignTokens.ink
        title.alignment = .center

        let subtitle = NSTextField(wrappingLabelWithString:
            "Translate anything, anywhere. Press ⌘C twice on selected text and the translation pops up over whatever you're working in — fully on-device, no cloud.")
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = DesignTokens.inkDim
        subtitle.alignment = .center
        subtitle.preferredMaxLayoutWidth = 480

        let hero = NSStackView(views: [iconView, title, subtitle])
        hero.orientation = .vertical
        hero.alignment = .centerX
        hero.spacing = 14
        return hero
    }

    // MARK: - Step cards

    private func makeAccessibilityStep() -> NSView {
        accessibilityStatusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        accessibilityButton.target = self
        accessibilityButton.action = #selector(openAccessibility(_:))
        accessibilityButton.bezelStyle = .rounded

        let row = NSStackView(views: [accessibilityStatusLabel, NSView(), accessibilityButton])
        row.orientation = .horizontal
        row.spacing = 10
        row.alignment = .centerY

        return makeStepCard(
            number: "1",
            title: "Grant Accessibility access",
            body: "Lets Transly notice when you press ⌘C twice to translate. Without it, you can still use the manual hotkey or the menubar icon.",
            content: row
        )
    }

    private func makeModelStep() -> NSView {
        // One TranslationModelRowView per pick — same component used in the
        // Settings → Models list, so the styling is consistent and we don't
        // have to maintain a second model-row UI.
        let cards = modelPicks.map { model -> TranslationModelRowView in
            let row = TranslationModelRowView(
                model: model,
                isRecommended: model.id == recommendedID
            )
            row.onDownload = { [weak self] m in self?.downloadModel(m) }
            row.onUse      = { [weak self] m in self?.useModel(m) }
            row.onDelete   = { [weak self] m in self?.deleteModel(m) }
            modelRows[model.id] = row
            return row
        }

        let stack = NSStackView(views: cards)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for card in cards {
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        return makeStepCard(
            number: "2",
            title: "Pick a translation model",
            body: "Larger models translate better but take more disk and RAM. The Recommended pick is the best one your Mac can comfortably run — but feel free to start small and upgrade later from Settings.",
            content: stack
        )
    }

    private func makeUsageStep() -> NSView {
        let line1 = makeUsageLine("⌘C  ⌘C", "Copy text twice quickly to translate")
        let line2 = makeUsageLine("⌥⌘T", "Or use the manual hotkey on the current clipboard")
        let line3 = makeUsageLine("Menu bar", "Open the full Translate window from the menu icon")

        let stack = NSStackView(views: [line1, line2, line3])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8

        return makeStepCard(
            number: "3",
            title: "How to use it",
            body: nil,
            content: stack
        )
    }

    private func makeUsageLine(_ keys: String, _ description: String) -> NSView {
        let keyLabel = NSTextField(labelWithString: keys)
        keyLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        keyLabel.textColor = DesignTokens.ink
        keyLabel.wantsLayer = true
        keyLabel.drawsBackground = false
        keyLabel.layer?.backgroundColor = DesignTokens.paperDeep.cgColor
        keyLabel.layer?.borderColor = DesignTokens.paperBorder.cgColor
        keyLabel.layer?.borderWidth = 1
        keyLabel.layer?.cornerRadius = 4
        keyLabel.alignment = .center
        // Set fixed width for alignment.
        keyLabel.translatesAutoresizingMaskIntoConstraints = false
        keyLabel.widthAnchor.constraint(equalToConstant: 100).isActive = true

        let descLabel = NSTextField(labelWithString: description)
        descLabel.font = .systemFont(ofSize: 12)
        descLabel.textColor = DesignTokens.inkDim

        let stack = NSStackView(views: [keyLabel, descLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 12
        return stack
    }

    private func makeStepCard(number: String,
                               title: String,
                               body: String?,
                               content: NSView) -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = DesignTokens.card.cgColor
        card.layer?.cornerRadius = DesignTokens.radius
        card.layer?.cornerCurve = .continuous
        card.layer?.borderWidth = 1
        card.layer?.borderColor = DesignTokens.paperBorder.cgColor

        let numLabel = NSTextField(labelWithString: number)
        numLabel.font = .systemFont(ofSize: 12, weight: .bold)
        numLabel.textColor = NSColor(srgbRed: 0x1A/255, green: 0x14/255, blue: 0x10/255, alpha: 1)
        numLabel.alignment = .center
        let numHost = NSView()
        numHost.wantsLayer = true
        numHost.layer = CALayer()
        let numGrad = CAGradientLayer()
        numGrad.colors = DesignTokens.brandGradientColors()
        numGrad.startPoint = CGPoint(x: 0, y: 1)
        numGrad.endPoint = CGPoint(x: 1, y: 0)
        numGrad.cornerRadius = 11
        numGrad.frame = NSRect(x: 0, y: 0, width: 22, height: 22)
        numHost.layer?.addSublayer(numGrad)
        numHost.translatesAutoresizingMaskIntoConstraints = false
        numHost.widthAnchor.constraint(equalToConstant: 22).isActive = true
        numHost.heightAnchor.constraint(equalToConstant: 22).isActive = true
        numLabel.translatesAutoresizingMaskIntoConstraints = false
        numHost.addSubview(numLabel)
        NSLayoutConstraint.activate([
            numLabel.centerXAnchor.constraint(equalTo: numHost.centerXAnchor),
            numLabel.centerYAnchor.constraint(equalTo: numHost.centerYAnchor)
        ])

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = DesignTokens.ink

        let header = NSStackView(views: [numHost, titleLabel])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 10

        var children: [NSView] = [header]
        if let body {
            let bodyLabel = NSTextField(wrappingLabelWithString: body)
            bodyLabel.font = .systemFont(ofSize: 12)
            bodyLabel.textColor = DesignTokens.inkDim
            bodyLabel.preferredMaxLayoutWidth = 500
            children.append(bodyLabel)
        }
        children.append(content)

        let inner = NSStackView(views: children)
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 10
        inner.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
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

    // MARK: - Bindings

    private func bindDownloader() {
        ModelDownloader.shared.states
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshModelState() }
            .store(in: &subscriptions)
        // Active model can change from any row's "Use" action — refresh to
        // re-paint which one shows the "Active" pill.
        Settings.shared.didChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.refreshModelState() }
            .store(in: &subscriptions)
    }

    private func refreshAccessibility() {
        let granted = PermissionsChecker.isAccessibilityGranted
        accessibilityStatusLabel.stringValue = granted
            ? "Accessibility ✓ granted"
            : "Accessibility ✗ required"
        accessibilityStatusLabel.textColor = granted ? DesignTokens.goodInk : DesignTokens.danger
        accessibilityButton.isHidden = granted
        refreshGetStartedButton()
    }

    private func refreshModelState() {
        let activeID = Settings.shared.modelID
        for (id, row) in modelRows {
            let state = ModelDownloader.shared.state(for: id)
            let isActive = (id == activeID)
            let rowState: TranslationModelRowView.State
            switch state {
            case .downloading(let p):
                rowState = .downloading(progress: p)
            case .error(let msg):
                rowState = .error(msg)
            case .ready:
                rowState = isActive ? .active : .downloaded
            case .idle:
                if ModelManager.isDownloaded(id) {
                    rowState = isActive ? .active : .downloaded
                } else {
                    rowState = .notDownloaded
                }
            }
            row.apply(rowState)
        }
        refreshGetStartedButton()
    }

    /// Enable "Get Started" only once both gates are satisfied:
    ///   1. Accessibility permission granted (without it the headline
    ///      double-⌘C feature is dead).
    ///   2. At least one model is on disk (without it the app shows a
    ///      "model not loaded" error on the first translation).
    /// While disabled, a small helper line explains what's missing.
    private func refreshGetStartedButton() {
        let accessibilityOK = PermissionsChecker.isAccessibilityGranted
        let anyModelDownloaded = !ModelManager.downloadedIDs().isEmpty
        let canProceed = accessibilityOK && anyModelDownloaded

        getStartedButton?.isEnabled = canProceed

        if canProceed {
            getStartedHintLabel?.stringValue = ""
            getStartedHintLabel?.isHidden = true
        } else {
            var missing: [String] = []
            if !accessibilityOK { missing.append("grant Accessibility") }
            if !anyModelDownloaded { missing.append("download a model") }
            getStartedHintLabel?.stringValue = "To continue, \(missing.joined(separator: " and ")) above."
            getStartedHintLabel?.isHidden = false
        }
    }

    // MARK: - Actions

    @objc private func openAccessibility(_ sender: Any?) {
        PermissionsChecker.openAccessibilitySettings()
    }

    private func downloadModel(_ model: TranslationModelInfo) {
        ModelDownloader.shared.startDownload(modelID: model.id)
    }

    private func useModel(_ model: TranslationModelInfo) {
        Settings.shared.modelID = model.id
        coordinator.reloadEngine()
    }

    private func deleteModel(_ model: TranslationModelInfo) {
        let alert = NSAlert()
        alert.messageText = "Delete \(model.displayName)?"
        alert.informativeText = "Files will be removed from \(ModelManager.cacheURL(for: model.id).path)."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        try? ModelManager.delete(model.id)
        ModelDownloader.shared.refresh(modelID: model.id)
    }

    @objc private func dismiss(_ sender: Any?) {
        window?.close()
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        onDismiss?()
    }
}
