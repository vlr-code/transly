import AppKit
import QuartzCore

/// Popover shown when the user selects a phrase inside the translated text
/// and asks for alternatives (DeepL-style). Visual language matches the main
/// HUD: dark gradient surface, white text on dark, brand-orange accent on
/// hover, same border and rounded corners as the HUD blocks.
///
/// Lifecycle is owned by `TranslationWindowController` — this controller
/// renders loading → list → error states and reports back which alternative
/// the user picked.
@MainActor
final class AlternativesPopoverController: NSViewController {

    /// Mirrors `TranslationHUDView.Spec` — kept in sync with the main HUD so
    /// the popover doesn't visually drift from the panel that spawned it.
    private enum Spec {
        static let panelTop    = NSColor(srgbRed: 0x2E/255, green: 0x30/255, blue: 0x36/255, alpha: 1.0)
        static let panelBottom = NSColor(srgbRed: 0x22/255, green: 0x24/255, blue: 0x28/255, alpha: 1.0)
        static let panelBorder = NSColor.white.withAlphaComponent(0.08)
        static let radius: CGFloat = 14

        static let brand300 = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 1)
        static let brand500 = NSColor(srgbRed: 0xD3/255, green: 0x77/255, blue: 0x4D/255, alpha: 1)

        static let fgPrimary   = NSColor.white
        static let fgStrong    = NSColor.white.withAlphaComponent(0.92)
        static let fgMuted     = NSColor.white.withAlphaComponent(0.60)
        static let fgQuiet     = NSColor.white.withAlphaComponent(0.55)

        static let rowBg       = NSColor.white.withAlphaComponent(0.04)
        static let rowBgHover  = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.18)
        static let rowBorder   = NSColor.white.withAlphaComponent(0.08)
        static let rowBorderHover = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.40)
    }

    private static let columnWidth: CGFloat = 320

    private let titleLabel = NSTextField(labelWithString: "ALTERNATIVES FOR")
    private let phraseLabel = NSTextField(labelWithString: "")
    private let stack = NSStackView()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let backgroundLayer = CAGradientLayer()
    private let borderLayer = CAShapeLayer()

    /// Fires when the user clicks one of the alternative rows.
    var onPick: ((String) -> Void)?

    // MARK: - Lifecycle

    override func loadView() {
        let root = HUDPopoverRootView(frame: NSRect(x: 0, y: 0,
                                                    width: Self.columnWidth, height: 200))
        root.wantsLayer = true
        root.layer = CALayer()
        root.layer?.masksToBounds = true
        root.layer?.cornerRadius = Spec.radius
        root.layer?.cornerCurve = .continuous

        backgroundLayer.colors = [Spec.panelTop.cgColor, Spec.panelBottom.cgColor]
        backgroundLayer.startPoint = CGPoint(x: 0.5, y: 1)
        backgroundLayer.endPoint   = CGPoint(x: 0.5, y: 0)
        backgroundLayer.cornerRadius = Spec.radius
        backgroundLayer.cornerCurve = .continuous
        root.layer?.addSublayer(backgroundLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.strokeColor = Spec.panelBorder.cgColor
        borderLayer.lineWidth = 1
        root.layer?.addSublayer(borderLayer)
        root.layoutHandler = { [weak self] bounds in
            self?.backgroundLayer.frame = bounds
            self?.borderLayer.frame = bounds
            self?.borderLayer.path = CGPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: Spec.radius,
                cornerHeight: Spec.radius,
                transform: nil
            )
        }

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = Spec.fgMuted

        phraseLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        phraseLabel.textColor = Spec.fgPrimary
        phraseLabel.lineBreakMode = .byTruncatingMiddle
        phraseLabel.maximumNumberOfLines = 1
        phraseLabel.cell?.usesSingleLineMode = true

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = Spec.fgQuiet
        statusLabel.isHidden = true

        let header = NSStackView(views: [titleLabel, phraseLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 4

        let outer = NSStackView(views: [header, spinner, statusLabel, stack])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 12
        outer.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        outer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(outer)

        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: root.topAnchor),
            outer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            outer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            root.widthAnchor.constraint(equalToConstant: Self.columnWidth),
            stack.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -32)
        ])
        view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Force the popover's container to use dark appearance so its chrome
        // (arrow, border, drop shadow) matches our dark content.
        view.window?.appearance = NSAppearance(named: .darkAqua)
    }

    // MARK: - Public state transitions

    func configure(phrase: String) {
        phraseLabel.stringValue = "\u{201C}\(phrase)\u{201D}"
    }

    func showLoading() {
        clearRows()
        statusLabel.isHidden = true
        spinner.isHidden = false       // explicit — `isDisplayedWhenStopped`
                                        // only controls visibility, not layout
        spinner.startAnimation(nil)
        preferredContentSize = NSSize(width: Self.columnWidth, height: 110)
    }

    func showAlternatives(_ list: [String]) {
        clearRows()
        spinner.stopAnimation(nil)
        spinner.isHidden = true        // remove from the stack's layout flow
                                        // so the rows sit flush under the header
        guard !list.isEmpty else {
            showStatus("No alternatives found.")
            return
        }
        statusLabel.isHidden = true
        for alt in list {
            let row = AlternativeRowView(text: alt)
            row.onClick = { [weak self] in self?.onPick?(alt) }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        view.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: Self.columnWidth,
                                      height: max(140, view.fittingSize.height))
    }

    func showError(_ message: String) {
        clearRows()
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        showStatus(message)
    }

    // MARK: - Internals

    private func showStatus(_ message: String) {
        statusLabel.isHidden = false
        statusLabel.stringValue = message
        preferredContentSize = NSSize(width: Self.columnWidth, height: 110)
    }

    private func clearRows() {
        for v in stack.arrangedSubviews {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
    }
}

