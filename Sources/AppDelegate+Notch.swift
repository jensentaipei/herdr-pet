import AppKit

extension AppDelegate {
    // MARK: Notch

    /// The chosen display if it's connected; otherwise (or on automatic) the one with a notch,
    /// else the main (menu bar) display.
    func notchScreen() -> NSScreen? {
        if let name = notchScreenName, let chosen = NSScreen.screens.first(where: { $0.localizedName == name }) {
            return chosen
        }
        return NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens.first
    }

    /// The notch in screen coordinates; without one, a pretend notch in the middle of the menu bar.
    func notchRect(on screen: NSScreen) -> NSRect {
        let f = screen.frame
        if screen.safeAreaInsets.top > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            return NSRect(x: l.maxX, y: f.maxY - screen.safeAreaInsets.top,
                          width: r.minX - l.maxX, height: screen.safeAreaInsets.top)
        }
        let h = max(f.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
        let w: CGFloat = 180
        return NSRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h)
    }

    /// Nothing going on: just the notch row with the logo. Otherwise also one line per session below.
    /// Size changes spring into place unless `animated` is false.
    func layoutNotch(animated: Bool = true) {
        guard let screen = notchScreen() else { return }
        let n = notchRect(on: screen)
        let count = notchView.lineCount
        let w = notchView.preferredWidth(notchWidth: n.width, notchHeight: n.height)
        let h = notchView.height(width: w, notchHeight: n.height)
        // Nothing going on: widen only to the left, just enough for the logo.
        let ear = notchView.earWidth(notchHeight: n.height)
        let frame = count == 0 && !notchView.hasCounts ? NSRect(x: n.minX - ear, y: n.minY, width: n.width + ear, height: n.height)
                               : NSRect(x: n.midX - w / 2, y: n.maxY - h, width: w, height: h)
        notchView.notch = NSRect(x: n.minX - frame.minX, y: 0, width: n.width, height: n.height)
        // The window covers the top of the screen and stays put; only the outline inside it moves.
        let sf = screen.frame
        let band = NSRect(x: sf.minX, y: sf.maxY - sf.height * 0.6, width: sf.width, height: sf.height * 0.6)
        // Compared with what was asked for last time: the window server may nudge the actual frame.
        let moved = notchBand != band
        if moved {
            notchPanel.setFrame(band, display: true)
            notchBand = band
            log("notch window → \(band), actual \(notchPanel.frame)")
        }
        let wf = notchPanel.frame   // place things against where the window really is
        let local = NSRect(x: frame.minX - wf.minX, y: frame.minY - wf.minY, width: frame.width, height: frame.height)
        notchHost.show(local, animated: animated && !moved)
    }

    /// How many sessions are in each state, most urgent first, each with its badge.
    func notchCounts() -> [NotchCount] {
        let marks: [(PetState, StatusBadge?, String)] = [(.blocked, .hourglass, ""), (.asking, .question, ""), (.failed, .warning, ""),
                                                        (.done, .check, ""), (.working, .spinner, "")]
        return marks.compactMap { state, badge, icon in
            let n = sessions.filter { $0.state == state }.count
            return n > 0 ? NotchCount(badge: badge, text: "\(icon)\(n)") : nil
        }
    }

    /// The bubbles' sessions as notch lines.
    func notchLines() -> [NotchLine] {
        // The bubbles' content, so both displays always say the same; one line of description here,
        // or none when set to titles only.
        bubbleItems().map {
            NotchLine(sessionId: $0.sessionId, title: $0.title, desc: $0.desc,
                      descLines: notchTitleOnly ? 0 : min($0.descLines, 1), badge: $0.badge)
        }
    }

    /// Shows the desktop pet or the notch, whichever is chosen.
    func applyDisplay() {
        if notchMode {
            panel.orderOut(nil)
            refreshBubbles(force: true)
            layoutNotch(animated: false)
            notchPanel.orderFrontRegardless()
        } else {
            notchPanel.orderOut(nil)
            refreshBubbles(force: true)
            layout()
            panel.orderFrontRegardless()
        }
    }
}
