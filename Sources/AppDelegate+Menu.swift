import AppKit

extension AppDelegate {
    func showMenu(_ event: NSEvent) {
        let menu = NSMenu()
        // Most urgent first; within a state, most recently active first. (Bubbles keep `ordered`,
        // which doesn't reshuffle while you're aiming at one.)
        let sorted = sessions.sorted {
            if $0.state.priority != $1.state.priority { return $0.state.priority > $1.state.priority }
            return $0.at > $1.at
        }
        if sorted.isEmpty {
            menu.addItem(NSMenuItem(title: "沒有 session", action: nil, keyEquivalent: ""))
        }
        for s in sorted {
            let location = s.terminal.flatMap { herdrMap?[$0] }
            let item = NSMenuItem(title: projectName(s), action: #selector(menuFocus(_:)), keyEquivalent: "")
            item.image = StatusBadge.menuImage(s.state)
            item.target = self
            item.representedObject = s.sessionId
            let current = s.state == .idle ? nil : (s.message ?? s.activity).map { plain($0, limit: 160) }
            if let text = sessionDescription(s, herdrTitle: location?.sessionTitle) {
                let preview = clipped(text, limit: 56)
                if #available(macOS 14.4, *) {
                    item.subtitle = preview
                } else {
                    item.title += " · \(preview)"
                }

                let lines = [location?.sessionTitle.map { "Herdr 標題：\($0)" },
                             s.topic.flatMap { $0 == location?.sessionTitle ? nil : "主題：\($0)" },
                             s.latestPrompt.flatMap { $0 == s.topic ? nil : "最近提問：\($0)" },
                             current.map { "目前狀態：\($0)" },
                             s.summary.map { "最近回覆：\($0)" }]
                item.toolTip = lines.compactMap { $0 }.joined(separator: "\n")
            }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        settingsMenuItems().forEach(menu.addItem)
        menu.addItem(hooksMenuItem())
        let clear = NSMenuItem(title: "清除已完成", action: #selector(clearDone), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
        menu.addItem(NSMenuItem(title: "結束 herdr-pet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        NSMenu.popUpContextMenu(menu, with: event, for: event.window?.contentView ?? view)
    }

    // MARK: Settings

    static let scales: [Double] = [0.4, 0.5, 0.6, 0.8, 1.0]

    /// 模式 (desktop pet or notch), 動態島設定 (screen, content), 寵物設定 (which pet, size).
    func settingsMenuItems() -> [NSMenuItem] {
        // Mode: desktop pet or notch
        let displayItem = NSMenuItem(title: "模式", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        for (key, title) in [("desktop", "桌面寵物"), ("notch", "動態島")] {
            let item = NSMenuItem(title: title, action: #selector(selectDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            item.state = display == key ? .on : .off
            displayMenu.addItem(item)
        }
        displayItem.submenu = displayMenu

        let notchItem = NSMenuItem(title: "動態島設定", action: nil, keyEquivalent: "")
        let notchSub = NSMenu()

        // Which display the notch view goes on
        let screenItem = NSMenuItem(title: "螢幕", action: nil, keyEquivalent: "")
        let screenMenu = NSMenu()
        let auto = NSMenuItem(title: "自動", action: #selector(selectNotchScreen(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = notchScreenName == nil ? .on : .off
        screenMenu.addItem(auto)
        screenMenu.addItem(.separator())
        let names = NSScreen.screens.map(\.localizedName)
        for screen in NSScreen.screens {
            let item = NSMenuItem(title: screen.localizedName,
                                  action: #selector(selectNotchScreen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = screen.localizedName
            item.state = notchScreenName == screen.localizedName ? .on : .off
            screenMenu.addItem(item)
        }
        // Chosen but unplugged: still listed (greyed out); it comes back when the display does.
        if let name = notchScreenName, !names.contains(name) {
            let gone = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            gone.state = .on
            screenMenu.addItem(gone)
        }
        screenItem.submenu = screenMenu
        notchSub.addItem(screenItem)

        // What each notch line shows
        let contentItem = NSMenuItem(title: "內容", action: nil, keyEquivalent: "")
        let contentMenu = NSMenu()
        for (titleOnly, title) in [(false, "標題和描述"), (true, "只有標題")] {
            let item = NSMenuItem(title: title, action: #selector(selectNotchContent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = titleOnly
            item.state = notchTitleOnly == titleOnly ? .on : .off
            contentMenu.addItem(item)
        }
        contentItem.submenu = contentMenu
        notchSub.addItem(contentItem)
        notchItem.submenu = notchSub

        let petSettings = NSMenuItem(title: "寵物設定", action: nil, keyEquivalent: "")
        let petSub = NSMenu()

        // Which pet
        let petItem = NSMenuItem(title: "顯示", action: nil, keyEquivalent: "")
        let petMenu = NSMenu()
        let current = petDir?.standardizedFileURL.path
        let builtin = NSMenuItem(title: "內建寵物", action: #selector(selectBuiltin), keyEquivalent: "")
        builtin.target = self
        builtin.state = petDir == nil ? .on : .off
        petMenu.addItem(builtin)
        let pets = availablePets()
        if !pets.isEmpty { petMenu.addItem(.separator()) }
        for pet in pets {
            let item = NSMenuItem(title: pet.name, action: #selector(selectPet(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pet.dir.path
            item.state = pet.dir.standardizedFileURL.path == current ? .on : .off
            petMenu.addItem(item)
        }
        if let petDir, !pets.contains(where: { $0.dir.standardizedFileURL.path == current }) {
            let item = NSMenuItem(title: petDir.lastPathComponent, action: nil, keyEquivalent: "")
            item.state = .on
            petMenu.addItem(item)
        }
        petMenu.addItem(.separator())
        let choose = NSMenuItem(title: "選擇資料夾…", action: #selector(choosePetFolder), keyEquivalent: "")
        choose.target = self
        petMenu.addItem(choose)
        let reveal = NSMenuItem(title: "在 Finder 中顯示目前寵物",
                                action: petDir == nil ? nil : #selector(revealPet), keyEquivalent: "")
        reveal.target = self
        petMenu.addItem(reveal)
        let pathText = current.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "內建"
        let path = NSMenuItem(title: "路徑：" + pathText, action: nil, keyEquivalent: "")
        path.isEnabled = false
        petMenu.addItem(path)
        petItem.submenu = petMenu
        petSub.addItem(petItem)

        // Size
        let sizeItem = NSMenuItem(title: "大小", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for s in Self.scales {
            let item = NSMenuItem(title: "\(Int(s * 100))%", action: #selector(selectScale(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = s
            item.state = abs(Double(scale) - s) < 0.001 ? .on : .off
            sizeMenu.addItem(item)
        }
        sizeItem.submenu = sizeMenu
        petSub.addItem(sizeItem)
        petSettings.submenu = petSub

        return [displayItem, notchItem, petSettings]
    }

    @objc func selectDisplay(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String, key != display else { return }
        display = key
        updateConfig { $0.display = key }
        log("display → \(key)")
        applyDisplay()
    }

    @objc func selectNotchContent(_ item: NSMenuItem) {
        guard let titleOnly = item.representedObject as? Bool else { return }
        notchTitleOnly = titleOnly
        updateConfig { $0.notchTitleOnly = titleOnly }
        refreshBubbles(force: true)
    }

    @objc func selectNotchScreen(_ item: NSMenuItem) {
        let name = item.representedObject as? String   // nil: automatic
        notchScreenName = name
        updateConfig { $0.notchScreen = name }
        log("notch screen → \(name ?? "automatic")")
        layoutNotch(animated: false)
    }

    @objc func selectPet(_ item: NSMenuItem) {
        guard let path = item.representedObject as? String else { return }
        applyPet(URL(fileURLWithPath: path), scale: scale)
    }

    @objc func selectScale(_ item: NSMenuItem) {
        guard let s = item.representedObject as? Double else { return }
        applyPet(petDir, scale: CGFloat(s))
    }

    @objc func choosePetFolder() {
        let panel = NSOpenPanel()
        panel.title = "選擇寵物資料夾"
        panel.message = "選一個含有 pet.json 和 spritesheet 的資料夾"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = petDir?.deletingLastPathComponent() ?? petRoots.first { FileManager.default.fileExists(atPath: $0.path) }
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            applyPet(url, scale: scale)
        }
    }

    @objc func revealPet() {
        if let petDir { NSWorkspace.shared.activateFileViewerSelecting([petDir]) }
    }

    @objc func selectBuiltin() {
        applyPet(nil, scale: scale)
    }

    /// Swap pet (nil: built-in) and/or scale live, then remember the choice.
    @discardableResult
    func applyPet(_ dir: URL?, scale newScale: CGFloat) -> Bool {
        let loaded = dir.map { Sprite(dir: $0) } ?? Sprite.builtin()
        guard let s = loaded else {
            let dir = dir!
            let alert = NSAlert()
            alert.messageText = "無法載入寵物"
            alert.informativeText = "\(dir.path)\n\n資料夾裡需要 pet.json 和 spritesheet（8 欄、每格 192×208）。"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return false
        }
        sprite = s
        petDir = dir
        scale = newScale
        frameIndex = 0

        notices.removeAll { $0.kind == "pet" }
        refreshBubbles(force: true)
        layout()
        animate()

        updateConfig {
            $0.petPath = dir?.path ?? builtinPetKey
            $0.scale = Double(scale)
        }
        log("pet → \(dir?.path ?? "built-in") @ \(scale)")
        poll()
        return true
    }

    @objc func menuFocus(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String,
              let s = sessions.first(where: { $0.sessionId == id }) else { return }
        focus(s)
    }

    @objc func clearDone() {
        for var s in sessions where s.state.clearsOnClick {
            s.state = .idle
            save(s)
        }
        poll()
    }
}
