import AppKit

// MARK: - View

struct BubbleItem: Equatable {
    var badge: StatusBadge? = nil   // drawn before the title
    let sessionId: String?   // nil: not tied to a session (the "+N more" bubble)
    let title: String
    let desc: String?
    let descLines: Int
}

/// Rounded bubble: bold title and lighter description, padded on all sides.
final class BubbleView: NSView {
    static let padH: CGFloat = 14
    static let padV: CGFloat = 10
    static let gap: CGFloat = 4

    private let titleLabel: NSTextField
    private let descLabel: NSTextField?
    private var titleSize = NSSize.zero
    private var descSize = NSSize.zero

    override var isFlipped: Bool { true }

    init(item: BubbleItem, maxWidth: CGFloat) {
        titleLabel = NSTextField(labelWithString: item.title)
        let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.font = titleFont
        titleLabel.textColor = .white
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true

        if let desc = item.desc, !desc.isEmpty {
            let d = NSTextField(labelWithString: desc)
            d.font = .systemFont(ofSize: 11.5, weight: .regular)
            d.textColor = NSColor(white: 1, alpha: 0.72)
            d.maximumNumberOfLines = item.descLines
            d.lineBreakMode = .byWordWrapping
            d.cell?.wraps = true
            d.cell?.truncatesLastVisibleLine = true
            descLabel = d
        } else {
            descLabel = nil
        }
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.88).cgColor
        layer?.cornerRadius = 10

        // Keep the description height stable as its text changes.
        let inner = maxWidth - Self.padH * 2
        let indent: CGFloat = item.badge == nil ? 0 : StatusBadge.size + 6   // room for the status icon
        let titleLineH = ceil(NSLayoutManager().defaultLineHeight(for: titleFont))
        let titleWidth = (item.title as NSString).size(withAttributes: [.font: titleFont]).width
        titleSize = NSSize(width: inner - indent, height: titleWidth > inner - indent ? titleLineH * 2 : titleLineH)
        titleLabel.preferredMaxLayoutWidth = inner - indent
        addSubview(titleLabel)
        if let badge = item.badge {
            addSubview(badge.view(centeredAt: NSPoint(x: Self.padH + StatusBadge.size / 2, y: Self.padV + titleLineH / 2)))
        }

        let descFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        let descLineH = ceil(NSLayoutManager().defaultLineHeight(for: descFont))
        descSize = NSSize(width: inner, height: descLineH * CGFloat(item.descLines))
        if let d = descLabel {
            d.preferredMaxLayoutWidth = inner
            addSubview(d)
        }

        let w = maxWidth
        // No description: title only, no reserved empty lines.
        let h = Self.padV * 2 + titleSize.height + (descLabel != nil && item.descLines > 0 ? Self.gap + descSize.height : 0)
        setFrameSize(NSSize(width: w, height: h))

        let innerW = w - Self.padH * 2
        titleLabel.frame = NSRect(x: Self.padH + indent, y: Self.padV, width: innerW - indent, height: titleSize.height)
        descLabel?.frame = NSRect(x: Self.padH, y: Self.padV + titleSize.height + Self.gap,
                                  width: innerW, height: descSize.height)
    }

    required init?(coder: NSCoder) { fatalError() }
}
