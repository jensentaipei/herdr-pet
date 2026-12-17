import AppKit

/// One session in the notch, like a bubble: status icon and name, then what's going on below in grey.
struct NotchLine: Equatable {
    let sessionId: String?   // nil: not tied to a session (the "+N more" line)
    let title: String
    let desc: String?
    let descLines: Int              // at most this many lines of desc
    var badge: StatusBadge? = nil   // the session's status
}


/// One count beside the notch: "✅2", or a badge and "2".
struct NotchCount: Equatable {
    let badge: StatusBadge?
    let text: String
}

/// The notch display: the notch widens a little, with herdr-pet's logo left of the camera. With active
/// sessions, how many are in each state goes right of the camera and one line per session below.
final class NotchView: NSView {
    static let maxWidth: CGFloat = 560   // longer lines get cut off with "…"
    static let pad: CGFloat = 14
    static let corner: CGFloat = 14

    private var lines: [NotchLine] = []
    private var counts: [NotchCount] = []
    private var labels: [NSView] = []
    private var hitRects: [NSRect] = []   // one per line
    /// Herdr's app icon, beside the camera.
    var logo: NSImage?
    /// The notch (or the pretend one) in view coordinates: top of the view, centered.
    var notch = NSRect.zero
    /// Clicked shut from the middle: only the notch row (logo and counts) shows.
    var collapsed = false
    private var shownLines: [NotchLine] { collapsed ? [] : lines }
    var lineCount: Int { shownLines.count }
    var hasCounts: Bool { !counts.isEmpty }

    var onClick: ((String?) -> Void)?   // session id of the clicked line, nil for the notch row
    var onRightClick: ((NSEvent) -> Void)?
    var onToggle: (() -> Void)?   // the middle (the camera) was clicked with sessions listed

    override var isFlipped: Bool { true }

    /// Room beside the camera for the logo (left) and the counts (right).
    func earWidth(notchHeight: CGFloat) -> CGFloat {
        let parts = counts.map(countWidth).reduce(0, +) + CGFloat(max(counts.count - 1, 0)) * 8
        return max(notchHeight - 8, parts) + 12 + Self.pad
    }

    /// One count's width: its badge, then its text (+6: the label's own inset, or it gets cut to "…").
    private func countWidth(_ c: NotchCount) -> CGFloat {
        (c.badge == nil ? 0 : StatusBadge.size + 3) + ceil(styled(c.text, bold: true).size().width) + 6
    }

    static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    static let descFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    static let titleH = ceil(NSLayoutManager().defaultLineHeight(for: titleFont))
    static let descLineH = ceil(NSLayoutManager().defaultLineHeight(for: descFont))
    static let rowGap: CGFloat = 8

    private func indent(_ line: NotchLine) -> CGFloat { line.badge == nil ? 0 : StatusBadge.size + 6 }

    /// Wide enough for the notch row and for the longest title or description (which wraps past the cap).
    func preferredWidth(notchWidth: CGFloat, notchHeight: CGFloat) -> CGFloat {
        let ear = earWidth(notchHeight: notchHeight)
        let longest = shownLines.map { line -> CGFloat in
            let t = styled(line.title, bold: true).size().width
            let d = line.desc.map { descText($0).size().width } ?? 0
            return ceil(max(t, d)) + 6 + indent(line)
        }.max() ?? 0
        // The cap only wraps and cuts session lines; the counts beside the notch always fit.
        return max(notchWidth + ear * 2, min(longest + Self.pad * 2, Self.maxWidth))
    }

    /// A line's description as a wrapping label, like a bubble's: at most `descLines` lines, the last
    /// one that fits ending in "…". Nil without a description.
    private func descLabel(_ line: NotchLine, width: CGFloat) -> NSTextField? {
        guard let d = line.desc, !d.isEmpty, line.descLines > 0 else { return nil }
        let label = NSTextField(wrappingLabelWithString: d)
        label.font = Self.descFont
        label.textColor = NSColor(white: 1, alpha: 0.65)
        label.maximumNumberOfLines = line.descLines
        label.cell?.truncatesLastVisibleLine = true
        label.preferredMaxLayoutWidth = width
        // Ask the label itself: it has its own insets, so measuring the bare text comes up short.
        let h = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0
        label.frame = NSRect(x: 0, y: 0, width: width, height: ceil(h))
        return label
    }

