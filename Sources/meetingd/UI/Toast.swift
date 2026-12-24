import AppKit

/// meetingd's own on-screen prompt, used while macOS notifications are off for meetingd
/// (they can only be switched on by hand: System Settings › Notifications › meetingd).
/// Layout: app icon · title / subtitle / one live line (e.g. "1 dk kaldı")
/// · icon buttons stacked on the right · a small ✕ in the corner. Top-right of the screen
/// with the mouse, above other windows, hidden from screen shares.
final class Toast {
    enum Style { case primary, normal, destructive }
    struct Action {
        let title: String
        var symbol: String? = nil
        var style: Style = .normal
        let run: () -> Void
    }
    /// --notify-test only: let a screenshot see it (normally hidden from shares and captures).
    static var capturable = UserDefaults.standard.bool(forKey: "overlayCapturable")   // tests: screenshots see it

    private var panel: Panel?
    private var hideWork: DispatchWorkItem?
    private var ticker: Timer?
    private var currentID: String?

    /// Replaces the toast on screen (one at a time); hides after `seconds` or on a button.
    /// `live` re-renders the body every 5 s (a countdown).
    func show(id: String, title: String, subtitle: String = "", body: String, actions: [Action], seconds: TimeInterval,
              live: (() -> String)? = nil) {
        hide()
        currentID = id
        let p = Panel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 10),
                      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        p.level = .statusBar
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.sharingType = Toast.capturable ? .readOnly : .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let box = NSVisualEffectView()
        box.material = .popover
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 18
        box.layer?.masksToBounds = true

        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 42).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 42).isActive = true

        let t = label(title, 13.5, .semibold, .labelColor)
        var lines: [NSView] = [t]
        if !subtitle.isEmpty { lines.append(label(subtitle, 11.5, .medium, .secondaryLabelColor)) }
        let b = label(live?() ?? body, 12.5, .semibold, .controlAccentColor)
        lines.append(b)
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let buttons = NSStackView(views: actions.map { a in
            PillButton(a) { [weak self] in a.run(); self?.hide() } as NSView
        })
        buttons.orientation = .vertical
        buttons.alignment = .trailing
        buttons.spacing = 6
        // Text takes the slack, buttons sit flush right (no gap right of the buttons).
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        text.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let row = NSStackView(views: [icon, text] + (actions.isEmpty ? [] : [buttons]))
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 16)
        row.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(row)

        let close = CloseButton { [weak self] in self?.hide() }
        close.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(close)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor), row.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            row.topAnchor.constraint(equalTo: box.topAnchor), row.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            row.widthAnchor.constraint(equalToConstant: 440),
            close.topAnchor.constraint(equalTo: box.topAnchor, constant: 6), close.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
        ])
        p.contentView = box
        p.setContentSize(box.fittingSize)
        // The screen the user is looking at: the one with the mouse (an external display often).
        let mouse = NSEvent.mouseLocation
        if let s = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: s.maxX - p.frame.width - 16, y: s.maxY - p.frame.height - 12))
        }
        p.orderFrontRegardless()
        panel = p
        if let live {
            let tm = Timer(timeInterval: 5, repeats: true) { _ in b.stringValue = live() }
            RunLoop.main.add(tm, forMode: .common)
            ticker = tm
        }
        let w = DispatchWorkItem { [weak self] in if self?.currentID == id { self?.hide() } }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func hide(id: String? = nil) {
        if let id, id != currentID { return }
        hideWork?.cancel()
        ticker?.invalidate(); ticker = nil
        panel?.orderOut(nil)
        panel = nil
        currentID = nil
    }

    private func label(_ s: String, _ size: CGFloat, _ w: NSFont.Weight, _ c: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: size, weight: w)
        l.textColor = c
        l.lineBreakMode = .byTruncatingTail
        return l
    }
}

/// Rounded pill with an SF Symbol and a title; primary = accent fill, destructive = red tint.
private final class PillButton: NSButton {
    private let fire_: () -> Void
    init(_ a: Toast.Action, fire: @escaping () -> Void) {
        fire_ = fire
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 13
        let f = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let (bg, fg): (NSColor, NSColor) = switch a.style {
        case .primary: (.controlAccentColor, .white)
        case .destructive: (NSColor.systemRed.withAlphaComponent(0.16), .systemRed)
        case .normal: (NSColor.labelColor.withAlphaComponent(0.09), .labelColor)
        }
        layer?.backgroundColor = bg.cgColor
        if let s = a.symbol, let img = NSImage(systemSymbolName: s, accessibilityDescription: a.title) {
            image = img.withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            imagePosition = .imageLeading
            imageHugsTitle = true
        }
        contentTintColor = fg
        attributedTitle = NSAttributedString(string: " " + a.title, attributes: [.foregroundColor: fg, .font: f])
        target = self
        action = #selector(go)
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        widthAnchor.constraint(greaterThanOrEqualToConstant: 104).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func go() { fire_() }
}

/// The small ✕ in the corner, like a macOS notification's close button.
private final class CloseButton: NSButton {
    private let fire_: () -> Void
    init(_ fire: @escaping () -> Void) {
        fire_ = fire
        super.init(frame: .zero)
        isBordered = false
        image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        contentTintColor = .tertiaryLabelColor
        target = self
        action = #selector(go)
        toolTip = "Close"
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func go() { fire_() }
}
