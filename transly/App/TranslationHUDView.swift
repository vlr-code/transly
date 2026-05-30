import AppKit
import QuartzCore

/// Translation HUD per `/Downloads/Transly HUD Spec.md` (v1).
///
/// One reusable view, two host contexts:
///   • Floating popup after double-⌘C — read-only source, fixed panel size
///   • Main "Translate" window — editable source, fixed window size (user resizes)
///
/// Important invariants the spec is strict about:
///   - **Opaque** — no `.ultraThinMaterial`, no alpha tricks. The earlier 0.95
///     alpha + blur made it feel translucent in production; we render the panel
///     as a solid dark surface and let the window's drop shadow do the work.
///   - **Fixed size** — neither popup nor window auto-grow from content. Long
///     text scrolls inside source/target blocks; the window/panel size is owned
///     by the host (and the user, via resize).
///   - **Vertical rhythm** — header → source 22pt → target 14pt → actions 16pt.
@MainActor
final class TranslationHUDView: NSView {

    enum Mode {
        /// Read-only source, both action buttons.
        case popup
        /// Editable source, both action buttons (Replace mirrors selection in
        /// the source app, or pastes the translation if no selection — wiring
        /// lives in the controller).
        case window
    }

    private enum Spec {
        // Panel
        static let panelTop    = NSColor(srgbRed: 0x2E/255, green: 0x30/255, blue: 0x36/255, alpha: 1.0)
        static let panelBottom = NSColor(srgbRed: 0x22/255, green: 0x24/255, blue: 0x28/255, alpha: 1.0)
        static let panelBorder = NSColor.white.withAlphaComponent(0.08)
        static let innerHighlight = NSColor.white.withAlphaComponent(0.06)
        static let panelRadius: CGFloat = 28
        static let panelPadding: CGFloat = 28

        // Foreground on dark
        static let fgPrimary   = NSColor.white
        static let fgSecondary = NSColor.white.withAlphaComponent(0.70)
        static let fgMuted     = NSColor.white.withAlphaComponent(0.60)
        static let fgQuiet     = NSColor.white.withAlphaComponent(0.55)
        static let fgArrow     = NSColor.white.withAlphaComponent(0.50)

        // Source block
        static let sourceBg     = NSColor.black.withAlphaComponent(0.20)
        static let sourceBorder = NSColor.white.withAlphaComponent(0.05)
        static let sourceRule   = NSColor.white.withAlphaComponent(0.15)