// MARK: - Root view that re-positions the gradient on resize

@MainActor
private final class HUDPopoverRootView: NSView {
    var layoutHandler: ((NSRect) -> Void)?

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        layoutHandler?(bounds)
        CATransaction.commit()
    }
}

// MARK: - Single alternative row

@MainActor
private final class AlternativeRowView: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let bgLayer = CALayer()
    private let borderLayer = CAShapeLayer()
    private var isHovered = false
    var onClick: (() -> Void)?

    init(text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = false

        bgLayer.cornerRadius = 8
        bgLayer.cornerCurve = .continuous
        layer?.addSublayer(bgLayer)

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.lineWidth = 1
        layer?.addSublayer(borderLayer)

        label.font = .systemFont(ofSize: 14, weight: .regular)
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.stringValue = text
        label.preferredMaxLayoutWidth = 280
        // `wrappingLabelWithString` creates a label that IS selectable by
        // default — without disabling that, the label eats our mouseDown
        // events and starts a text-selection drag instead of letting the
        // row click through. Belt-and-braces: also block hit-testing on
        // children further down.
        label.isSelectable = false
        label.isEditable = false
        label.allowsEditingTextAttributes = false
        label.refusesFirstResponder = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -9)
        ])
        translatesAutoresizingMaskIntoConstraints = false
        applyHighlight(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Claim every hit inside our bounds — children (label, layers) must
    /// not absorb clicks. If we ever add more child controls, this keeps
    /// the row a single click target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyHighlight(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyHighlight(false)
    }

    override func layout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.layout()
        bgLayer.frame = bounds
        borderLayer.frame = bounds
        borderLayer.path = CGPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 8,
            cornerHeight: 8,
            transform: nil
        )
        CATransaction.commit()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    private func applyHighlight(_ on: Bool) {
        let brand300alpha18 = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.18)
        let brand300alpha40 = NSColor(srgbRed: 0xF7/255, green: 0xB6/255, blue: 0x4D/255, alpha: 0.40)
        bgLayer.backgroundColor = (on ? brand300alpha18 : NSColor.white.withAlphaComponent(0.04)).cgColor
        borderLayer.strokeColor = (on ? brand300alpha40 : NSColor.white.withAlphaComponent(0.08)).cgColor
    }

    // The press-and-release loop avoids `nextEvent(matching:)`: when the user
    // mouseDowns inside our bounds AppKit automatically routes mouseDragged
    // and mouseUp to the same view until the button is released, so we can
    // rely on the standard responder methods. Less risk of starving the
    // popover's own event-loop than a synchronous `nextEvent` pump.
    override func mouseDown(with event: NSEvent) {
        applyHighlight(true)
    }

    override func mouseDragged(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        applyHighlight(bounds.contains(local))
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(local)
        applyHighlight(isHovered && inside)
        if inside { onClick?() }
    }
}
