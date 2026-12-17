import AppKit

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var herdrMap: [String: HerdrLoc]? = nil   // nil until Herdr answers once
    var sprite: Sprite
    var scale: CGFloat
    var petDir: URL?          // nil: built-in pet
    /// One-off hints, shown one at a time as their own bubble. Clicking runs the action (or just dismisses).
    struct Notice {
        let kind: String
        let text: String
        let action: (() -> Void)?
    }
    var notices: [Notice] = []
    static let noticeId = "__notice__"
    var panel: NSPanel!
    var view: PetView!
    var notchPanel: NSPanel!
    var notchView: NotchView!
    var notchHost: NotchHost!
    var notchBand = NSRect.zero   // the notch window's frame as last set
    /// "desktop" (the pet) or "notch".
    var display = loadConfig().display ?? "desktop"
    var notchMode: Bool { display == "notch" }
    /// Sessions waiting on you as "id:state", to unfold a folded notch when a new one shows up.
    var notchSeen: Set<String> = []
    /// Notch lines show only the title (name · outline), no description line.
    var notchTitleOnly = loadConfig().notchTitleOnly ?? false
    /// The display chosen for the notch view, by name; nil: automatic.
    var notchScreenName = loadConfig().notchScreen
    var sessions: [Session] = []
    var state: PetState = .idle
    var frameIndex = 0

    init(sprite: Sprite, petDir: URL?, scale: CGFloat, notice: String?) {
        self.sprite = sprite
        self.petDir = petDir
        self.scale = scale
        super.init()
        if let notice {
            let shownPet = petDir?.path ?? builtinPetKey
            notices.append(Notice(kind: "pet", text: notice) {
                // Seen it: remember the current pet so the first-run hint doesn't come back.
                if loadConfig().petPath == nil {
                    updateConfig { $0.petPath = shownPet }
                }
            })
        }
    }

    // MARK: Placement

    /// The pet's bottom-left corner on screen. The window is placed around it by layout().
    var petOrigin = NSPoint.zero
    private var dragOrigin = NSPoint.zero

    var spriteSize: CGSize { CGSize(width: sprite.cellSize.width * scale, height: sprite.cellSize.height * scale) }
    var windowWidth: CGFloat { max(spriteSize.width, 300) }

    /// Keeps everything on screen: the pet stays fully visible, the window slides sideways
    /// instead of hanging off an edge, and only the bubbles that fit below the top are shown.
    func layout() {
        let ss = spriteSize, w = windowWidth
        let center = NSPoint(x: petOrigin.x + ss.width / 2, y: petOrigin.y + ss.height / 2)
        guard let vf = (NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main)?.visibleFrame else { return }

        petOrigin.x = min(max(petOrigin.x, vf.minX), vf.maxX - ss.width)
        petOrigin.y = min(max(petOrigin.y, vf.minY), vf.maxY - ss.height)

        var wx = petOrigin.x + ss.width / 2 - w / 2
        wx = min(max(wx, vf.minX), vf.maxX - w)

        // Bubbles go above the pet; if not even the first one fits (pet near the top), below it.
        let heights = view.bubbleHeights
        let roomAbove = vf.maxY - (petOrigin.y + ss.height) - PetView.gap
        let roomBelow = petOrigin.y - vf.minY - PetView.gap
        let below = !heights.isEmpty && heights[0] + PetView.gap > roomAbove && roomBelow > roomAbove
        let room = below ? roomBelow : roomAbove
        var used: CGFloat = 0, visible = 0
        for h in heights {
            if used + h + PetView.gap > room { break }
            used += h + PetView.gap
            visible += 1
        }
        let extra = used + PetView.gap

        let frame = NSRect(x: wx, y: below ? petOrigin.y - extra : petOrigin.y, width: w, height: ss.height + extra)
        panel.setFrame(frame, display: true)
        view.arrange(sprite: CGRect(x: petOrigin.x - wx, y: below ? extra : 0, width: ss.width, height: ss.height),
                     visible: visible, below: below)
    }

    func refreshBubbles(force: Bool = false) {
        if notchMode {
            // Folded away, but something new needs you (waiting, a question, an error, done): unfold.
            let attention = Set(sessions.filter { [.blocked, .asking, .failed, .done].contains($0.state) }
                .map { "\($0.sessionId):\($0.state.rawValue)" })
            let reopen = notchView.collapsed && !attention.isSubset(of: notchSeen)
            notchSeen = attention
            if reopen { notchView.collapsed = false }
            if notchView.setLines(notchLines(), counts: notchCounts(), force: force || reopen) { layoutNotch() }
        } else if view.setBubbles(bubbleItems(), width: windowWidth - 8, force: force) {
            layout()
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        let size = NSSize(width: windowWidth, height: spriteSize.height)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false

        view = PetView(frame: NSRect(origin: .zero, size: size))
        view.onClick = { [weak self] id in self?.click(sessionId: id) }
        view.onRightClick = { [weak self] e in self?.showMenu(e) }
        view.onDragStart = { [weak self] in self.map { $0.dragOrigin = $0.petOrigin } }
        view.onDrag = { [weak self] dx, dy in
            guard let self else { return }
            self.petOrigin = NSPoint(x: self.dragOrigin.x + dx, y: self.dragOrigin.y + dy)
            self.layout()
        }
        view.onMoved = { [weak self] in self?.savePosition() }
        panel.contentView = view

        // The notch display: above the menu bar, on every Space and over full-screen apps.
        notchPanel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 180, height: 32),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        notchPanel.isOpaque = false
        notchPanel.backgroundColor = .clear
        notchPanel.hasShadow = false
        notchPanel.level = .statusBar
        notchPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        notchPanel.hidesOnDeactivate = false
        notchView = NotchView(frame: NSRect(x: 0, y: 0, width: 180, height: 32))
        notchView.appearance = NSAppearance(named: .darkAqua)   // light spinner on the black panel
        notchView.logo = bundledResource("AppIcon.icns").flatMap { NSImage(contentsOf: $0) }
        notchView.onClick = { [weak self] id in self?.click(sessionId: id) }
        notchView.onRightClick = { [weak self] e in self?.showMenu(e) }
        notchView.onToggle = { [weak self] in
            guard let self else { return }
            self.notchView.collapsed.toggle()
            self.layoutNotch()
        }
        notchHost = NotchHost(content: notchView)
        notchPanel.contentView = notchHost

        petOrigin = loadPosition()
        applyDisplay()
        // Displays added, removed or resized: fit back on screen.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.layout()
            self?.layoutNotch(animated: false)
        }

        ensureHookBinary()
        checkHooksOnLaunch()
        refreshHerdr()
        poll()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refreshHerdr() }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refreshViewed() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refreshCursorApprovals() }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        Timer.scheduledTimer(withTimeInterval: 1.0 / 8.0, repeats: true) { [weak self] _ in self?.animate() }
    }

    /// When each session was first seen. Bubbles sort by this, not by latest activity,
    /// so two busy sessions don't keep swapping places under the cursor.
    var firstSeen: [String: Int] = [:]
    var seenCounter = 0

    /// Most urgent first; within a state, the order sessions appeared in.
    var ordered: [Session] {
        sessions.sorted {
            if $0.state.priority != $1.state.priority { return $0.state.priority > $1.state.priority }
            return (firstSeen[$0.sessionId] ?? .max) < (firstSeen[$1.sessionId] ?? .max)
        }
    }

    /// What a click on the pet itself opens: the bubble nearest the pet.
    var target: Session? { ordered.first }

    func poll() {
        let now = Date().timeIntervalSince1970
        let files = (try? FileManager.default.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil)) ?? []
        var byTerminal: [String: Session] = [:]
        var list: [Session] = []
        for f in files where f.pathExtension == "json" {
            guard var s = try? JSONDecoder().decode(Session.self, from: Data(contentsOf: f)) else { continue }
            if now - s.at > 24 * 3600 { try? FileManager.default.removeItem(at: f); continue }
            guard let term = s.terminal else { list.append(s); continue }
            // Terminal closed in Herdr: the session is gone.
            if let map = herdrMap, map[term] == nil {
                if now - s.at > 60 { try? FileManager.default.removeItem(at: f) }
                continue
            }
            let location = herdrMap?[term]
            let liveState = location?.programState ?? location?.status
            if s.agent == "cursor", !(s.pendingTools ?? [:]).isEmpty, let reason = cursorApprovals[term] {
                // Cursor's approval prompt is on screen (refreshCursorApprovals). Kept in memory only.
                let what = s.pendingTools?.values.sorted().first { $0.hasPrefix("執行") } ?? s.activity
                s.state = .blocked
                s.message = ["等你核准", what ?? (reason.isEmpty ? nil : reason)].compactMap { $0 }.joined(separator: " · ")
            } else if liveState == "blocked" {
                // Some approval overlays only report their state to the terminal. Keep this override in memory.
                if s.state != .blocked || s.message == nil {
                    s.message = location?.blockingMessage ?? "需要你確認"
                }
                s.state = .blocked
            } else if s.agent == "codex", s.state == .blocked {
                // PermissionRequest runs before the approval overlay. Codex reports when it is actually waiting.
                switch location?.programState {
                case "working":
                    s.state = .working
                    s.message = nil
                case "idle", "done":
                    s.state = .idle
                    s.message = nil
                    s.activity = nil
                default:
                    break
                }
            } else if s.state == .working, location?.status == "idle",
                      liveState == "idle" || liveState == "done", now - s.at > 10 {
                // Pressing Esc can interrupt a turn without a hook.
                s.state = .idle
                s.activity = nil
                save(s)
                log("\(term): Herdr says idle, clearing stuck 'working'")
            }
            // One terminal shows one agent; an older session there (e.g. before /clear) is stale.
            if let other = byTerminal[term], other.at >= s.at { continue }
            byTerminal[term] = s
        }
        sessions = list + byTerminal.values
        for s in sessions where firstSeen[s.sessionId] == nil {
            seenCounter += 1
            firstSeen[s.sessionId] = seenCounter
        }

        let newState = target?.state ?? .idle
        if newState != state { state = newState; frameIndex = 0 }
        refreshBubbles()
    }

    static let maxBubbles = 4

    /// One bubble per active session, most urgent first (drawn nearest the pet).
    func bubbleItems() -> [BubbleItem] {
        let active = ordered.filter { $0.state != .idle }
        let shown = Array(active.prefix(Self.maxBubbles))
        let single = shown.count == 1

        var items: [BubbleItem] = shown.map { s in
            // Name · outline (what the session is about). Not the current activity or reply: that's the desc.
            let herdrTitle = s.terminal.flatMap { herdrMap?[$0]?.sessionTitle }
            let outline = (herdrTitle ?? s.topic ?? s.latestPrompt).map { clipped(plain($0, limit: 160), limit: 56) }
            let title = [projectName(s), outline].compactMap { $0 }.joined(separator: " · ")
            switch s.state {
            case .blocked:
                return BubbleItem(badge: StatusBadge(s.state), sessionId: s.sessionId, title: title,
                                  desc: s.message ?? "需要你確認", descLines: single ? 4 : 2)
            case .asking:
                return BubbleItem(badge: StatusBadge(s.state), sessionId: s.sessionId, title: title,
                                  desc: s.message ?? s.summary, descLines: single ? 5 : 3)
            case .failed:
                return BubbleItem(badge: StatusBadge(s.state), sessionId: s.sessionId, title: title,
                                  desc: s.message ?? "這一輪因為錯誤中斷了", descLines: single ? 4 : 2)
            case .done:
                return BubbleItem(badge: StatusBadge(s.state), sessionId: s.sessionId, title: title,
                                  desc: s.summary, descLines: single ? 6 : 3)
            case .working, .idle:
                return BubbleItem(badge: StatusBadge(s.state), sessionId: s.sessionId, title: title,
                                  desc: s.activity ?? "思考中…", descLines: 2)
            }
        }
        if active.count > shown.count {
            items.append(BubbleItem(sessionId: nil, title: "＋\(active.count - shown.count) 個 session",
                                    desc: "右鍵看全部", descLines: 1))
        }
        if let notice = notices.first {
            items.insert(BubbleItem(sessionId: Self.noticeId, title: "👋 herdr-pet", desc: notice.text, descLines: 3), at: 0)
        }
        return items
    }

    func animate() {
        let anim: Sprite.Anim
        switch state {
        case .idle: anim = .idle
        case .working: anim = .running
        case .blocked, .asking: anim = .waiting
        case .failed: anim = .failed
        case .done: anim = .waving
        }
        let frames = sprite.frames(anim)
        guard !frames.isEmpty else { return }
        view.spriteLayer.contents = frames[frameIndex % frames.count]
        frameIndex += 1
    }

    /// The Herdr space's name, else the folder name.
    func projectName(_ s: Session) -> String {
        let space = s.terminal.flatMap { herdrMap?[$0]?.spaceName } ?? ""
        return space.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? s.name : space
    }

    func sessionDescription(_ s: Session, herdrTitle: String?) -> String? {
        let current = s.state == .idle ? nil : (s.message ?? s.activity).map { plain($0, limit: 160) }
        return herdrTitle ?? s.topic ?? s.latestPrompt ?? current ?? s.summary
    }

    /// Cursor sessions with an approval prompt on screen: terminal → the prompt's reason (may be "").
    var cursorApprovals: [String: String] = [:]
    var checkingApprovals = false

    /// Finished / asking / failed sessions on screen in Herdr, and since when. After a second on
    /// screen (or as soon as you move to another pane or app) they count as seen (→ idle), as if
    /// you had clicked their bubble.
    var seenOnScreen: [String: Date] = [:]
    static let seenAfter: TimeInterval = 1
    var checkingFocus = false

    func dismissNotice() {
        guard !notices.isEmpty else { return }
        let n = notices.removeFirst()
        poll()
        n.action?()
    }

    /// Saved pet position. Older versions saved the window origin (pet centered in a 300-wide
    /// window); that format is converted once.
    func loadPosition() -> NSPoint {
        if let d = try? Data(contentsOf: petPositionFile),
           let p = try? JSONDecoder().decode([CGFloat].self, from: d), p.count == 2 {
            return NSPoint(x: p[0], y: p[1])
        }
        if let d = try? Data(contentsOf: positionFile),
           let p = try? JSONDecoder().decode([CGFloat].self, from: d), p.count == 2 {
            return NSPoint(x: p[0] + (300 - spriteSize.width) / 2, y: p[1])
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(x: screen.maxX - spriteSize.width - 24, y: screen.minY + 24)
    }

    func savePosition() {
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode([petOrigin.x, petOrigin.y]).write(to: petPositionFile, options: .atomic)
    }
}