        // Brand
        static let brand300 = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 1)
        static let brand500 = NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 1)
        static let avatarInk = NSColor(srgbRed: 0x1A/255, green: 0x14/255, blue: 0x10/255, alpha: 1)

        // Target block
        static let targetBgTop = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.08)
        static let targetBgBot = NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 0.04)
        static let targetBorder = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.18)

        // Pills
        static let srcPillBg     = NSColor.white.withAlphaComponent(0.08)
        static let tgtPillBgTop  = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.20)
        static let tgtPillBgBot  = NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 0.15)
        static let tgtPillBorder = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.35)

        // Ghost button
        static let ghostBg     = NSColor.white.withAlphaComponent(0.05)
        static let ghostBorder = NSColor.white.withAlphaComponent(0.08)
        static let ghostText   = NSColor.white.withAlphaComponent(0.85)

        // Hotkey badge
        static let hotkeyBg = NSColor.white.withAlphaComponent(0.06)

        // Rhythm
        static let gapHeaderToSource: CGFloat = 22
        static let gapSourceToTarget: CGFloat = 14
        static let gapTargetToActions: CGFloat = 16

        /// Extra top padding to keep the traffic lights from crashing into the
        /// header (avatar / eyebrow). Traffic-light glyphs are ~14pt tall plus
        /// their own y-offset from the title bar edge; 14pt of clearance lets
        /// them sit clean above the avatar with our 5pt left shift.
        static let trafficLightClearance: CGFloat = 14
    }

    // MARK: - Callbacks

    var onCopyTranslation: (() -> Void)?
    var onReplaceSelection: (() -> Void)?
    var onSourceLanguageTapped: (() -> Void)?
    var onTargetLanguageTapped: (() -> Void)?
    var onSwapLanguages: (() -> Void)?
    var onSourceTextChanged: ((String) -> Void)?
    /// Fires after the user has stopped adjusting a non-empty selection in
    /// the target text view (debounced ~350 ms). Passes the selected phrase
    /// — the controller fetches alternatives and pops a chooser.
    var onTargetSelectionStable: ((String) -> Void)?

    /// Exposed so the window controller can anchor a popover next to the
    /// current selection and replace its contents with a chosen alternative.
    var targetView: NSTextView { targetTextView }
    var targetSelectedRange: NSRange { targetTextView.selectedRange() }

    // MARK: - Subviews

    private let mode: Mode
    private let backgroundLayer = CAGradientLayer()
    private let borderLayer = CAShapeLayer()
    private let innerHighlightLayer = CAShapeLayer()

    private let avatarView = AvatarChipView()
    private let eyebrowLabel = NSTextField(labelWithString: "TRANSLATION")
    private let sourcePill = LanguagePillButton(style: .source)
    private let swapButton = SwapLanguagesButton()
    private let targetPill = LanguagePillButton(style: .target)
    private let hotkeyBadge = NSTextField(labelWithString: "⌥ C ×2")

    private let sourceBlock: BlockView
    private let targetBlock: BlockView
    private let sourceTextView = HUDTextView()
    private let targetTextView = HUDTextView()
    /// One unified "thinking" indicator for both flows: hotkey-triggered
    /// translation and live-typing retranslation. Three 18 pt pulsing dots
    /// centred over the target block while the block itself dims to 0.55.
    private let thinkingIndicator = LoadingDotsView(dotSize: 18, gap: 14)
    private var targetSelectionDebounce: DispatchWorkItem?
    private var thinkingDeferTimer: Timer?
    private let primaryButton = HUDButton(kind: .primary,
                                          title: "Copy translation",
                                          symbolName: "doc.on.doc")
    private let ghostButton = HUDButton(kind: .ghost,
                                        title: "Replace selection",
                                        symbolName: "arrow.uturn.right.square")

    // MARK: - Init

    init(mode: Mode) {
        self.mode = mode
        self.sourceBlock = BlockView(style: .source)
        self.targetBlock = BlockView(style: .target)
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = false
        buildPanelChrome()
        buildSubviews()
        wireActions()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Public API

    var sourceText: String {
        get { sourceTextView.string }
        set { sourceTextView.string = newValue }
    }

    var targetText: String {
        get { targetTextView.string }
        set { targetTextView.string = newValue }
    }

    func setLanguages(sourceCode: String, targetCode: String) {
        sourcePill.label = sourceCode.uppercased()
        targetPill.label = targetCode.uppercased()
    }

    func setHotkeyLabel(_ text: String?) {
        if let text { hotkeyBadge.stringValue = text; hotkeyBadge.isHidden = false }
        else { hotkeyBadge.isHidden = true }
    }

    /// Hide the "Replace selection" button when the action can't actually
    /// fire — i.e. when the window was opened from the menu and there's no
    /// previous app to paste back into. The primary "Copy translation"
    /// button stretches to fill the row in that case.
    func setReplaceSelectionAvailable(_ available: Bool) {
        ghostButton.isHidden = !available
    }

    /// Update font size for both source and target. Spec calls for 17/22 but
    /// the user prefers a single shared size — this method applies that.
    /// Source uses `.regular`, target uses `.medium` to preserve some weight
    /// hierarchy even at the same size.
    func applyFontSize(_ size: Int) {
        let s = CGFloat(size)
        sourceTextView.font = .systemFont(ofSize: s, weight: .regular)
        targetTextView.font = .systemFont(ofSize: s, weight: .medium)
    }

    /// Lock a text view to plain text — paste strips formatting, auto-quote /
    /// dash / text replacements are disabled (they fight us when source is in
    /// a language different from the system default), and graphics aren't
    /// accepted. Required for translation IO: the model gets/returns plain
    /// strings, and pasting from a colourful Safari page shouldn't leave
    /// orange-on-orange text in our source block.
    @MainActor
    private static func configureAsPlainText(_ tv: NSTextView) {
        tv.isRichText = false
        tv.importsGraphics = false
        tv.usesFontPanel = false
        tv.usesRuler = false
        tv.usesInspectorBar = false
        tv.smartInsertDeleteEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
    }

    /// Show or hide the unified "thinking" state on the target block.
    ///
    /// Visual treatment (same in both flows): the orange target block dims
    /// to alpha 0.55, and the big three-dot pulsing indicator appears
    /// centred over it.
    ///
    /// - Parameters:
    ///   - isThinking: turn the state on or off.
    ///   - clearTarget: wipe `targetText` first. Set to `true` from the
    ///     hotkey path where there's nothing meaningful to keep around;
    ///     leave `false` for live-typing retranslation so the previous
    ///     translation stays visible (dimmed) while the new one bakes.
    ///   - deferDisplay: wait 200 ms before actually dimming + spinning.
    ///     Useful for the live-typing path to suppress flicker when the
    ///     inference happens to finish almost instantly. The hotkey path
    ///     passes `false` because the target is empty anyway.
    func setThinking(_ isThinking: Bool,
                     clearTarget: Bool = false,
                     deferDisplay: Bool = false) {
        thinkingDeferTimer?.invalidate()
        thinkingDeferTimer = nil

        if isThinking {
            if clearTarget { targetTextView.string = "" }
            if deferDisplay {
                let timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) {
                    [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.targetBlock.animator().alphaValue = 0.55
                        self.thinkingIndicator.isHidden = false
                        self.thinkingIndicator.startAnimating()
                    }
                }
                thinkingDeferTimer = timer
            } else {
                targetBlock.animator().alphaValue = 0.55
                thinkingIndicator.isHidden = false
                thinkingIndicator.startAnimating()
            }
        } else {
            targetBlock.animator().alphaValue = 1.0
            thinkingIndicator.stopAnimating()
            thinkingIndicator.isHidden = true
        }
    }

    // MARK: - Panel chrome

    private func buildPanelChrome() {
        backgroundLayer.colors = [Spec.panelTop.cgColor, Spec.panelBottom.cgColor]
        backgroundLayer.startPoint = CGPoint(x: 0.5, y: 1)
        backgroundLayer.endPoint   = CGPoint(x: 0.5, y: 0)
        backgroundLayer.cornerRadius = Spec.panelRadius
        backgroundLayer.cornerCurve = .continuous
        layer?.addSublayer(backgroundLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.strokeColor = Spec.panelBorder.cgColor
        borderLayer.lineWidth = 1
        layer?.addSublayer(borderLayer)

        innerHighlightLayer.fillColor = NSColor.clear.cgColor
        innerHighlightLayer.strokeColor = Spec.innerHighlight.cgColor
        innerHighlightLayer.lineWidth = 1
        layer?.addSublayer(innerHighlightLayer)
    }

    // MARK: - Subview construction

    private func buildSubviews() {
        // Header — avatar / title block / hotkey.
        eyebrowLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        eyebrowLabel.textColor = Spec.fgQuiet

        let pairRow = NSStackView(views: [sourcePill, swapButton, targetPill])
        pairRow.orientation = .horizontal
        pairRow.alignment = .centerY
        pairRow.spacing = 8

        let titleBlock = NSStackView(views: [eyebrowLabel, pairRow])
        titleBlock.orientation = .vertical
        titleBlock.alignment = .leading
        titleBlock.spacing = 4

        let hotkeyContainer = makeHotkeyBadge()

        let header = NSStackView(views: [avatarView, titleBlock, hotkeyContainer])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 18
        header.distribution = .fill
        header.translatesAutoresizingMaskIntoConstraints = false
        titleBlock.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hotkeyContainer.setContentHuggingPriority(.required, for: .horizontal)
        avatarView.setContentHuggingPriority(.required, for: .horizontal)

        // Source block: scrollable text view inside a card.
        sourceTextView.textColor = Spec.fgQuiet
        sourceTextView.insertionPointColor = Spec.brand300
        sourceTextView.isEditable = (mode == .window)
        sourceTextView.isSelectable = true
        sourceTextView.allowsUndo = true
        sourceTextView.drawsBackground = false
        sourceTextView.backgroundColor = .clear
        sourceTextView.textContainerInset = .zero
        sourceTextView.delegate = self
        Self.configureAsPlainText(sourceTextView)
        sourceBlock.install(textView: sourceTextView)
        sourceBlock.translatesAutoresizingMaskIntoConstraints = false

        // Target block: editable so the user can refine the translation and
        // — crucially — so a selection has a defined `selectedRange` that
        // the alternatives popover can anchor to. Live-translate is driven
        // off source changes only, so edits here are sticky until the
        // source text changes again.
        targetTextView.textColor = Spec.fgPrimary
        targetTextView.isEditable = true
        targetTextView.isSelectable = true
        targetTextView.allowsUndo = true
        targetTextView.insertionPointColor = Spec.brand300
        targetTextView.drawsBackground = false
        targetTextView.backgroundColor = .clear
        targetTextView.textContainerInset = .zero
        targetTextView.delegate = self
        Self.configureAsPlainText(targetTextView)
        targetBlock.install(textView: targetTextView)
        targetBlock.translatesAutoresizingMaskIntoConstraints = false

        applyFontSize(Settings.shared.fontSize)

        let actionRow = NSStackView(views: [primaryButton, ghostButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 10
        actionRow.distribution = .fill
        actionRow.translatesAutoresizingMaskIntoConstraints = false
        primaryButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        ghostButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // Copy ≈ 2/3, Replace ≈ 1/3.
        primaryButton.widthAnchor.constraint(equalTo: ghostButton.widthAnchor, multiplier: 2.0).isActive = true

        addSubview(header)
        addSubview(sourceBlock)
        addSubview(targetBlock)
        addSubview(actionRow)

        // Single "thinking" overlay anchored to the centre of the target
        // (orange-tinted) block. Three 18 pt dots — large enough that the
        // user can't miss it, contained enough that it never covers the
        // source field or the action row.
        // "Replace selection" only makes sense when we know which app to
        // paste back into. Default to hidden; the window controller flips
        // it on for the hotkey path where `previousFrontmostApp` is set.
        ghostButton.isHidden = true

        thinkingIndicator.translatesAutoresizingMaskIntoConstraints = false
        thinkingIndicator.isHidden = true
        addSubview(thinkingIndicator, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            thinkingIndicator.centerXAnchor.constraint(equalTo: targetBlock.centerXAnchor),
            thinkingIndicator.centerYAnchor.constraint(equalTo: targetBlock.centerYAnchor),
            thinkingIndicator.widthAnchor.constraint(equalToConstant: 3 * 18 + 2 * 14),
            thinkingIndicator.heightAnchor.constraint(equalToConstant: 24)
        ])

        let pad = Spec.panelPadding
        // Source/target split the available vertical space equally; both
        // blocks have a sensible minimum so layouts never collapse to zero.
        let sourceHeight = sourceBlock.heightAnchor.constraint(equalTo: targetBlock.heightAnchor)

        // Extra room above the header so the native traffic lights (which
        // float over the contentView when `fullSizeContentView` is on) have
        // breathing space and don't crash into the avatar.
        let topInset = pad + Spec.trafficLightClearance

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: topInset),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),

            sourceBlock.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Spec.gapHeaderToSource),
            sourceBlock.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            sourceBlock.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            sourceBlock.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),

            targetBlock.topAnchor.constraint(equalTo: sourceBlock.bottomAnchor, constant: Spec.gapSourceToTarget),
            targetBlock.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            targetBlock.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            targetBlock.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            sourceHeight,

            actionRow.topAnchor.constraint(equalTo: targetBlock.bottomAnchor, constant: Spec.gapTargetToActions),
            actionRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            actionRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            actionRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pad),

            primaryButton.heightAnchor.constraint(equalToConstant: 44),
            ghostButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    private func makeHotkeyBadge() -> NSView {
        hotkeyBadge.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        hotkeyBadge.textColor = Spec.fgMuted
        hotkeyBadge.drawsBackground = false
        hotkeyBadge.isBezeled = false
        hotkeyBadge.isEditable = false
        hotkeyBadge.alignment = .center
        hotkeyBadge.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = Spec.hotkeyBg.cgColor
        container.layer?.cornerRadius = 8
        container.layer?.cornerCurve = .continuous
        container.addSubview(hotkeyBadge)
        NSLayoutConstraint.activate([
            hotkeyBadge.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            hotkeyBadge.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            hotkeyBadge.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            container.heightAnchor.constraint(equalToConstant: 32)
        ])
        return container
    }

    private func wireActions() {
        primaryButton.target = self
        primaryButton.action = #selector(handleCopy)
        ghostButton.target = self
        ghostButton.action = #selector(handleReplace)
        sourcePill.onTap = { [weak self] in self?.onSourceLanguageTapped?() }
        targetPill.onTap = { [weak self] in self?.onTargetLanguageTapped?() }
        swapButton.onTap = { [weak self] in self?.onSwapLanguages?() }
    }

    @objc private func handleCopy() { onCopyTranslation?() }
    @objc private func handleReplace() { onReplaceSelection?() }

    // MARK: - Layout

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        let b = bounds
        backgroundLayer.frame = b
        borderLayer.frame = b
        borderLayer.path = CGPath(
            roundedRect: b.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: Spec.panelRadius,
            cornerHeight: Spec.panelRadius,
            transform: nil
        )
        innerHighlightLayer.frame = b
        innerHighlightLayer.path = CGPath(
            roundedRect: b.insetBy(dx: 1.5, dy: 1.5),
            cornerWidth: Spec.panelRadius - 1,
            cornerHeight: Spec.panelRadius - 1,
            transform: nil
        )
        CATransaction.commit()
    }
}