    private func descHeight(_ line: NotchLine, width: CGFloat) -> CGFloat {
        descLabel(line, width: width)?.frame.height ?? 0
    }

    /// Height of the whole view at `width`: the notch row, then each line's title and description.
    func height(width: CGFloat, notchHeight: CGFloat) -> CGFloat {
        guard !shownLines.isEmpty else { return notchHeight }
        let rows = shownLines.map { line in
            Self.titleH + { let d = descHeight(line, width: width - Self.pad * 2 - indent(line)); return d > 0 ? d + 2 : 0 }()
        }
        return notchHeight + 6 + rows.reduce(0, +) + Self.rowGap * CGFloat(rows.count - 1) + 10
    }

    /// Takes new content if it changed. Returns true if layout is needed.
    func setLines(_ new: [NotchLine], counts newCounts: [NotchCount], force: Bool = false) -> Bool {
        guard !pressing, force || new != lines || newCounts != counts else { return false }
        lines = new
        counts = newCounts
        return true
    }

    /// Places the text. Call after the frame and `notch` are set.
    func arrange() {
        labels.forEach { $0.removeFromSuperview() }
        labels = []
        hitRects = []
        guard !lines.isEmpty || !counts.isEmpty else { needsDisplay = true; return }
        let w = bounds.width
        // Notch row: the logo is drawn in draw(); the counts go right of the camera.
        var x = notch.maxX + 12
        for c in counts {
            if let b = c.badge {
                addBadge(b, at: NSPoint(x: x, y: notch.midY))
                x += StatusBadge.size + 3
            }
            let tw = ceil(styled(c.text, bold: true).size().width) + 6
            addLabel(styled(c.text, bold: true), in: NSRect(x: x, y: 0, width: tw, height: notch.height), align: .left)
            x += tw + 8
        }
        var y = notch.maxY + 6
        for line in shownLines {
            let top = y
            if let b = line.badge { addBadge(b, at: NSPoint(x: Self.pad, y: y + Self.titleH / 2)) }
            let left = Self.pad + indent(line), width = w - left - Self.pad
            addLabel(styled(line.title, bold: true), in: NSRect(x: left, y: y, width: width, height: Self.titleH), align: .left)
            y += Self.titleH
            if let label = descLabel(line, width: width) {
                label.setFrameOrigin(NSPoint(x: left, y: y + 2))
                addSubview(label)
                labels.append(label)
                y += label.frame.height + 2
            }
            hitRects.append(NSRect(x: 0, y: top - Self.rowGap / 2, width: w, height: y - top + Self.rowGap))
            y += Self.rowGap
        }
        needsDisplay = true
    }

