import AppKit

// MARK: - Herdr

/// Where a terminal lives in Herdr.
struct HerdrLoc {
    let spaceId: String
    let tabId: String
    let spaceName: String
    let pane: String?
    let status: String?   // Herdr's own view of the agent: working / idle / blocked / done
    var sessionTitle: String?
    var programState: String?
    var blockingMessage: String?
}

let herdrApp = home.appendingPathComponent(".local/bin/herdr-app").path
let herdrCore = home.appendingPathComponent(".local/bin/hc").path

/// terminal id → location, from `herdr-app ls`. nil if Herdr didn't answer.
func loadHerdrMap() -> [String: HerdrLoc]? {
    let data = runSync(herdrApp, ["ls"])
    guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let spaces = o["spaces"] as? [[String: Any]] else { return nil }
    var map: [String: HerdrLoc] = [:]
    for sp in spaces {
        let sid = sp["id"] as? String ?? "", sname = sp["name"] as? String ?? ""
        for tb in sp["tabs"] as? [[String: Any]] ?? [] {
            let tid = tb["id"] as? String ?? ""
            for t in tb["terminals"] as? [[String: Any]] ?? [] {
                if let term = t["terminal"] as? String {
                    map[term] = HerdrLoc(spaceId: sid, tabId: tid, spaceName: sname,
                                         pane: t["pane"] as? String, status: t["status"] as? String)
                }
            }
        }
    }
    return map
}

/// The pane focused in Herdr's window, from `herdr-app status`.
func loadHerdrFocusedPane() -> String? {
    let data = runSync(herdrApp, ["status"])
    let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    return o?["focused_pane"] as? String
}

/// cursor-agent's approval prompt, read off the bottom of its screen (Cursor has no hook for it).
/// nil: no prompt. Otherwise the reason it gives (e.g. "Not in allowlist: date"), or "".
/// Only the bottom lines count, so the same words in the conversation above don't match.
func cursorApprovalPrompt(terminal: String) -> String? {
    let screen = String(decoding: runSync(herdrCore, ["read", terminal]), as: UTF8.self)
    let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let bottom = lines.suffix(15)
    // "Run this command?" for shell, "Run this MCP tool?" for MCP.
    guard bottom.contains(where: { ($0.hasPrefix("Run this") && $0.hasSuffix("?")) || $0.contains("Waiting for approval") })
    else { return nil }
    return bottom.first { $0.hasPrefix("Not in allowlist") } ?? ""
}

/// Herdr Core's full records include the title and the program's reported state.
func loadHerdrTerminalInfo() -> [String: (title: String?, state: String?, blockingMessage: String?)] {
    let request = #"{"jsonrpc":"2.0","id":1,"method":"terminal.list","params":{}}"# + "\n"
    let input = Pipe()
    do {
        try input.fileHandleForWriting.write(contentsOf: Data(request.utf8))
        try input.fileHandleForWriting.close()
    } catch { return [:] }

    let data = runSync(herdrCore, ["connect"], input: input)
    guard let response = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let result = response["result"] as? [String: Any],
          let terminals = result["terminals"] as? [[String: Any]] else { return [:] }
    var info: [String: (title: String?, state: String?, blockingMessage: String?)] = [:]
    for terminal in terminals {
        guard let address = terminal["address"] as? String else { continue }
        let rawTitle = terminal["title"] as? String ?? ""
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^(?:\[ [!.] \] |[✳✻✶✢✽✋⏳]\uFE0F?\s*)+"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let placeholders = [address.lowercased(), "claude", "claude code", "claude-code", "codex", "cursor agent"]
        let hasTitle = !title.isEmpty && !placeholders.contains(title.lowercased())
            && !title.hasPrefix("/") && !title.hasPrefix("~") && !title.contains("@")
        let status = terminal["status"] as? [String: Any]
        let state = status?["state"] as? String
        var blockingMessage: String?
        if state == "blocked" {
            switch status?["kind"] as? String {
            case "permission": blockingMessage = "等待你核准"
            case "question": blockingMessage = "等待你回答"
            default: blockingMessage = "需要你確認"
            }
        }
        info[address] = (hasTitle ? title : nil, state, blockingMessage)
    }
    return info
}