// MARK: - NSTextViewDelegate

extension TranslationHUDView: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTextView, tv === sourceTextView else { return }
        onSourceTextChanged?(tv.string)
    }

    /// Debounced selection settle on the target view. Fires
    /// `onTargetSelectionStable` ~350 ms after the user stops adjusting a
    /// non-empty selection. Adjusts are coalesced so we don't slam the
    /// model on every mouse drag pixel.
    func textViewDidChangeSelection(_ notification: Notification) {
        guard let tv = notification.object as? NSTextView, tv === targetTextView else { return }
        targetSelectionDebounce?.cancel()
        let range = tv.selectedRange()
        // Empty selection — make sure any pending fire is cancelled and we
        // don't emit anything.
        guard range.length > 0 else { return }
        let snapshot = (tv.string as NSString).substring(with: range)
        let work = DispatchWorkItem { [weak self] in
            self?.onTargetSelectionStable?(snapshot)
        }
        targetSelectionDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
}

// MARK: - NSTextView subclass — disables intrinsic-content-size growth

@MainActor
private final class HUDTextView: NSTextView {
    /// Block AppKit's "grow to fit content" intrinsic content size so the
    /// hosting scroll view's height drives the layout, not the text length.
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    /// Accept the very first mouse-down even when our window is not key.
    /// Without this, AppKit consumes that first click solely to bring the
    /// window forward and the click never reaches the text view — meaning
    /// the user has to click twice to start editing / paste after the
    /// hotkey-triggered translation opens the window non-key.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Reusable block (source or target)

@MainActor
private final class BlockView: NSView {
    enum Style { case source, target }
    private let style: Style
    private let backgroundLayer = CAGradientLayer()
    private let borderLayer = CAShapeLayer()
    private let leftRuleLayer = CALayer()
    private var scrollView: NSScrollView?

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = false