    private func descText(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: Self.descFont, .foregroundColor: NSColor(white: 1, alpha: 0.65)])
    }

    private func styled(_ text: String, bold: Bool) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: bold ? .semibold : .regular),
            .foregroundColor: bold ? NSColor.white : NSColor(white: 1, alpha: 0.65),
        ])
    }

    /// A status icon, left edge at `p.x`, centered on `p.y`.
    private func addBadge(_ badge: StatusBadge, at p: NSPoint) {
        let view = badge.view(centeredAt: NSPoint(x: p.x + StatusBadge.size / 2, y: p.y))
        addSubview(view)
        labels.append(view)
    }

    /// One line of text, vertically centered in `rect`, cut off with "…" if too long.
    private func addLabel(_ text: NSAttributedString, in rect: NSRect, align: NSTextAlignment) {
        let para = NSMutableParagraphStyle()
        para.alignment = align
        para.lineBreakMode = .byTruncatingTail
        let t = NSMutableAttributedString(attributedString: text)
        t.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: t.length))
        let label = NSTextField(labelWithAttributedString: t)
        label.maximumNumberOfLines = 1
        let h = label.intrinsicContentSize.height
        label.frame = NSRect(x: rect.minX, y: rect.midY - h / 2, width: max(rect.width, 0), height: h)
        addSubview(label)
        labels.append(label)
    }

    override func draw(_ dirtyRect: NSRect) {
        // The black outline is NotchHost's; this just adds the logo.
        if let logo {
            let size = notch.height - 8
            let r = NSRect(x: notch.minX - 12 - size, y: (notch.height - size) / 2, width: size, height: size)
            logo.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    /// Line under the cursor when the button went down (lines may change before mouse-up).
    private var pressedTarget: String?
    private var pressedMiddle = false
    private(set) var pressing = false

    override func mouseDown(with event: NSEvent) {
        pressing = true
        let p = convert(event.locationInWindow, from: nil)
        pressedTarget = hitRects.firstIndex { $0.contains(p) }.flatMap { shownLines[$0].sessionId }   // notch row: nil
        pressedMiddle = notch.contains(p) && !lines.isEmpty
    }

    override func mouseUp(with event: NSEvent) {
        pressing = false
        guard event.clickCount <= 1 else { return }
        if pressedMiddle { onToggle?(); return }
        onClick?(pressedTarget)
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick?(event) }
}

/// The notch window's content. The window stays put over the top of the screen (its clear parts
/// let clicks through). Inside it, a black shape springs between sizes when the notch view grows
/// or shrinks. The notch view itself never moves: it sits at its final spot, and a mask the same
/// shape as the black one, animated alongside it, decides how much of it shows.
final class NotchHost: NSView {
    private let shape = NSView()     // the black outline
    private let holder = NSView()    // holds the notch view where it ends up; masked
    private let mask = CALayer()
    private var shown = NSRect.zero  // the outline's current target, this view's coordinates
    let content: NotchView

    static let duration: CFTimeInterval = 0.45
    static let curve = CAMediaTimingFunction(controlPoints: 0.34, 1.4, 0.64, 1)   // overshoots a little: a bounce

    init(content: NotchView) {
        self.content = content
        super.init(frame: .zero)
        shape.wantsLayer = true
        shape.layer?.backgroundColor = NSColor.black.cgColor
        shape.layer?.cornerRadius = NotchView.corner
        addSubview(shape)
        holder.wantsLayer = true
        mask.backgroundColor = NSColor.black.cgColor
        mask.cornerRadius = NotchView.corner
        holder.layer?.mask = mask
        addSubview(holder)
        holder.addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Shows the notch view at `rect` (this view's coordinates), the outline springing there.
    func show(_ rect: NSRect, animated: Bool) {
        // Taller by the corner radius, past the top of the screen: only the bottom corners show round.
        let outline = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + NotchView.corner)
        let from = shown == .zero ? outline : shown
        shown = outline

        holder.frame = rect
        content.frame = holder.bounds
        content.arrange()

        // The mask lives in the holder's coordinates.
        func inHolder(_ r: NSRect) -> CGRect { r.offsetBy(dx: -rect.minX, dy: -rect.minY) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = inHolder(outline)
        CATransaction.commit()

        guard animated, from != outline else {
            shape.frame = outline
            return
        }
        for (key, a, b) in [("bounds", NSValue(rect: NSRect(origin: .zero, size: from.size)), NSValue(rect: NSRect(origin: .zero, size: outline.size))),
                            ("position", NSValue(point: NSPoint(x: inHolder(from).midX, y: inHolder(from).midY)),
                                         NSValue(point: NSPoint(x: inHolder(outline).midX, y: inHolder(outline).midY)))] {
            let anim = CABasicAnimation(keyPath: key)
            anim.fromValue = a
            anim.toValue = b
            anim.duration = Self.duration
            anim.timingFunction = Self.curve
            mask.add(anim, forKey: key)
        }
        shape.frame = from
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Self.duration
            ctx.timingFunction = Self.curve
            shape.animator().frame = outline
        }
    }

    /// Only the black outline takes clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        shown.contains(convert(point, from: superview)) ? content : nil
    }
}
