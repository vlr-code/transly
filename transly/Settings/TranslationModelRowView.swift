import AppKit

/// One model in the Models window list. Adapted from Dictly's `ModelRowView`.
///
/// Layout:
///   ● status-dot   Display name   ‹tier badge›
///                  size · notes                              [ action ] [ trash ]
///   ───────────────────────── progress fill ─────────────────────────
///
/// Status dot reflects: active (brand) / downloaded (good) / not-downloaded (mute) /
/// downloading (brand, pulsing).
@MainActor
final class TranslationModelRowView: NSView {

    enum State {
        case notDownloaded
        case downloading(progress: Double)
        case downloaded
        case active
        case error(String)
    }

    let model: TranslationModelInfo

    private let dotLayer = CALayer()
    private let dotPulse = CALayer()
    private let title = NSTextField(labelWithString: "")
    private let qualityBadge = NSTextField(labelWithString: "")
    private let recommendedBadge = NSTextField(labelWithString: " RECOMMENDED ")
    private let info  = NSTextField(labelWithString: "")
    private let actionButton: BrandButton
    private let trashButton = NSButton(title: "", target: nil, action: nil)
    private let progressTrack = CALayer()
    private let progressFill  = CAGradientLayer()
    private let progressHost  = NSView()

    /// Whether this is the recommended model for the user's Mac (auto-picked
    /// based on physical RAM). Drives the green pill in the title row.
    let isRecommended: Bool

    var onDownload: ((TranslationModelInfo) -> Void)?
    var onUse:      ((TranslationModelInfo) -> Void)?
    var onDelete:   ((TranslationModelInfo) -> Void)?

