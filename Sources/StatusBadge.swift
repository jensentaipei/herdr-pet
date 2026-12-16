import AppKit

// MARK: - Status icons

/// Session states as icons, drawn as views rather than emoji so they can be colored and animated:
/// working spins, waiting for you flips an hourglass, the others are system symbols.
enum StatusBadge: Equatable {
    case spinner, hourglass, question, warning, check

    static let size: CGFloat = 14
    static let cream = NSColor(calibratedRed: 0.95, green: 0.91, blue: 0.82, alpha: 1)   // Herdr's logo

    init?(_ state: PetState) {
        switch state {
        case .working: self = .spinner
        case .blocked: self = .hourglass
        case .asking: self = .question
        case .failed: self = .warning
        case .done: self = .check
        case .idle: return nil
        }
    }

    /// A system symbol in `color`, or a template (follows the surrounding text color) for nil.
    static func symbol(_ name: String, color: NSColor?, pointSize: CGFloat = 12) -> NSImage? {
        var config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        if let color { config = config.applying(NSImage.SymbolConfiguration(paletteColors: [color])) }
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    /// The icon as a view, centered on `c`, on a dark background.
    func view(centeredAt c: NSPoint) -> NSView {
        let frame = NSRect(x: c.x - Self.size / 2, y: c.y - Self.size / 2, width: Self.size, height: Self.size)
        switch self {
        case .spinner: return Self.spinner(in: frame)
        case .hourglass: return Self.hourglass(in: frame)
        case .question: return Self.still("questionmark", color: .systemOrange, centeredAt: c)
        case .warning: return Self.still("exclamationmark.triangle", color: .systemRed, centeredAt: c)
        case .check: return Self.still("checkmark", color: .systemGreen, centeredAt: c)
        }
    }

    /// A still symbol at its own size (wide ones like the triangle spill over a little rather
    /// than being shrunk, so all symbols look the same size).
    private static func still(_ name: String, color: NSColor, centeredAt c: NSPoint) -> NSView {
        guard let image = symbol(name, color: color) else { return NSView() }
        let view = NSImageView(frame: NSRect(x: c.x - image.size.width / 2, y: c.y - image.size.height / 2,
                                             width: image.size.width, height: image.size.height))
        view.image = image
        view.imageScaling = .scaleNone
        return view
    }

    /// The hourglass in cream, flipping over, pausing, flipping back, pausing.
    private static func hourglass(in frame: NSRect) -> NSView {
        let view = NSView(frame: frame)
        guard let image = symbol("hourglass", color: cream) else { return view }
        view.wantsLayer = true
        let glass = CALayer()
        glass.frame = CGRect(origin: .zero, size: frame.size)   // rotates about its center
        glass.contents = image
        glass.contentsGravity = .resizeAspect
        glass.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        let flip = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        flip.values = [0, Double.pi, Double.pi, 2 * Double.pi, 2 * Double.pi]
        flip.keyTimes = [0, 0.2, 0.5, 0.7, 1]
        let ease = CAMediaTimingFunction(name: .easeInEaseOut), hold = CAMediaTimingFunction(name: .linear)
        flip.timingFunctions = [ease, hold, ease, hold]
        flip.duration = 2.4
        flip.repeatCount = .infinity
        glass.add(flip, forKey: "flip")
        view.layer?.addSublayer(glass)
        return view
    }

    /// The system's spinning loading indicator, filtered whiter and bolder (it's grey and can't be tinted).
    private static func spinner(in frame: NSRect) -> NSView {
        let spinner = NSProgressIndicator(frame: frame)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.wantsLayer = true
        spinner.layerUsesCoreImageFilters = true
        if let white = CIFilter(name: "CIColorMatrix") {
            white.setDefaults()
            for v in ["inputRVector", "inputGVector", "inputBVector"] { white.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: v) }
            white.setValue(CIVector(x: 0, y: 0, z: 0, w: 1.6), forKey: "inputAVector")
            white.setValue(CIVector(x: 1, y: 1, z: 1, w: 0), forKey: "inputBiasVector")
            spinner.contentFilters = [white]
        }
        spinner.startAnimation(nil)
        return spinner
    }

    /// Still icons for the right-click menu (menus don't animate), all on the same 16×16 canvas so
    /// the titles line up. Hourglass, working and idle follow the menu's text color, since cream or
    /// white would vanish on a light menu.
    static func menuImage(_ state: PetState) -> NSImage? {
        let (name, color): (String, NSColor?)
        switch state {
        case .blocked: (name, color) = ("hourglass", nil)
        case .asking: (name, color) = ("questionmark", .systemOrange)
        case .failed: (name, color) = ("exclamationmark.triangle", .systemRed)
        case .done: (name, color) = ("checkmark", .systemGreen)
        case .working: (name, color) = ("ellipsis", nil)
        case .idle: (name, color) = ("moon.zzz", nil)
        }
        guard let image = symbol(name, color: color) else { return nil }
        let canvas = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            image.draw(in: NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2,
                                  width: image.size.width, height: image.size.height))
            return true
        }
        canvas.isTemplate = color == nil
        return canvas
    }
}