        switch style {
        case .source:
            backgroundLayer.colors = [
                NSColor.black.withAlphaComponent(0.20).cgColor,
                NSColor.black.withAlphaComponent(0.20).cgColor
            ]
            borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.05).cgColor
            leftRuleLayer.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
            leftRuleLayer.cornerRadius = 1.5
        case .target:
            backgroundLayer.colors = [
                NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.08).cgColor,
                NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 0.04).cgColor
            ]
            backgroundLayer.startPoint = CGPoint(x: 0, y: 1)
            backgroundLayer.endPoint = CGPoint(x: 1, y: 0)
            borderLayer.strokeColor = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.18).cgColor
        }
        backgroundLayer.cornerRadius = 14
        backgroundLayer.cornerCurve = .continuous
        layer?.addSublayer(backgroundLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.lineWidth = 1
        layer?.addSublayer(borderLayer)

        if style == .source {
            layer?.addSublayer(leftRuleLayer)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Overlay a "loading" view (e.g. animated dots) above the text content.
    /// Pinned to top-left of the text inset area so the dots appear where the
    /// translation will land. Hidden by default.
    func installLoadingOverlay(_ overlay: NSView) {
        overlay.isHidden = true
        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay, positioned: .above, relativeTo: nil)
        let leftPad: CGFloat = (style == .source) ? (18 + 14) : 18
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leftPad),
            overlay.topAnchor.constraint(equalTo: topAnchor, constant: 18 + 8),
            overlay.heightAnchor.constraint(equalToConstant: 22),
            overlay.widthAnchor.constraint(equalToConstant: 56)
        ])
    }

    /// Embed a configured text view inside the block. Uses an NSScrollView so
    /// long content scrolls rather than pushing the block (and the window)
    /// taller.
    func install(textView: NSTextView) {
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.backgroundColor = .clear
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        scroll.documentView = textView
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize =
            NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        addSubview(scroll)

        // 18pt padding all sides. Source has an extra 14pt left pad past the rule.
        let leftPad: CGFloat = (style == .source) ? (18 + 14) : 18
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leftPad),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18)
        ])
        self.scrollView = scroll
    }

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        let b = bounds
        backgroundLayer.frame = b
        borderLayer.frame = b
        borderLayer.path = CGPath(
            roundedRect: b.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 14,
            cornerHeight: 14,
            transform: nil
        )
        if style == .source {
            leftRuleLayer.frame = NSRect(x: 18, y: 14, width: 3, height: max(0, b.height - 28))
        }
        CATransaction.commit()
    }
}