    init(model: TranslationModelInfo, isRecommended: Bool = false) {
        self.model = model
        self.isRecommended = isRecommended
        self.actionButton = BrandButton(title: "Download", variant: .secondary, size: .sm)
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        layer?.backgroundColor = DesignTokens.card.cgColor
        layer?.cornerRadius = DesignTokens.radius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = DesignTokens.paperBorder.cgColor

        setupDot()
        setupLabels()
        setupProgress()
        setupTrash()
        setupLayout()
        actionButton.target = self
        actionButton.action = #selector(actionTapped(_:))
        trashButton.target = self
        trashButton.action = #selector(trashTapped(_:))

        apply(.notDownloaded)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var lastState: State = .notDownloaded

    func apply(_ state: State) {
        lastState = state
        switch state {
        case .downloading: break
        default: restoreInfoSubtitle()
        }

        switch state {
        case .notDownloaded:
            setDot(color: DesignTokens.inkMute, pulse: false)
            actionButton.title = "Download"
            actionButton.setVariant(.secondary, animated: false)
            actionButton.isEnabled = true
            trashButton.isHidden = true
            progressHost.isHidden = true

        case .downloading(let p):
            setDot(color: DesignTokens.brand500, pulse: true)
            actionButton.title = "Downloading"
            actionButton.setVariant(.ghost, animated: false)
            actionButton.isEnabled = false
            trashButton.isHidden = true
            progressHost.isHidden = false
            updateProgressFill(p)
            updateDownloadingSubtitle(progress: p)

        case .downloaded:
            setDot(color: DesignTokens.good, pulse: false)
            actionButton.title = "Use"
            actionButton.setVariant(.brand, animated: false)
            actionButton.isEnabled = true
            trashButton.isHidden = false
            progressHost.isHidden = true

        case .active:
            setDot(color: DesignTokens.brand500, pulse: false)
            actionButton.title = "Active"
            actionButton.setVariant(.success, animated: false)
            actionButton.isEnabled = false
            trashButton.isHidden = true       // don't let the user delete the in-use model
            progressHost.isHidden = true

        case .error(let msg):
            setDot(color: DesignTokens.danger, pulse: false)
            actionButton.title = "Retry"
            actionButton.setVariant(.secondary, animated: false)
            actionButton.isEnabled = true
            trashButton.isHidden = true
            progressHost.isHidden = true
            info.stringValue = "Failed: \(msg)"
            info.textColor = DesignTokens.danger
        }
    }

    // MARK: - Setup

    private func setupDot() {
        dotPulse.cornerRadius = 8
        dotPulse.backgroundColor = DesignTokens.brand500.cgColor
        dotPulse.opacity = 0
        dotLayer.cornerRadius = 4
    }

    private func setupLabels() {
        title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        title.textColor = DesignTokens.ink
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.cell?.usesSingleLineMode = true
        title.stringValue = model.displayName
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)

        // Quality stars badge. Five rounded glyphs: filled in brand-orange
        // for the model's quality grade, hollow for the rest.
        qualityBadge.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        qualityBadge.textColor = DesignTokens.brand500
        qualityBadge.wantsLayer = true
        qualityBadge.layer?.cornerRadius = 4
        qualityBadge.layer?.backgroundColor = DesignTokens.brand300.withAlphaComponent(0.16).cgColor
        qualityBadge.stringValue = " \(Self.starsString(grade: model.qualityGrade)) "
        qualityBadge.alignment = .center
        qualityBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        qualityBadge.setContentHuggingPriority(.required, for: .horizontal)
        qualityBadge.toolTip = "Translation quality: \(model.qualityGrade)/5"

        recommendedBadge.font = NSFont.monospacedSystemFont(ofSize: 9, weight: .bold)
        recommendedBadge.textColor = DesignTokens.goodInk
        recommendedBadge.wantsLayer = true
        recommendedBadge.layer?.cornerRadius = 4
        recommendedBadge.layer?.backgroundColor = DesignTokens.good.withAlphaComponent(0.16).cgColor
        recommendedBadge.alignment = .center
        recommendedBadge.isHidden = !isRecommended
        recommendedBadge.toolTip = "Best fit for your Mac's available memory"
        recommendedBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        recommendedBadge.setContentHuggingPriority(.required, for: .horizontal)

        info.font = NSFont.systemFont(ofSize: 11)
        info.textColor = DesignTokens.inkDim
        info.lineBreakMode = .byTruncatingTail
        info.maximumNumberOfLines = 1
        info.cell?.usesSingleLineMode = true
        info.stringValue = Self.subtitle(for: model)
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    /// "1.9 GB · Fast · 8 GB RAM — Balanced speed/quality…"
    private static func subtitle(for model: TranslationModelInfo) -> String {
        var parts: [String] = [
            formattedSize(model.approximateSizeMB),
            model.speedLabel,
            "\(model.recommendedRAMGB) GB RAM"
        ]
        if !model.notes.isEmpty { parts.append(model.notes) }
        return parts.joined(separator: " · ")
    }

    /// "★★★☆☆" — `grade` filled stars, then hollow ones, 5 total.
    static func starsString(grade: Int) -> String {
        let g = max(0, min(5, grade))
        return String(repeating: "\u{2605}", count: g)
            + String(repeating: "\u{2606}", count: 5 - g)
    }

    static func formattedSize(_ mb: Int) -> String {
        mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB"
    }

    private func setupProgress() {
        progressHost.wantsLayer = true
        progressHost.translatesAutoresizingMaskIntoConstraints = false
        progressHost.heightAnchor.constraint(equalToConstant: 3).isActive = true
        progressHost.isHidden = true
        progressTrack.backgroundColor = DesignTokens.paperBorder.cgColor
        progressTrack.cornerRadius = 1.5
        progressFill.colors = DesignTokens.brandGradientColors()
        progressFill.startPoint = CGPoint(x: 0, y: 0.5)
        progressFill.endPoint   = CGPoint(x: 1, y: 0.5)
        progressFill.cornerRadius = 1.5
        progressHost.layer?.addSublayer(progressTrack)
        progressHost.layer?.addSublayer(progressFill)
    }

    private func setupTrash() {
        trashButton.bezelStyle = .regularSquare
        trashButton.isBordered = false
        trashButton.image = NSImage(systemSymbolName: "trash",
                                     accessibilityDescription: "Delete model")
        trashButton.contentTintColor = DesignTokens.inkMute
        trashButton.translatesAutoresizingMaskIntoConstraints = false
        trashButton.widthAnchor.constraint(equalToConstant: 22).isActive = true
        trashButton.heightAnchor.constraint(equalToConstant: 22).isActive = true
        trashButton.toolTip = "Delete from disk"
        trashButton.isHidden = true
    }

    private func setupLayout() {
        let dotHost = NSView()
        dotHost.wantsLayer = true
        dotHost.translatesAutoresizingMaskIntoConstraints = false
        dotHost.widthAnchor.constraint(equalToConstant: 18).isActive = true
        dotHost.heightAnchor.constraint(equalToConstant: 18).isActive = true
        dotPulse.frame = NSRect(x: 1, y: 1, width: 16, height: 16)
        dotLayer.frame = NSRect(x: 5, y: 5, width: 8, height: 8)
        dotHost.layer?.addSublayer(dotPulse)
        dotHost.layer?.addSublayer(dotLayer)

        let titleRow = NSStackView(views: [title, qualityBadge, recommendedBadge])
        titleRow.orientation = .horizontal
        titleRow.alignment = .firstBaseline
        titleRow.spacing = 6
        titleRow.distribution = .fill

        let textCol = NSStackView(views: [titleRow, info])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 4
        textCol.distribution = .fill
        textCol.translatesAutoresizingMaskIntoConstraints = false

        let actions = NSStackView(views: [actionButton, trashButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 6
        actions.distribution = .fill
        actions.translatesAutoresizingMaskIntoConstraints = false
        actions.setContentHuggingPriority(.required, for: .horizontal)
        actions.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(dotHost)
        addSubview(textCol)
        addSubview(actions)
        addSubview(progressHost)

        NSLayoutConstraint.activate([
            dotHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            dotHost.topAnchor.constraint(equalTo: topAnchor, constant: 14),

            textCol.leadingAnchor.constraint(equalTo: dotHost.trailingAnchor, constant: 10),
            textCol.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            textCol.bottomAnchor.constraint(lessThanOrEqualTo: progressHost.topAnchor, constant: -6),
            textCol.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -12),

            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            actions.centerYAnchor.constraint(equalTo: centerYAnchor),

            progressHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            progressHost.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            progressHost.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])
    }

    override func layout() {
        super.layout()
        progressTrack.frame = progressHost.bounds
    }

    private func updateProgressFill(_ progress: Double) {
        let clamped = max(0, min(1, progress))
        let target = progressHost.bounds.width * CGFloat(clamped)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.2)
        CATransaction.setAnimationTimingFunction(DesignTokens.easeOut)
        progressFill.frame = CGRect(x: 0, y: 0,
                                     width: target,
                                     height: progressHost.bounds.height)
        CATransaction.commit()
    }

    private func setDot(color: NSColor, pulse: Bool) {
        dotLayer.backgroundColor = color.cgColor
        let key = "row.dot.pulse"
        dotPulse.removeAnimation(forKey: key)
        if pulse {
            dotPulse.backgroundColor = color.withAlphaComponent(0.55).cgColor
            dotPulse.opacity = 1
            let group = CAAnimationGroup()
            group.duration = 1.4
            group.repeatCount = .greatestFiniteMagnitude
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.6
            scale.toValue = 1.4
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = [0.55, 0.0]
            opacity.keyTimes = [0.0, 1.0]
            group.animations = [scale, opacity]
            dotPulse.add(group, forKey: key)
        } else {
            dotPulse.opacity = 0
        }
    }

    private func updateDownloadingSubtitle(progress: Double) {
        let pct = Int((progress * 100).rounded())
        let totalMB = Double(model.approximateSizeMB)
        let doneMB = (totalMB * progress).rounded()
        info.stringValue = String(format: "Downloading %d%% · %.0f MB / %.0f MB", pct, doneMB, totalMB)
        info.textColor = DesignTokens.inkDim
    }

    private func restoreInfoSubtitle() {
        info.stringValue = Self.subtitle(for: model)
        info.textColor = DesignTokens.inkDim
    }

    @objc private func actionTapped(_ sender: Any?) {
        switch lastState {
        case .notDownloaded, .error:
            onDownload?(model)
        case .downloaded:
            onUse?(model)
        default:
            break
        }
    }
    @objc private func trashTapped(_ sender: Any?) { onDelete?(model) }
}
