import AppKit

extension AppDelegate {
    /// Ask once (with a bubble) if Claude Code / Codex are present but not hooked up.
    func checkHooksOnLaunch() {
        let pending = agentSpecs.filter { hookStatus($0).needsInstall }
        guard !pending.isEmpty, loadConfig().hooksPrompted != true else { return }
        let names = pending.map(\.displayName).joined(separator: "、")
        notices.insert(Notice(kind: "hooks", text: "\(names) 需要安裝 hooks，寵物才看得到它們在做什麼。點我安裝。") { [weak self] in
            self?.confirmInstall(pending)
        }, at: 0)
    }

    // MARK: Hooks

    func hooksMenuItem() -> NSMenuItem {
        let root = NSMenuItem(title: "Hooks", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for spec in agentSpecs {
            let status = hookStatus(spec)
            let item = NSMenuItem(title: "\(spec.displayName)：\(status.text)", action: nil, keyEquivalent: "")
            menu.addItem(item)
            if status == .notDetected { continue }

            let sub = NSMenu()
            let install = NSMenuItem(title: "安裝／修復", action: status == .installed ? nil : #selector(installHooksMenu(_:)),
                                     keyEquivalent: "")
            install.target = self
            install.representedObject = spec.id
            sub.addItem(install)
            let remove = NSMenuItem(title: "移除", action: status == .notInstalled ? nil : #selector(uninstallHooksMenu(_:)),
                                    keyEquivalent: "")
            remove.target = self
            remove.representedObject = spec.id
            sub.addItem(remove)
            let reveal = NSMenuItem(title: "在 Finder 中顯示設定檔", action: #selector(revealHooksFile(_:)), keyEquivalent: "")
            reveal.target = self
            reveal.representedObject = spec.id
            sub.addItem(reveal)
            if spec.id == "codex" && !codexHooksFeatureEnabled() {
                sub.addItem(.separator())
                let warn = NSMenuItem(title: "⚠️ config.toml 沒有開啟 [features] hooks = true", action: nil, keyEquivalent: "")
                warn.isEnabled = false
                sub.addItem(warn)
            }
            item.submenu = sub
        }
        root.submenu = menu
        return root
    }

    func spec(_ item: NSMenuItem) -> AgentSpec? {
        agentSpecs.first { $0.id == item.representedObject as? String }
    }

    @objc func installHooksMenu(_ item: NSMenuItem) {
        if let s = spec(item) { confirmInstall([s]) }
    }

    @objc func uninstallHooksMenu(_ item: NSMenuItem) {
        guard let s = spec(item) else { return }
        do {
            let backup = try writeHooks(s, install: false)
            alert("已移除 \(s.displayName) 的 hooks", backup.map { "備份：\($0.path)" } ?? "")
        } catch {
            alert("無法移除 \(s.displayName) 的 hooks", error.localizedDescription)
        }
    }

    @objc func revealHooksFile(_ item: NSMenuItem) {
        guard let s = spec(item) else { return }
        let target = FileManager.default.fileExists(atPath: s.hooksFile.path) ? s.hooksFile : s.configDir
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    /// Explain what will change, then install on "安裝".
    func confirmInstall(_ specs: [AgentSpec]) {
        let a = NSAlert()
        a.messageText = "安裝 herdr-pet hooks"
        a.informativeText = "會在以下檔案加入 herdr-pet 的 hooks（只新增自己的，其他設定不動，修改前會先備份）：\n\n"
            + specs.map { "• \($0.displayName)：\(($0.hooksFile.path as NSString).abbreviatingWithTildeInPath)" }.joined(separator: "\n")
            + "\n\n已開著的 session 要重開才會生效。"
        a.addButton(withTitle: "安裝")
        a.addButton(withTitle: "之後再說")
        NSApp.activate(ignoringOtherApps: true)
        updateConfig { $0.hooksPrompted = true }
        guard a.runModal() == .alertFirstButtonReturn else { return }

        ensureHookBinary()
        var lines: [String] = []
        for s in specs {
            do {
                try writeHooks(s, install: true)
                lines.append("✓ \(s.displayName)")
                if s.id == "codex" {
                    lines.append("   重開 Codex 後，需要在 Codex 裡核准新的 hooks。")
                    if !codexHooksFeatureEnabled() {
                        lines.append("   ⚠️ ~/.codex/config.toml 沒有 [features] hooks = true，Codex 可能不會執行 hooks。")
                    }
                }
            } catch {
                lines.append("✗ \(s.displayName)：\(error.localizedDescription)")
            }
        }
        alert("安裝結果", lines.joined(separator: "\n"))
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