// MARK: - Avatar chip (A · chevron · 中)

@MainActor
private final class AvatarChipView: NSView {
    private let gradient = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 56).isActive = true
        heightAnchor.constraint(equalToConstant: 56).isActive = true
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = false

        layer?.shadowColor = NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 0.5).cgColor
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -8)

        gradient.colors = [
            NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 1).cgColor,
            NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 1).cgColor
        ]
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        gradient.cornerRadius = 14
        gradient.cornerCurve = .continuous
        gradient.masksToBounds = true
        layer?.addSublayer(gradient)

        let ink = NSColor(srgbRed: 0x1A/255, green: 0x14/255, blue: 0x10/255, alpha: 1)
        let aLabel = NSTextField(labelWithString: "A")
        aLabel.font = .systemFont(ofSize: 14, weight: .heavy)
        aLabel.textColor = ink
        aLabel.alignment = .center

        let chevron = NSImageView()
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .bold))
        chevron.contentTintColor = ink
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.heightAnchor.constraint(equalToConstant: 8).isActive = true

        let cjkLabel = NSTextField(labelWithString: "中")
        cjkLabel.font = NSFont(name: "PingFang SC", size: 13)
            ?? .systemFont(ofSize: 13, weight: .semibold)
        cjkLabel.textColor = ink
        cjkLabel.alignment = .center

        let stack = NSStackView(views: [aLabel, chevron, cjkLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        gradient.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Language pill (clickable)

@MainActor
private final class LanguagePillButton: NSView {
    enum Style { case source, target }
    private let style: Style
    private let labelView = NSTextField(labelWithString: "")
    private let backgroundLayer = CAGradientLayer()
    private let borderLayer = CAShapeLayer()
    var onTap: (() -> Void)?

    var label: String {
        get { labelView.stringValue }
        set { labelView.stringValue = newValue }
    }

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = true

        backgroundLayer.cornerRadius = 6
        backgroundLayer.cornerCurve = .continuous
        layer?.addSublayer(backgroundLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.lineWidth = 1
        layer?.addSublayer(borderLayer)

        labelView.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        labelView.alignment = .center
        labelView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(labelView)
        NSLayoutConstraint.activate([
            labelView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            labelView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            labelView.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            labelView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func applyStyle() {
        switch style {
        case .source:
            backgroundLayer.colors = [
                NSColor.white.withAlphaComponent(0.08).cgColor,
                NSColor.white.withAlphaComponent(0.08).cgColor
            ]
            borderLayer.strokeColor = NSColor.clear.cgColor
            labelView.textColor = NSColor.white.withAlphaComponent(0.70)
        case .target:
            backgroundLayer.colors = [
                NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.20).cgColor,
                NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 0.15).cgColor
            ]
            backgroundLayer.startPoint = CGPoint(x: 0, y: 1)
            backgroundLayer.endPoint = CGPoint(x: 1, y: 0)
            borderLayer.strokeColor = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.35).cgColor
            labelView.textColor = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 1)
        }
    }

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        let b = bounds
        backgroundLayer.frame = b
        borderLayer.frame = b
        borderLayer.path = CGPath(
            roundedRect: b.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 6,
            cornerHeight: 6,
            transform: nil
        )
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) { onTap?() }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

// MARK: - SwapLanguagesButton (clickable arrow between source/target pills)

@MainActor
private final class SwapLanguagesButton: NSView {
    private let icon = NSImageView()
    private let bgLayer = CALayer()
    var onTap: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = true

        bgLayer.cornerRadius = 6
        bgLayer.cornerCurve = .continuous
        bgLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(bgLayer)

        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        icon.image = NSImage(systemSymbolName: "arrow.left.arrow.right",
                              accessibilityDescription: "Swap languages")?
            .withSymbolConfiguration(cfg)
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.60)
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 14),
            // Hit target slightly larger than the icon for comfortable
            // clicking but still tight enough to sit between the pills.
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 24)
        ])

        toolTip = "Swap languages"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        // Subtle hover state — pill-like background fades in to signal
        // "this is clickable".
        bgLayer.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.85)
    }

    override func mouseExited(with event: NSEvent) {
        bgLayer.backgroundColor = NSColor.clear.cgColor
        icon.contentTintColor = NSColor.white.withAlphaComponent(0.60)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        alphaValue = 0.7
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        alphaValue = 1.0
        if bounds.contains(local) { onTap?() }
    }

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        bgLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - LoadingDotsView (three blinking dots, staggered)

