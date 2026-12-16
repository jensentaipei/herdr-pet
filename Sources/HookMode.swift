import AppKit

// MARK: - Hook mode

/// The end of a turn: the reply decides between done and asking.
func finishTurn(_ s: inout Session, reply: String?) {
    s.summary = reply.map { plain($0) }.flatMap { $0.isEmpty ? nil : $0 }
    if let q = reply.flatMap(trailingQuestion) {
        s.state = .asking
        s.message = q
    } else {
        s.state = .done
        s.message = nil
    }
}

func runHook(_ event: String, agent: String) {
    let env = ProcessInfo.processInfo.environment
    // Cursor CLI can also run Claude Code's hooks (~/.claude/settings.json); it reports through its own.
    if agent == "claude", env["CURSOR_VERSION"] != nil, env["CURSOR_PROJECT_DIR"] != nil { return }
    // Cursor reads what a hook prints: an empty object changes nothing.
    if agent == "cursor" { print("{}") }

    let input = FileHandle.standardInput.readDataToEndOfFile()
    let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
    guard let sid = json["session_id"] as? String, !sid.isEmpty else { return }
    let terminal = env["HC_TERMINAL_ID"].flatMap { $0.isEmpty ? nil : $0 }
    // ~/.cursor/hooks.json also runs in the Cursor editor: follow only cursor-agent running in Herdr.
    if agent == "cursor", terminal == nil { return }
    let file = sessionFile(sid)

    if event == "end" {
        try? FileManager.default.removeItem(at: file)
        return
    }

    // Cursor runs hooks of parallel tool calls at once: one read-modify-write of a session at a time.
    try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    let lock = open(baseDir.appendingPathComponent("hook.lock").path, O_CREAT | O_RDWR, 0o644)
    if lock >= 0 { flock(lock, LOCK_EX) }
    defer {
        if lock >= 0 {
            flock(lock, LOCK_UN)
            close(lock)
        }
    }

    var s = (try? JSONDecoder().decode(Session.self, from: Data(contentsOf: file)))
        ?? Session(sessionId: sid, terminal: nil, cwd: nil, state: .idle, message: nil, at: 0)
    if let terminal { s.terminal = terminal }
    // Cursor's own cwd is often empty: the workspace names the project.
    if let root = (json["workspace_roots"] as? [String])?.first, !root.isEmpty {
        s.cwd = root
    } else if let cwd = json["cwd"] as? String, !cwd.isEmpty {
        s.cwd = cwd
    }
    s.agent = agent
    let toolId = (json["tool_use_id"] as? String) ?? (json["tool_name"] as? String) ?? ""

    switch event {
    case "start":
        // A compaction restarts the session mid-turn: not a fresh start.
        if json["source"] as? String == "compact" { return }
        s.state = .idle
        s.message = nil
        s.activity = nil
        s.pendingTools = nil
        s.reply = nil
    case "prompt":
        s.state = .working
        s.message = nil
        s.pendingTools = nil
        s.reply = nil
        s.abortedAt = nil
        let prompt = (json["prompt"] as? String).map { plain($0) } ?? ""
        if !prompt.isEmpty {
            s.topic = s.topic ?? prompt
            s.latestPrompt = prompt
        }
        s.activity = prompt.isEmpty ? "思考中…" : "思考中：\(clipped(prompt, limit: 80))"
    case "pre":
        let tool = json["tool_name"] as? String ?? ""
        let input = json["tool_input"] as? [String: Any] ?? [:]
        switch tool {
        case "AskUserQuestion", "request_user_input":   // Claude Code / Codex
            // The question is on screen now; the agent is waiting on you, not working.
            s.state = .blocked
            let qs = input["questions"] as? [[String: Any]] ?? []
            let text = (qs.first?["question"] as? String) ?? (input["question"] as? String) ?? (input["prompt"] as? String)
            let first = text.map { plain($0, limit: 160) } ?? "有問題要問你"
            s.message = qs.count > 1 ? "\(first)（共 \(qs.count) 題）" : first
        case "ExitPlanMode":
            s.state = .blocked
            s.message = "計畫寫好了，等你核准"
        default:
            s.state = .working
            s.message = nil
            if !tool.isEmpty { s.activity = plain(describeTool(tool, input), limit: 120) }
            if agent == "cursor", !toolId.isEmpty {
                s.pendingTools = (s.pendingTools ?? [:]).merging([toolId: s.activity ?? tool]) { $1 }
            }
        }
    case "tool", "denied":
        // PostCompact also comes here. A compaction says nothing about the turn (see "compact").
        if json["hook_event_name"] as? String == "PostCompact" { return }
        s.state = .working
        s.message = nil
        s.pendingTools?.removeValue(forKey: toolId)
    case "toolfail":
        s.state = .working
        s.message = nil
        s.pendingTools?.removeValue(forKey: toolId)
        let tool = json["tool_name"] as? String ?? "工具"
        s.activity = "⚠️ \(tool) 執行失敗"
    case "compact":
        // A compaction is not a turn. Mid-turn the session is working already, and a Stop still ends it.
        // An idle one (Claude Code compacts while idle, Codex after a turn, /compact) has no Stop after it:
        // marking it working would stick. Only Cursor's /summarize is followed by a Stop, which must not
        // read as a finished turn: mark that one.
        guard agent == "cursor", json["trigger"] as? String == "manual" else { return }
        s.state = .working
        s.message = nil
        s.activity = "壓縮對話中…"
    case "elicit":
        s.state = .blocked
        let server = json["mcp_server_name"] as? String
        s.message = (json["message"] as? String).map { plain($0, limit: 160) }
            ?? (server.map { "\($0) 需要你輸入資料" } ?? "需要你輸入資料")
    case "fail":
        s.state = .failed
        s.activity = nil
        let err = (json["error"] as? String) ?? (json["error_type"] as? String) ?? (json["reason"] as? String)
        s.message = err.map { plain($0, limit: 160) } ?? "這一輪因為錯誤中斷了"
    case "permission":
        s.state = .blocked
        let tool = json["tool_name"] as? String
        let input = json["tool_input"] as? [String: Any]
        let reason = (input?["description"] as? String).map { plain($0, limit: 160) }
        s.message = reason.flatMap { $0.isEmpty ? nil : $0 } ?? tool.map { "要允許 \($0) 嗎？" } ?? "需要你確認"
    case "notify":
        let type = json["notification_type"] as? String ?? ""
        let msg = json["message"] as? String ?? ""
        // The "idle for a while" reminder must not turn a finished session back into "blocked".
        if type == "idle_prompt" || msg.localizedCaseInsensitiveContains("waiting for your input") { return }
        s.state = .blocked
        s.message = msg.isEmpty ? "需要你確認" : msg
    case "reply":
        // Cursor: the turn's reply. It comes before or after Stop; after it, settle the turn again with it.
        guard let text = (json["text"] as? String),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        s.reply = text
        if s.state == .done || s.state == .asking { finishTurn(&s, reply: text) }
    case "stop":
        let compacting = s.activity == "壓縮對話中…"
        s.activity = nil
        s.pendingTools = nil
        // Keep the raw payload of the latest Stop, to see what the agent actually sends.
        try? FileManager.default.createDirectory(at: baseDir.appendingPathComponent("debug"), withIntermediateDirectories: true)
        try? input.write(to: baseDir.appendingPathComponent("debug/last-stop-\(agent).json"), options: .atomic)

        if agent == "cursor" {
            let now = Date().timeIntervalSince1970
            // Cursor says how the turn ended: completed / aborted / error.
            switch json["status"] as? String {
            case "aborted":
                // You stopped it. Cursor sends an "error" Stop at the same moment, in either order.
                s.state = .idle
                s.message = nil
                s.abortedAt = now
                s.at = now
                save(s)
                return
            case "error":
                if let a = s.abortedAt, now - a < 5 { return }   // the twin of an "aborted" Stop
                s.state = .failed
                s.message = "這一輪因為錯誤中斷了"
                s.at = now
                save(s)
                return
            default:
                break
            }
            // A /summarize ends with a Stop of its own and no reply: nothing to report.
            if compacting {
                s.state = .idle
                s.message = nil
                break
            }
        }
        // An empty last_assistant_message counts as missing: fall back to the transcript.
        let given = (json["last_assistant_message"] as? String)
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let reply = given ?? s.reply ?? (json["transcript_path"] as? String).flatMap { lastAssistantText(transcript: $0) }
        finishTurn(&s, reply: reply)
    default:
        return
    }
    s.at = Date().timeIntervalSince1970
    save(s)
}
