import AppKit

// MARK: - Reply text

/// The final reply of the last turn in a Claude Code / Codex transcript (JSONL).
///
/// A reply is often stored as several entries, so this walks back from the end collecting
/// assistant text, and stops at the last tool call/result or user message: the text after
/// the last tool is the answer; earlier text is narration between tool calls.
func lastAssistantText(transcript path: String) -> String? {
    // Only the tail: transcripts grow to many MB.
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    let end = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: end > 512_000 ? end - 512_000 : 0)
    guard let data = try? fh.readToEnd() else { return nil }
    let text = String(decoding: data, as: UTF8.self)

    var parts: [String] = []   // collected newest-first, reversed at the end
    scan: for line in text.split(separator: "\n").reversed() {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
        // Cursor writes the same shape with "role" in place of "type".
        let type = obj["type"] as? String ?? obj["role"] as? String

        // Claude Code: {"type":"assistant"|"user","message":{"content":[…]}}
        if type == "assistant" || type == "user" {
            let content = (obj["message"] as? [String: Any])?["content"]
            let blocks = content as? [[String: Any]] ?? []
            if type == "user" {
                if !parts.isEmpty { break scan }   // a tool result or prompt before the reply
                continue                           // e.g. hook output written after the reply
            }
            if blocks.contains(where: { $0["type"] as? String == "tool_use" }) {
                if !parts.isEmpty { break scan }
                continue
            }
            let texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            parts.append(contentsOf: texts.reversed())
            continue
        }

        // Codex rollout: {"type":"response_item","payload":{"type":"message"|"function_call"|…, "role":…}}
        if type == "response_item", let p = obj["payload"] as? [String: Any] {
            let ptype = p["type"] as? String
            if ptype == "message", p["role"] as? String == "assistant" {
                let blocks = p["content"] as? [[String: Any]] ?? []
                let texts = blocks.compactMap { $0["type"] as? String == "output_text" ? $0["text"] as? String : nil }
                parts.append(contentsOf: texts.reversed())
            } else if ptype == "message" || ptype?.contains("call") == true {
                if !parts.isEmpty { break scan }
            }
        }
    }
    let reply = parts.reversed().joined(separator: "\n\n")
    return reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : reply
}

/// Markdown → one short plain-text line for the bubble.
func plain(_ s: String, limit: Int = 300) -> String {
    var t = s
    let rules: [(String, String)] = [
        ("```[\\s\\S]*?```", " [code] "),      // code blocks
        ("^\\|.*\\|\\s*$", ""),                 // table rows
        ("\\[([^\\]]+)\\]\\([^)]+\\)", "$1"),   // links
        ("^#{1,6}\\s*", ""),                    // headings
        ("^\\s*[-*]\\s+", "• "),                // bullets
        ("\\*\\*|__|`", ""),                    // emphasis, inline code
        ("\\s+", " "),                          // collapse whitespace
    ]
    for (pattern, template) in rules {
        if let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: template)
        }
    }
    t = t.trimmingCharacters(in: .whitespaces)
    return clipped(t, limit: limit)
}

func clipped(_ text: String, limit: Int) -> String {
    text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
}

/// One line describing a tool call, e.g. "讀取 main.swift".
func describeTool(_ name: String, _ input: [String: Any]) -> String {
    func str(_ k: String) -> String? { input[k] as? String }
    func file(_ k: String) -> String { str(k).map { URL(fileURLWithPath: $0).lastPathComponent } ?? "檔案" }
    // Codex passes the command as a string or an argv array.
    let command = str("command") ?? (input["command"] as? [String])?.joined(separator: " ")
    switch name {
    case "Bash", "Shell", "shell", "local_shell", "exec_command", "unified_exec":
        return "執行：" + (str("description") ?? command ?? "指令")
    case "apply_patch": return "修改檔案"
    case "Read": return "讀取 " + file("file_path")
    case "Edit", "MultiEdit": return "修改 " + file("file_path")
    case "Write": return "寫入 " + file("file_path")
    case "Delete": return "刪除 " + file("file_path")
    case "NotebookEdit": return "修改 " + file("notebook_path")
    case "Grep": return "搜尋 " + (str("pattern") ?? "")
    case "Glob": return "找檔案 " + (str("pattern") ?? "")
    case "WebSearch": return "上網搜尋 " + (str("query") ?? "")
    case "WebFetch": return "讀網頁 " + (str("url") ?? "")
    case "Agent", "Task": return "派出 agent：" + (str("description") ?? "")
    case "Skill": return "使用 skill " + (str("skill") ?? "")
    default:
        if name.hasPrefix("mcp__") { return "使用 " + (name.split(separator: "_").last.map(String.init) ?? name) }
        if name.hasPrefix("MCP:") { return "使用 " + name.dropFirst(4) }   // Cursor
        return "使用 " + name
    }
}