@MainActor
final class LoadingDotsView: NSView {
    private let dots: [CALayer] = (0..<3).map { _ in CALayer() }
    private let dotSize: CGFloat
    private let gap: CGFloat
    private let cornerRadius: CGFloat

    init(dotSize: CGFloat = 8, gap: CGFloat = 6) {
        self.dotSize = dotSize
        self.gap = gap
        self.cornerRadius = dotSize / 2
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = false
        let color = NSColor.white.withAlphaComponent(0.75).cgColor
        for dot in dots {
            dot.backgroundColor = color
            dot.cornerRadius = cornerRadius
            dot.opacity = 0.25
            layer?.addSublayer(dot)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func startAnimating() {
        // 0.9s cycle, each dot offset by 0.18s — classic "thinking…" pulse.
        for (i, dot) in dots.enumerated() {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 0.25
            anim.toValue = 1.0
            anim.duration = 0.45
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timeOffset = Double(i) * 0.18
            anim.beginTime = CACurrentMediaTime()
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.removeAnimation(forKey: "blink")
            dot.add(anim, forKey: "blink")
        }
    }

    func stopAnimating() {
        for dot in dots { dot.removeAnimation(forKey: "blink") }
    }

    /// Natural width = three dots + two gaps. Used for centering layout.
    var idealWidth: CGFloat { 3 * dotSize + 2 * gap }

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        let y = (bounds.height - dotSize) / 2
        let startX = (bounds.width - idealWidth) / 2
        for (i, dot) in dots.enumerated() {
            let x = startX + CGFloat(i) * (dotSize + gap)
            dot.frame = CGRect(x: x, y: y, width: dotSize, height: dotSize)
        }
        CATransaction.commit()
    }
}

// MARK: - Buttons (plain NSView, not NSButton — NSButton's cell drawing
// fought our custom layer chrome and the labels rendered invisible)

@MainActor
private final class HUDButton: NSView {
    enum Kind { case primary, ghost }
    private let kind: Kind
    private let gradient = CAGradientLayer()
    private let bg = CALayer()
    private let border = CAShapeLayer()
    private let icon = NSImageView()
    private let labelView = NSTextField(labelWithString: "")
    private var isPressed = false

