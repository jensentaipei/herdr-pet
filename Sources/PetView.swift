import AppKit

final class PetView: NSView {
    static let gap: CGFloat = 6

    let spriteLayer = CALayer()
    private var bubbles: [BubbleView] = []
    private var items: [BubbleItem] = []
    private var bubbleWidth: CGFloat = 0

    var onClick: ((String?) -> Void)?   // session id of the clicked bubble, nil for the pet
    var onRightClick: ((NSEvent) -> Void)?
    var onDragStart: (() -> Void)?
    var onDrag: ((CGFloat, CGFloat) -> Void)?   // total offset since mouse-down
    var onMoved: (() -> Void)?
    private var dragStart: NSPoint = .zero
    private var dragged = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = .clear
        spriteLayer.contentsGravity = .resizeAspect
        // No implicit animations: frames and moves happen instantly.
        spriteLayer.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(spriteLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Rebuilds the bubbles when their content (or width) changed. Returns true if layout is needed.
    func setBubbles(_ newItems: [BubbleItem], width: CGFloat, force: Bool = false) -> Bool {
        // Never move bubbles under a pressed mouse; the next poll catches up.
        guard !pressing else { return false }
        guard force || newItems != items || width != bubbleWidth else { return false }
        items = newItems
        bubbleWidth = width
        bubbles.forEach { $0.removeFromSuperview() }
        bubbles = newItems.map { BubbleView(item: $0, maxWidth: width) }
        bubbles.forEach { addSubview($0) }
        return true
    }

    var bubbleHeights: [CGFloat] { bubbles.map(\.frame.height) }

    /// Puts the pet at `sprite` and stacks the first `visible` bubbles above it (or below, when
    /// the pet is at the top of the screen), first = nearest the pet. The rest are hidden:
    /// they didn't fit on screen.
    func arrange(sprite: CGRect, visible: Int, below: Bool) {
        spriteLayer.frame = sprite
        var y = below ? sprite.minY - Self.gap : sprite.maxY + Self.gap
        for (i, b) in bubbles.enumerated() {
            b.isHidden = i >= visible
            if b.isHidden { continue }
            let w = b.frame.width, h = b.frame.height
            // Centered over the pet, but never past the window edges.
            let x = min(max(sprite.midX - w / 2, 4), bounds.width - w - 4)
            if below {
                b.setFrameOrigin(NSPoint(x: x, y: y - h))
                y -= h + Self.gap
            } else {
                b.setFrameOrigin(NSPoint(x: x, y: y))
                y += h + Self.gap
            }
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Clicks on the bubble act like clicks on the pet.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    /// Bubble under the cursor when the button went down: that's what the click is about,
    /// even if bubbles re-layout before mouse-up.
    private var pressedTarget: String?
    private(set) var pressing = false

    override func mouseDown(with event: NSEvent) {
        dragStart = NSEvent.mouseLocation
        dragged = false
        pressing = true
        let p = convert(event.locationInWindow, from: nil)
        pressedTarget = zip(bubbles, items).first { !$0.0.isHidden && $0.0.frame.contains(p) }?.1.sessionId
        onDragStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = NSEvent.mouseLocation
        let dx = p.x - dragStart.x, dy = p.y - dragStart.y
        if abs(dx) + abs(dy) > 3 { dragged = true }
        if dragged { onDrag?(dx, dy) }
    }

    override func mouseUp(with event: NSEvent) {
        pressing = false
        if dragged { onMoved?(); return }
        // A double-click is one click, not two jumps.
        guard event.clickCount <= 1 else { return }
        onClick?(pressedTarget)
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick?(event) }
}
