import AppKit

extension AppDelegate {
    func refreshHerdr() {
        DispatchQueue.global().async {
            guard var map = loadHerdrMap() else { return }
            if !map.isEmpty {
                for (terminal, info) in loadHerdrTerminalInfo() {
                    map[terminal]?.sessionTitle = info.title
                    map[terminal]?.programState = info.state
                    map[terminal]?.blockingMessage = info.blockingMessage
                }
            }
            let updated = map
            DispatchQueue.main.async { self.herdrMap = updated }
        }
    }

    /// Cursor has no hook for "waiting for approval": while a Cursor tool call hasn't finished,
    /// look at the bottom of its screen for the approval prompt.
    func refreshCursorApprovals() {
        let terminals = sessions.filter { $0.agent == "cursor" && !($0.pendingTools ?? [:]).isEmpty }.compactMap(\.terminal)
        guard !terminals.isEmpty else {
            if !cursorApprovals.isEmpty {
                cursorApprovals = [:]
                poll()
            }
            return
        }
        guard !checkingApprovals else { return }
        checkingApprovals = true
        DispatchQueue.global().async {
            var found: [String: String] = [:]
            for t in terminals {
                if let reason = cursorApprovalPrompt(terminal: t) { found[t] = reason }
            }
            DispatchQueue.main.async {
                self.checkingApprovals = false
                guard found != self.cursorApprovals else { return }
                self.cursorApprovals = found
                self.poll()
            }
        }
    }

    func refreshViewed() {
        // Nothing to mark as seen: don't ask Herdr.
        guard sessions.contains(where: { $0.state.clearsOnClick }) else {
            seenOnScreen = [:]
            return
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "dev.herdr.app" else {
            markViewed(terminal: nil)
            return
        }
        guard !checkingFocus else { return }
        checkingFocus = true
        DispatchQueue.global().async {
            let pane = loadHerdrFocusedPane()
            DispatchQueue.main.async {
                self.checkingFocus = false
                // Herdr may have lost the front while we asked.
                guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "dev.herdr.app" else { return }
                let term = pane.flatMap { p in self.herdrMap?.first { $0.value.pane == p }?.key }
                self.markViewed(terminal: term)
            }
        }
    }

    func markViewed(terminal: String?) {
        var changed = false
        for var s in sessions where s.state.clearsOnClick {
            let onScreen = terminal != nil && s.terminal == terminal
            if onScreen, seenOnScreen[s.sessionId] == nil {
                seenOnScreen[s.sessionId] = Date()
            } else if let since = seenOnScreen[s.sessionId],
                      !onScreen || Date().timeIntervalSince(since) >= Self.seenAfter {
                seenOnScreen[s.sessionId] = nil
                log("\(projectName(s)): '\(s.state.rawValue)' seen on screen, marking seen")
                s.state = .idle
                save(s)
                changed = true
            }
        }
        // Forget sessions that moved on (e.g. a new prompt) so a later 'done' must be seen again.
        let clearable = Set(sessions.filter { $0.state.clearsOnClick }.map(\.sessionId))
        seenOnScreen = seenOnScreen.filter { clearable.contains($0.key) }
        if changed { poll() }
    }

    func click(sessionId: String?) {
        if sessionId == Self.noticeId {
            dismissNotice()
            return
        }
        let s = sessionId.flatMap { id in sessions.first { $0.sessionId == id } } ?? target
        // No session bubbles (no sessions, or all idle): just bring Herdr forward, don't switch tabs.
        guard let s, s.state != .idle else {
            log("click → no active session, opening Herdr")
            DispatchQueue.global().async { runSync("/usr/bin/open", ["-b", "dev.herdr.app"]) }
            return
        }
        focus(s)
    }

    func focus(_ s: Session) {
        let term = s.terminal
        log("click → \(projectName(s)) terminal=\(term ?? "nil") session=\(s.sessionId)")
        DispatchQueue.global().async {
            if let term {
                // Look it up fresh: tabs may have moved since the last refresh.
                if let loc = loadHerdrMap()?[term] {
                    runSync(herdrApp, ["do", "space.select", "--id", loc.spaceId])
                    runSync(herdrApp, ["do", "tab.select", "--id", loc.tabId])
                } else {
                    log("terminal \(term) not found in Herdr")
                }
                runSync(herdrApp, ["do", "pane.focus", "--terminal", term])
            }
            runSync("/usr/bin/open", ["-b", "dev.herdr.app"])
        }
        // Looking at a finished / asking / failed session marks it seen. A blocked one stays until the agent moves on.
        if s.state.clearsOnClick {
            var seen = s
            seen.state = .idle
            save(seen)
            poll()
        }
    }
}