    /// Target/action wired up by the host (we don't subclass NSControl since
    /// we don't need its sender plumbing).
    var target: AnyObject?
    var action: Selector?

    init(kind: Kind, title: String, symbolName: String) {
        self.kind = kind
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = false

        switch kind {
        case .primary:
            // Brand-orange gradient + brand shadow.
            layer?.shadowColor = NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 0.3).cgColor
            layer?.shadowOpacity = 1
            layer?.shadowRadius = 9
            layer?.shadowOffset = CGSize(width: 0, height: -8)

            gradient.colors = [
                NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 1).cgColor,
                NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 1).cgColor
            ]
            gradient.startPoint = CGPoint(x: 0, y: 1)
            gradient.endPoint = CGPoint(x: 1, y: 0)
            gradient.cornerRadius = 10
            gradient.cornerCurve = .continuous
            gradient.masksToBounds = true
            layer?.addSublayer(gradient)

        case .ghost:
            bg.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            bg.cornerRadius = 10
            bg.cornerCurve = .continuous
            layer?.addSublayer(bg)

            border.fillColor = NSColor.clear.cgColor
            border.strokeColor = NSColor.white.withAlphaComponent(0.08).cgColor
            border.lineWidth = 1
            layer?.addSublayer(border)
        }

        installContent(title: title, symbolName: symbolName)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func installContent(title: String, symbolName: String) {
        let fg: NSColor
        let iconSize: CGFloat
        let iconWeight: NSFont.Weight
        let labelFont: NSFont

        switch kind {
        case .primary:
            fg = NSColor(srgbRed: 0x1A/255, green: 0x14/255, blue: 0x10/255, alpha: 1)
            iconSize = 14
            iconWeight = .bold
            labelFont = .systemFont(ofSize: 15, weight: .bold)
        case .ghost:
            fg = NSColor.white.withAlphaComponent(0.85)
            iconSize = 13
            iconWeight = .semibold
            labelFont = .systemFont(ofSize: 14, weight: .semibold)
        }

        icon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: iconSize, weight: iconWeight))
        icon.contentTintColor = fg
        icon.translatesAutoresizingMaskIntoConstraints = false

        labelView.stringValue = title
        labelView.font = labelFont
        labelView.textColor = fg
        labelView.isBezeled = false
        labelView.drawsBackground = false
        labelView.isEditable = false
        labelView.isSelectable = false
        labelView.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [icon, labelView])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        let b = bounds
        switch kind {
        case .primary:
            gradient.frame = b
            layer?.shadowPath = CGPath(roundedRect: b, cornerWidth: 10, cornerHeight: 10, transform: nil)
        case .ghost:
            bg.frame = b
            border.frame = b
            border.path = CGPath(
                roundedRect: b.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: 10,
                cornerHeight: 10,
                transform: nil
            )
        }
        CATransaction.commit()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    // MARK: - Click handling

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        alphaValue = 0.85
        // Block while tracking mouse — fire on mouseUp inside bounds.
        while let next = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let pointInWindow = next.locationInWindow
            let pointInSelf = convert(pointInWindow, from: nil)
            let inside = bounds.contains(pointInSelf)
            if next.type == .leftMouseUp {
                alphaValue = 1
                isPressed = false
                if inside, let target, let action {
                    _ = target.perform(action, with: self)
                }
                return
            }
            alphaValue = inside ? 0.85 : 1
        }
    }
}
