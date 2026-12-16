// herdr-pet — a tiny desktop pet that follows Claude Code, Codex and Cursor CLI sessions running in Herdr.
//
//   herdr-pet hook <prompt|pre|tool|permission|notify|reply|stop|end> [claude|codex|cursor]   (called by agent hooks, JSON on stdin)
//   herdr-pet [--pet <dir>] [--scale <n>]                      (runs the pet)
//
// Click the pet: jump to the most urgent session in Herdr (or just open Herdr when none is active). Drag: move. Right-click: session list / quit.
// Right-click → 模式 → 動態島: the sessions show beside / under the MacBook notch instead, one line each.

import AppKit

// MARK: - Paths & model

// HERDR_PET_HOME: point everything at another folder (for testing the hook installer).
let home = ProcessInfo.processInfo.environment["HERDR_PET_HOME"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser
let baseDir = home.appendingPathComponent(".herdr-pet")
let sessionsDir = baseDir.appendingPathComponent("sessions")
let positionFile = baseDir.appendingPathComponent("position.json")        // legacy: window origin
let petPositionFile = baseDir.appendingPathComponent("pet-position.json") // pet's bottom-left on screen
let configFile = baseDir.appendingPathComponent("config.json")
/// Config value meaning "the built-in pet" (as opposed to no choice made yet).
let builtinPetKey = "builtin"
/// Where older versions generated the built-in pet. Kept only to hide it from the pet list.
let legacyBuiltinPetDir = home.appendingPathComponent(".herdr-pet/pets/herdr-ram")

/// A file shipped with herdr-pet: in the .app's Resources, or in ../Resources next to build/herdr-pet.
func bundledResource(_ name: String) -> URL? {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    return [Bundle.main.resourceURL?.appendingPathComponent(name),
            exe.deletingLastPathComponent().appendingPathComponent("../Resources/\(name)")]
        .compactMap { $0?.standardizedFileURL }
        .first { FileManager.default.fileExists(atPath: $0.path) }
}
/// Folders scanned for pets (each subfolder with a pet.json).
let petRoots = [home.appendingPathComponent(".herdr-pet/pets"),
                home.appendingPathComponent(".codex/pets"), home.appendingPathComponent(".petdex/pets")]

struct Config: Codable {
    var petPath: String?
    var scale: Double?
    var hooksPrompted: Bool?   // asked once about installing hooks
    var display: String?       // "notch": show sessions from the notch instead of the desktop pet
    var notchScreen: String?   // the display the notch view goes on, by name; nil: automatic
    var notchTitleOnly: Bool?  // notch lines without the grey description line
}

func loadConfig() -> Config {
    (try? JSONDecoder().decode(Config.self, from: Data(contentsOf: configFile))) ?? Config()
}

func saveConfig(_ c: Config) {
    try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    try? JSONEncoder().encode(c).write(to: configFile, options: .atomic)
}

func updateConfig(_ change: (inout Config) -> Void) {
    var c = loadConfig()
    change(&c)
    saveConfig(c)
}

// MARK: - Hook installer

/// Hooks call this copy, so they keep working wherever the app itself lives.
let hookBinary = baseDir.appendingPathComponent("bin/herdr-pet")
let hookBinaryInCommand = "\"$HOME/.herdr-pet/bin/herdr-pet\""

struct AgentSpec {
    let id: String              // "claude" / "codex" / "cursor"
    let displayName: String
    let configDir: URL          // present = the agent is installed
    let hooksFile: URL
    let events: [(event: String, arg: String)]

    /// Cursor's hooks.json lists {"command": …} entries directly; Claude Code / Codex nest them in matcher groups.
    var flat: Bool { id == "cursor" }

    func command(_ arg: String) -> String {
        let agent = id == "claude" ? "" : " \(id)"
        // Cursor may feed the JSON with a heredoc appended to the command, so it must stay one simple command.
        if flat { return "\(hookBinaryInCommand) hook \(arg)\(agent) 2>/dev/null" }
        return "\(hookBinaryInCommand) hook \(arg)\(agent) 2>/dev/null; exit 0"
    }

    var detected: Bool { FileManager.default.fileExists(atPath: configDir.path) }
}

let agentSpecs = [
    AgentSpec(id: "claude", displayName: "Claude Code",
              configDir: home.appendingPathComponent(".claude"),
              hooksFile: home.appendingPathComponent(".claude/settings.json"),
              events: [("SessionStart", "start"), ("UserPromptSubmit", "prompt"),
                       ("PreToolUse", "pre"), ("PostToolUse", "tool"), ("PostToolUseFailure", "toolfail"),
                       ("PermissionRequest", "permission"), ("PermissionDenied", "denied"),
                       ("Notification", "notify"), ("Elicitation", "elicit"), ("ElicitationResult", "tool"),
                       ("PreCompact", "compact"), ("PostCompact", "tool"),
                       ("Stop", "stop"), ("StopFailure", "fail"), ("SessionEnd", "end")]),
    AgentSpec(id: "codex", displayName: "Codex",
              configDir: home.appendingPathComponent(".codex"),
              hooksFile: home.appendingPathComponent(".codex/hooks.json"),
              events: [("SessionStart", "start"), ("UserPromptSubmit", "prompt"),
                       ("PreToolUse", "pre"), ("PostToolUse", "tool"), ("PermissionRequest", "permission"),
                       ("PreCompact", "compact"), ("PostCompact", "tool"),
                       ("Stop", "stop"), ("SessionEnd", "end")]),
    // Cursor has no permission hook: an approval prompt is read off the screen instead (see refreshCursorApprovals).
    AgentSpec(id: "cursor", displayName: "Cursor CLI",
              configDir: home.appendingPathComponent(".cursor"),
              hooksFile: home.appendingPathComponent(".cursor/hooks.json"),
              events: [("sessionStart", "start"), ("beforeSubmitPrompt", "prompt"),
                       ("preToolUse", "pre"), ("postToolUse", "tool"), ("postToolUseFailure", "toolfail"),
                       ("preCompact", "compact"), ("afterAgentResponse", "reply"),
                       ("stop", "stop"), ("sessionEnd", "end")]),
]

enum HookStatus: Equatable {
    case notDetected, notInstalled, outdated, installed
    case broken(String)

    var text: String {
        switch self {
        case .notDetected: return "未偵測到"
        case .notInstalled: return "未安裝"
        case .outdated: return "需要更新"
        case .installed: return "已安裝 ✓"
        case .broken(let why): return "無法讀取（\(why)）"
        }
    }

    var needsInstall: Bool { self == .notInstalled || self == .outdated }
}

struct HookFileError: LocalizedError {
    let errorDescription: String?
}

/// Any herdr-pet hook, including ones pointing at an old binary path.
func isOurHook(_ command: String) -> Bool {
    command.contains("herdr-pet") && command.contains(" hook ")
}

func readHooksFile(_ url: URL) throws -> [String: Any] {
    guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
    let data = try Data(contentsOf: url)
    if String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        throw HookFileError(errorDescription: "\(url.lastPathComponent) 不是有效的 JSON")
    }
    return obj
}

func hookCommands(_ value: Any?, flat: Bool = false) -> [String] {
    let entries = value as? [[String: Any]] ?? []
    if flat { return entries.compactMap { $0["command"] as? String } }
    return entries.flatMap { group in
        (group["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
    }
}

func hookStatus(_ spec: AgentSpec) -> HookStatus {
    guard spec.detected else { return .notDetected }
    let root: [String: Any]
    do { root = try readHooksFile(spec.hooksFile) } catch { return .broken(error.localizedDescription) }
    let hooks = root["hooks"] as? [String: Any] ?? [:]

    let ours = hooks.values.flatMap { hookCommands($0, flat: spec.flat) }.filter(isOurHook)
    if ours.isEmpty { return .notInstalled }
    let exact = spec.events.allSatisfy {
        hookCommands(hooks[$0.event], flat: spec.flat).filter(isOurHook) == [spec.command($0.arg)]
    }
    return exact && ours.count == spec.events.count ? .installed : .outdated
}

/// Removes herdr-pet hooks, leaving everyone else's untouched.
func stripOurHooks(_ hooks: [String: Any], flat: Bool = false) -> [String: Any] {
    var out = hooks
    for (event, value) in hooks {
        guard let groups = value as? [[String: Any]] else { continue }
        if flat {
            let kept = groups.filter { !isOurHook($0["command"] as? String ?? "") }
            if kept.isEmpty { out.removeValue(forKey: event) } else { out[event] = kept }
            continue
        }
        var kept: [[String: Any]] = []
        for var group in groups {
            let list = group["hooks"] as? [[String: Any]] ?? []
            let others = list.filter { !isOurHook($0["command"] as? String ?? "") }
            if others.isEmpty && !list.isEmpty { continue }
            if others.count != list.count { group["hooks"] = others }
            kept.append(group)
        }
        if kept.isEmpty { out.removeValue(forKey: event) } else { out[event] = kept }
    }
    return out
}

/// Installs (or, with install: false, removes) herdr-pet hooks. Backs the file up first. Returns the backup.
@discardableResult
func writeHooks(_ spec: AgentSpec, install: Bool) throws -> URL? {
    // Nothing to change: don't rewrite (Codex would ask to re-approve rewritten hooks).
    let status = hookStatus(spec)
    if install && status == .installed { return nil }
    if !install && status == .notInstalled { return nil }

    var root = try readHooksFile(spec.hooksFile)   // throws on bad JSON: never overwrite a file we can't read
    var hooks = stripOurHooks(root["hooks"] as? [String: Any] ?? [:], flat: spec.flat)
    if install {
        for (event, arg) in spec.events {
            var groups = hooks[event] as? [[String: Any]] ?? []
            if spec.flat {
                groups.append(["command": spec.command(arg), "timeout": 5])
            } else {
                groups.append(["matcher": "", "hooks": [["type": "command", "command": spec.command(arg), "timeout": 5]]])
            }
            hooks[event] = groups
        }
        if spec.flat && root["version"] == nil { root["version"] = 1 }
    }
    if hooks.isEmpty { root.removeValue(forKey: "hooks") } else { root["hooks"] = hooks }

    var backup: URL?
    if FileManager.default.fileExists(atPath: spec.hooksFile.path) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let stem = spec.hooksFile.path + ".bak-herdr-pet-" + f.string(from: Date())
        var b = URL(fileURLWithPath: stem)
        var n = 1
        while FileManager.default.fileExists(atPath: b.path) {   // several changes in the same second
            b = URL(fileURLWithPath: "\(stem)-\(n)")
            n += 1
        }
        try FileManager.default.copyItem(at: spec.hooksFile, to: b)
        backup = b
    }
    let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try FileManager.default.createDirectory(at: spec.hooksFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: spec.hooksFile, options: .atomic)
    return backup
}

/// Codex only runs hooks with `[features] hooks = true` in config.toml.
func codexHooksFeatureEnabled() -> Bool {
    guard let text = try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8) else { return false }
    var section = ""
    for raw in text.split(separator: "\n") {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("[") { section = line; continue }
        if section == "[features]", line.replacingOccurrences(of: " ", with: "").hasPrefix("hooks=true") { return true }
    }
    return false
}

/// Copy this executable to the stable hook path when it changed.
func ensureHookBinary() {
    guard let src = Bundle.main.executableURL?.resolvingSymlinksInPath(),
          src.standardizedFileURL.path != hookBinary.standardizedFileURL.path,
          let data = try? Data(contentsOf: src) else { return }
    if let current = try? Data(contentsOf: hookBinary), current == data { return }
    let fm = FileManager.default
    try? fm.createDirectory(at: hookBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
    let tmp = hookBinary.appendingPathExtension("tmp")
    do {
        try data.write(to: tmp)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)
        if rename(tmp.path, hookBinary.path) != 0 { throw HookFileError(errorDescription: "rename failed") }
    } catch {
        try? fm.removeItem(at: tmp)
    }
}

/// Pets found under petRoots: (folder, display name).
func availablePets() -> [(dir: URL, name: String)] {
    var result: [(URL, String)] = []
    for root in petRoots {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            // The Herdr ram is the built-in pet; it's listed as 內建寵物, not here.
            if dir.standardizedFileURL.path == legacyBuiltinPetDir.standardizedFileURL.path { continue }
            let pj = dir.appendingPathComponent("pet.json")
            guard let d = try? Data(contentsOf: pj) else { continue }
            let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            let name = (o?["displayName"] as? String) ?? dir.lastPathComponent
            result.append((dir, "\(name)（\(root.deletingLastPathComponent().lastPathComponent)）"))
        }
    }
    return result
}
let herdrApp = home.appendingPathComponent(".local/bin/herdr-app").path
let herdrCore = home.appendingPathComponent(".local/bin/hc").path

enum PetState: String, Codable {
    case idle, working
    case blocked   // waiting on a permission / tool prompt
    case asking    // turn ended with a question for you
    case failed    // turn ended with an error
    case done

    var priority: Int {
        switch self {
        case .blocked: return 5
        case .asking: return 4
        case .failed: return 3
        case .done: return 2
        case .working: return 1
        case .idle: return 0
        }
    }

    /// States a click marks as seen (→ idle). Blocked stays until the agent moves on.
    var clearsOnClick: Bool { self == .done || self == .asking || self == .failed }
}

/// If the reply ends by asking you something, that question: a line that starts with ❓ among the
/// last few lines (a recommendation may follow it). A ❓ in the middle of a sentence is just a
/// mention, and a line merely ending in ? / ？ doesn't count (replies often end on a rhetorical one).
func trailingQuestion(_ reply: String) -> String? {
    let lines = reply.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    // Markdown in front of the ❓ ("**❓", "- ❓", "> ❓") still counts as starting with it.
    func lead(_ s: String) -> String {
        s.drop { "*_->#` ".contains($0) }.description
    }
    guard let q = lines.suffix(4).last(where: { lead($0).hasPrefix("❓") }) else { return nil }
    return plain(lead(q).dropFirst().description, limit: 200)
}

struct Session: Codable {
    var sessionId: String
    var terminal: String?
    var cwd: String?
    var state: PetState
    var message: String?
    var topic: String?        // first recorded user prompt
    var latestPrompt: String?
    var summary: String?      // last completed assistant reply, plain text
    var activity: String?  // what the agent is doing right now
    var agent: String?     // "claude", "codex" or "cursor"
    var pendingTools: [String: String]?  // Cursor: unfinished tool calls (id → description); one may await approval
    var reply: String?        // Cursor: this turn's reply, which can arrive before or after Stop
    var abortedAt: Double?    // Cursor: when you last stopped a turn (it also sends an "error" Stop then)
    var at: Double

    var name: String {
        let n = cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "session"
        return n.count > 32 ? String(n.prefix(31)) + "…" : n
    }
}

func sessionFile(_ id: String) -> URL {
    let safe = id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    return sessionsDir.appendingPathComponent("\(safe).json")
}

func save(_ s: Session) {
    try? FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
    if let data = try? JSONEncoder().encode(s) {
        try? data.write(to: sessionFile(s.sessionId), options: .atomic)
    }
}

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

// MARK: - Spritesheet (Codex pet layout: 8 columns, 192x208 cells, one animation per row)

final class Sprite {
    let rows: [[CGImage]]
    let cellSize: CGSize

    init(rows: [[CGImage]], cellSize: CGSize) {
        self.rows = rows
        self.cellSize = cellSize
    }

    /// The built-in pet: the Herdr ram, shipped as Resources/spritesheet.png.
    static func builtin() -> Sprite {
        if let url = bundledResource("spritesheet.png"), let s = Sprite(sheet: url) { return s }
        // Only if the bundled sheet is missing: an empty pet; the bubbles still work.
        log("cannot find the bundled spritesheet.png; no built-in pet")
        return Sprite(rows: [], cellSize: CGSize(width: 192, height: 208))
    }

    /// A pet folder: pet.json names the sheet (default spritesheet.webp).
    convenience init?(dir: URL) {
        var sheetName = "spritesheet.webp"
        if let d = try? Data(contentsOf: dir.appendingPathComponent("pet.json")),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
           let p = o["spritesheetPath"] as? String {
            sheetName = p
        }
        self.init(sheet: dir.appendingPathComponent(sheetName))
    }

    init?(sheet: URL) {
        guard let img = NSImage(contentsOf: sheet),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }

        let cols = 8
        let cw = cg.width / cols
        let ch = Int((Double(cw) * 208.0 / 192.0).rounded())
        let rowCount = cg.height / ch
        cellSize = CGSize(width: cw, height: ch)

        // Read alpha once so we can tell which cells actually hold a frame.
        let w = cg.width, h = cg.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        func cellHasContent(_ r: Int, _ c: Int) -> Bool {
            var hits = 0
            for y in stride(from: r * ch, to: min((r + 1) * ch, h), by: 4) {
                for x in stride(from: c * cw, to: (c + 1) * cw, by: 4) where buf[(y * w + x) * 4 + 3] > 16 {
                    hits += 1
                    if hits > 20 { return true }
                }
            }
            return false
        }

        var result: [[CGImage]] = []
        for r in 0..<rowCount {
            var frames: [CGImage] = []
            for c in 0..<cols {
                guard cellHasContent(r, c),
                      let f = cg.cropping(to: CGRect(x: c * cw, y: r * ch, width: cw, height: ch)) else { break }
                frames.append(f)
            }
            result.append(frames)
        }
        rows = result
    }

    // Row order of the Codex pet format.
    enum Anim: Int { case idle = 0, runRight, runLeft, waving, jumping, failed, waiting, running, review }

    func frames(_ a: Anim) -> [CGImage] {
        let r = rows.indices.contains(a.rawValue) ? rows[a.rawValue] : []
        return r.isEmpty ? (rows.first ?? []) : r
    }
}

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

// MARK: - View

struct BubbleItem: Equatable {
    var badge: StatusBadge? = nil   // drawn before the title
    let sessionId: String?   // nil: not tied to a session (the "+N more" bubble)
    let title: String
    let desc: String?
    let descLines: Int
}

/// Rounded bubble: bold title and lighter description, padded on all sides.
final class BubbleView: NSView {
    static let padH: CGFloat = 14
    static let padV: CGFloat = 10
    static let gap: CGFloat = 4

    private let titleLabel: NSTextField
    private let descLabel: NSTextField?
    private var titleSize = NSSize.zero
    private var descSize = NSSize.zero

    override var isFlipped: Bool { true }

    init(item: BubbleItem, maxWidth: CGFloat) {
        titleLabel = NSTextField(labelWithString: item.title)
        let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.font = titleFont
        titleLabel.textColor = .white
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true

        if let desc = item.desc, !desc.isEmpty {
            let d = NSTextField(labelWithString: desc)
            d.font = .systemFont(ofSize: 11.5, weight: .regular)
            d.textColor = NSColor(white: 1, alpha: 0.72)
            d.maximumNumberOfLines = item.descLines
            d.lineBreakMode = .byWordWrapping
            d.cell?.wraps = true
            d.cell?.truncatesLastVisibleLine = true
            descLabel = d
        } else {
            descLabel = nil
        }
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.88).cgColor
        layer?.cornerRadius = 10

        // Keep the description height stable as its text changes.
        let inner = maxWidth - Self.padH * 2
        let indent: CGFloat = item.badge == nil ? 0 : StatusBadge.size + 6   // room for the status icon
        let titleLineH = ceil(NSLayoutManager().defaultLineHeight(for: titleFont))
        let titleWidth = (item.title as NSString).size(withAttributes: [.font: titleFont]).width
        titleSize = NSSize(width: inner - indent, height: titleWidth > inner - indent ? titleLineH * 2 : titleLineH)
        titleLabel.preferredMaxLayoutWidth = inner - indent
        addSubview(titleLabel)
        if let badge = item.badge {
            addSubview(badge.view(centeredAt: NSPoint(x: Self.padH + StatusBadge.size / 2, y: Self.padV + titleLineH / 2)))
        }

        let descFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        let descLineH = ceil(NSLayoutManager().defaultLineHeight(for: descFont))
        descSize = NSSize(width: inner, height: descLineH * CGFloat(item.descLines))
        if let d = descLabel {
            d.preferredMaxLayoutWidth = inner
            addSubview(d)
        }

        let w = maxWidth
        // No description: title only, no reserved empty lines.
        let h = Self.padV * 2 + titleSize.height + (descLabel != nil && item.descLines > 0 ? Self.gap + descSize.height : 0)
        setFrameSize(NSSize(width: w, height: h))

        let innerW = w - Self.padH * 2
        titleLabel.frame = NSRect(x: Self.padH + indent, y: Self.padV, width: innerW - indent, height: titleSize.height)
        descLabel?.frame = NSRect(x: Self.padH, y: Self.padV + titleSize.height + Self.gap,
                                  width: innerW, height: descSize.height)
    }

    required init?(coder: NSCoder) { fatalError() }
}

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

/// One session in the notch, like a bubble: status icon and name, then what's going on below in grey.
struct NotchLine: Equatable {
    let sessionId: String?   // nil: not tied to a session (the "+N more" line)
    let title: String
    let desc: String?
    let descLines: Int              // at most this many lines of desc
    var badge: StatusBadge? = nil   // the session's status
}


/// One count beside the notch: "✅2", or a badge and "2".
struct NotchCount: Equatable {
    let badge: StatusBadge?
    let text: String
}

/// The notch display: the notch widens a little, with Herdr's logo left of the camera. With active
/// sessions, how many are in each state goes right of the camera and one line per session below.
final class NotchView: NSView {
    static let maxWidth: CGFloat = 560   // longer lines get cut off with "…"
    static let pad: CGFloat = 14
    static let corner: CGFloat = 14

    private var lines: [NotchLine] = []
    private var counts: [NotchCount] = []
    private var labels: [NSView] = []
    private var hitRects: [NSRect] = []   // one per line
    /// Herdr's app icon, beside the camera.
    var logo: NSImage?
    /// The notch (or the pretend one) in view coordinates: top of the view, centered.
    var notch = NSRect.zero
    /// Clicked shut from the middle: only the notch row (logo and counts) shows.
    var collapsed = false
    private var shownLines: [NotchLine] { collapsed ? [] : lines }
    var lineCount: Int { shownLines.count }
    var hasCounts: Bool { !counts.isEmpty }

    var onClick: ((String?) -> Void)?   // session id of the clicked line, nil for the notch row
    var onRightClick: ((NSEvent) -> Void)?
    var onToggle: (() -> Void)?   // the middle (the camera) was clicked with sessions listed

    override var isFlipped: Bool { true }

    /// Room beside the camera for the logo (left) and the counts (right).
    func earWidth(notchHeight: CGFloat) -> CGFloat {
        let parts = counts.map(countWidth).reduce(0, +) + CGFloat(max(counts.count - 1, 0)) * 8
        return max(notchHeight - 8, parts) + 12 + Self.pad
    }

    /// One count's width: its badge, then its text (+6: the label's own inset, or it gets cut to "…").
    private func countWidth(_ c: NotchCount) -> CGFloat {
        (c.badge == nil ? 0 : StatusBadge.size + 3) + ceil(styled(c.text, bold: true).size().width) + 6
    }

    static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    static let descFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    static let titleH = ceil(NSLayoutManager().defaultLineHeight(for: titleFont))
    static let descLineH = ceil(NSLayoutManager().defaultLineHeight(for: descFont))
    static let rowGap: CGFloat = 8

    private func indent(_ line: NotchLine) -> CGFloat { line.badge == nil ? 0 : StatusBadge.size + 6 }

    /// Wide enough for the notch row and for the longest title or description (which wraps past the cap).
    func preferredWidth(notchWidth: CGFloat, notchHeight: CGFloat) -> CGFloat {
        let ear = earWidth(notchHeight: notchHeight)
        let longest = shownLines.map { line -> CGFloat in
            let t = styled(line.title, bold: true).size().width
            let d = line.desc.map { descText($0).size().width } ?? 0
            return ceil(max(t, d)) + 6 + indent(line)
        }.max() ?? 0
        // The cap only wraps and cuts session lines; the counts beside the notch always fit.
        return max(notchWidth + ear * 2, min(longest + Self.pad * 2, Self.maxWidth))
    }

    /// A line's description as a wrapping label, like a bubble's: at most `descLines` lines, the last
    /// one that fits ending in "…". Nil without a description.
    private func descLabel(_ line: NotchLine, width: CGFloat) -> NSTextField? {
        guard let d = line.desc, !d.isEmpty, line.descLines > 0 else { return nil }
        let label = NSTextField(wrappingLabelWithString: d)
        label.font = Self.descFont
        label.textColor = NSColor(white: 1, alpha: 0.65)
        label.maximumNumberOfLines = line.descLines
        label.cell?.truncatesLastVisibleLine = true
        label.preferredMaxLayoutWidth = width
        // Ask the label itself: it has its own insets, so measuring the bare text comes up short.
        let h = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0
        label.frame = NSRect(x: 0, y: 0, width: width, height: ceil(h))
        return label
    }

    private func descHeight(_ line: NotchLine, width: CGFloat) -> CGFloat {
        descLabel(line, width: width)?.frame.height ?? 0
    }

    /// Height of the whole view at `width`: the notch row, then each line's title and description.
    func height(width: CGFloat, notchHeight: CGFloat) -> CGFloat {
        guard !shownLines.isEmpty else { return notchHeight }
        let rows = shownLines.map { line in
            Self.titleH + { let d = descHeight(line, width: width - Self.pad * 2 - indent(line)); return d > 0 ? d + 2 : 0 }()
        }
        return notchHeight + 6 + rows.reduce(0, +) + Self.rowGap * CGFloat(rows.count - 1) + 10
    }

    /// Takes new content if it changed. Returns true if layout is needed.
    func setLines(_ new: [NotchLine], counts newCounts: [NotchCount], force: Bool = false) -> Bool {
        guard !pressing, force || new != lines || newCounts != counts else { return false }
        lines = new
        counts = newCounts
        return true
    }

    /// Places the text. Call after the frame and `notch` are set.
    func arrange() {
        labels.forEach { $0.removeFromSuperview() }
        labels = []
        hitRects = []
        guard !lines.isEmpty || !counts.isEmpty else { needsDisplay = true; return }
        let w = bounds.width
        // Notch row: the logo is drawn in draw(); the counts go right of the camera.
        var x = notch.maxX + 12
        for c in counts {
            if let b = c.badge {
                addBadge(b, at: NSPoint(x: x, y: notch.midY))
                x += StatusBadge.size + 3
            }
            let tw = ceil(styled(c.text, bold: true).size().width) + 6
            addLabel(styled(c.text, bold: true), in: NSRect(x: x, y: 0, width: tw, height: notch.height), align: .left)
            x += tw + 8
        }
        var y = notch.maxY + 6
        for line in shownLines {
            let top = y
            if let b = line.badge { addBadge(b, at: NSPoint(x: Self.pad, y: y + Self.titleH / 2)) }
            let left = Self.pad + indent(line), width = w - left - Self.pad
            addLabel(styled(line.title, bold: true), in: NSRect(x: left, y: y, width: width, height: Self.titleH), align: .left)
            y += Self.titleH
            if let label = descLabel(line, width: width) {
                label.setFrameOrigin(NSPoint(x: left, y: y + 2))
                addSubview(label)
                labels.append(label)
                y += label.frame.height + 2
            }
            hitRects.append(NSRect(x: 0, y: top - Self.rowGap / 2, width: w, height: y - top + Self.rowGap))
            y += Self.rowGap
        }
        needsDisplay = true
    }

    private func descText(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: Self.descFont, .foregroundColor: NSColor(white: 1, alpha: 0.65)])
    }

    private func styled(_ text: String, bold: Bool) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: bold ? .semibold : .regular),
            .foregroundColor: bold ? NSColor.white : NSColor(white: 1, alpha: 0.65),
        ])
    }

    /// A status icon, left edge at `p.x`, centered on `p.y`.
    private func addBadge(_ badge: StatusBadge, at p: NSPoint) {
        let view = badge.view(centeredAt: NSPoint(x: p.x + StatusBadge.size / 2, y: p.y))
        addSubview(view)
        labels.append(view)
    }

    /// One line of text, vertically centered in `rect`, cut off with "…" if too long.
    private func addLabel(_ text: NSAttributedString, in rect: NSRect, align: NSTextAlignment) {
        let para = NSMutableParagraphStyle()
        para.alignment = align
        para.lineBreakMode = .byTruncatingTail
        let t = NSMutableAttributedString(attributedString: text)
        t.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: t.length))
        let label = NSTextField(labelWithAttributedString: t)
        label.maximumNumberOfLines = 1
        let h = label.intrinsicContentSize.height
        label.frame = NSRect(x: rect.minX, y: rect.midY - h / 2, width: max(rect.width, 0), height: h)
        addSubview(label)
        labels.append(label)
    }

    override func draw(_ dirtyRect: NSRect) {
        // The black outline is NotchHost's; this just adds the logo.
        if let logo {
            let size = notch.height - 8
            let r = NSRect(x: notch.minX - 12 - size, y: (notch.height - size) / 2, width: size, height: size)
            logo.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    /// Line under the cursor when the button went down (lines may change before mouse-up).
    private var pressedTarget: String?
    private var pressedMiddle = false
    private(set) var pressing = false

    override func mouseDown(with event: NSEvent) {
        pressing = true
        let p = convert(event.locationInWindow, from: nil)
        pressedTarget = hitRects.firstIndex { $0.contains(p) }.flatMap { shownLines[$0].sessionId }   // notch row: nil
        pressedMiddle = notch.contains(p) && !lines.isEmpty
    }

    override func mouseUp(with event: NSEvent) {
        pressing = false
        guard event.clickCount <= 1 else { return }
        if pressedMiddle { onToggle?(); return }
        onClick?(pressedTarget)
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick?(event) }
}

/// The notch window's content. The window stays put over the top of the screen (its clear parts
/// let clicks through). Inside it, a black shape springs between sizes when the notch view grows
/// or shrinks. The notch view itself never moves: it sits at its final spot, and a mask the same
/// shape as the black one, animated alongside it, decides how much of it shows.
final class NotchHost: NSView {
    private let shape = NSView()     // the black outline
    private let holder = NSView()    // holds the notch view where it ends up; masked
    private let mask = CALayer()
    private var shown = NSRect.zero  // the outline's current target, this view's coordinates
    let content: NotchView

    static let duration: CFTimeInterval = 0.45
    static let curve = CAMediaTimingFunction(controlPoints: 0.34, 1.4, 0.64, 1)   // overshoots a little: a bounce

    init(content: NotchView) {
        self.content = content
        super.init(frame: .zero)
        shape.wantsLayer = true
        shape.layer?.backgroundColor = NSColor.black.cgColor
        shape.layer?.cornerRadius = NotchView.corner
        addSubview(shape)
        holder.wantsLayer = true
        mask.backgroundColor = NSColor.black.cgColor
        mask.cornerRadius = NotchView.corner
        holder.layer?.mask = mask
        addSubview(holder)
        holder.addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Shows the notch view at `rect` (this view's coordinates), the outline springing there.
    func show(_ rect: NSRect, animated: Bool) {
        // Taller by the corner radius, past the top of the screen: only the bottom corners show round.
        let outline = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + NotchView.corner)
        let from = shown == .zero ? outline : shown
        shown = outline

        holder.frame = rect
        content.frame = holder.bounds
        content.arrange()

        // The mask lives in the holder's coordinates.
        func inHolder(_ r: NSRect) -> CGRect { r.offsetBy(dx: -rect.minX, dy: -rect.minY) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = inHolder(outline)
        CATransaction.commit()

        guard animated, from != outline else {
            shape.frame = outline
            return
        }
        for (key, a, b) in [("bounds", NSValue(rect: NSRect(origin: .zero, size: from.size)), NSValue(rect: NSRect(origin: .zero, size: outline.size))),
                            ("position", NSValue(point: NSPoint(x: inHolder(from).midX, y: inHolder(from).midY)),
                                         NSValue(point: NSPoint(x: inHolder(outline).midX, y: inHolder(outline).midY)))] {
            let anim = CABasicAnimation(keyPath: key)
            anim.fromValue = a
            anim.toValue = b
            anim.duration = Self.duration
            anim.timingFunction = Self.curve
            mask.add(anim, forKey: key)
        }
        shape.frame = from
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Self.duration
            ctx.timingFunction = Self.curve
            shape.animator().frame = outline
        }
    }

    /// Only the black outline takes clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        shown.contains(convert(point, from: superview)) ? content : nil
    }
}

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

/// Appends to ~/.herdr-pet/pet.log (an app opened from Finder has no terminal for stderr).
/// Kept to the last ~200 KB.
func log(_ msg: String) {
    let line = "[\(Date())] \(msg)\n".data(using: .utf8)!
    let file = baseDir.appendingPathComponent("pet.log")
    let fm = FileManager.default
    try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
    if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 400_000,
       let data = try? Data(contentsOf: file) {
        try? data.suffix(200_000).write(to: file, options: .atomic)
    }
    if let fh = try? FileHandle(forWritingTo: file) {
        defer { try? fh.close() }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: line)
    } else {
        try? line.write(to: file)
    }
}

/// Runs a command and waits; returns stdout.
@discardableResult
func runSync(_ path: String, _ args: [String], input: Pipe? = nil) -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let input { p.standardInput = input }
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return Data() }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return data
}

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

    /// Ask once (with a bubble) if Claude Code / Codex are present but not hooked up.
    func checkHooksOnLaunch() {
        let pending = agentSpecs.filter { hookStatus($0).needsInstall }
        guard !pending.isEmpty, loadConfig().hooksPrompted != true else { return }
        let names = pending.map(\.displayName).joined(separator: "、")
        notices.insert(Notice(kind: "hooks", text: "\(names) 需要安裝 hooks，寵物才看得到它們在做什麼。點我安裝。") { [weak self] in
            self?.confirmInstall(pending)
        }, at: 0)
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
        notchView.logo = bundledResource("Herdr.icns").flatMap { NSImage(contentsOf: $0) }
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

    /// Cursor sessions with an approval prompt on screen: terminal → the prompt's reason (may be "").
    var cursorApprovals: [String: String] = [:]
    var checkingApprovals = false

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

    /// Finished / asking / failed sessions on screen in Herdr, and since when. After a second on
    /// screen (or as soon as you move to another pane or app) they count as seen (→ idle), as if
    /// you had clicked their bubble.
    var seenOnScreen: [String: Date] = [:]
    static let seenAfter: TimeInterval = 1
    var checkingFocus = false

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

    func showMenu(_ event: NSEvent) {
        let menu = NSMenu()
        let sorted = ordered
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

    func dismissNotice() {
        guard !notices.isEmpty else { return }
        let n = notices.removeFirst()
        poll()
        n.action?()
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

// MARK: - Entry

let args = CommandLine.arguments
if args.count >= 3 && args[1] == "hook" {
    runHook(args[2], agent: args.count >= 4 ? args[3] : "claude")
    exit(0)
}

// `herdr-pet install-hooks|uninstall-hooks [all|claude|codex|cursor]`, `herdr-pet hooks-status`
if args.count >= 2 && ["install-hooks", "uninstall-hooks", "hooks-status"].contains(args[1]) {
    let which = args.count >= 3 ? args[2] : "all"
    let specs = agentSpecs.filter { which == "all" || $0.id == which }
    if args[1] != "hooks-status" { ensureHookBinary() }
    for s in specs {
        switch args[1] {
        case "hooks-status":
            print("\(s.displayName): \(hookStatus(s).text)")
        default:
            guard s.detected else { print("\(s.displayName): 未偵測到，略過"); continue }
            do {
                let backup = try writeHooks(s, install: args[1] == "install-hooks")
                print("\(s.displayName): \(hookStatus(s).text)" + (backup.map { "  (備份 \($0.path))" } ?? ""))
            } catch {
                print("\(s.displayName): 失敗 — \(error.localizedDescription)")
            }
        }
    }
    exit(0)
}

/// The default pet is the built-in one (nil dir = built-in).
func defaultPet() -> (Sprite, URL?) {
    (Sprite.builtin(), nil)
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

// Pet choice: --pet, else the saved one, else the built-in Herdr ram.
// Never exits for lack of a pet.
let config = loadConfig()
let scale = CGFloat(Double(option("--scale") ?? "") ?? config.scale ?? 0.6)
let wanted: String? = option("--pet").map { ($0 as NSString).expandingTildeInPath } ?? config.petPath

var sprite = Sprite.builtin()
var petDir: URL? = nil
var notice: String? = nil

if let wanted, wanted != builtinPetKey {
    let dir = URL(fileURLWithPath: wanted)
    if let s = Sprite(dir: dir) {
        sprite = s
        petDir = dir
    } else {
        // Saved path is gone (moved, deleted, unplugged drive): say so instead of silently switching.
        (sprite, petDir) = defaultPet()
        let fallback = petDir == nil ? "內建寵物" : "預設寵物"
        log("cannot load pet from \(dir.path); using the \(petDir == nil ? "built-in" : "default") pet")
        let shown = (dir.path as NSString).abbreviatingWithTildeInPath
        notice = "找不到原本的寵物（\(shown)），先用\(fallback)。右鍵 → 寵物設定 → 顯示 可以重新選。"
    }
} else if wanted == nil {
    // First run: the default pet.
    (sprite, petDir) = defaultPet()
    let found = availablePets().filter { $0.dir.standardizedFileURL.path != petDir?.standardizedFileURL.path }.count
    notice = found > 0
        ? "找到 \(found) 隻寵物，右鍵 → 寵物設定 → 顯示 可以換一隻。點我關閉。"
        : "右鍵 → 寵物設定 → 顯示 → 選擇資料夾…，可以換成自己的寵物。點我關閉。"
}

log("start: pet=\(petDir?.path ?? "built-in") scale=\(scale) notice=\(notice ?? "-")")

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(sprite: sprite, petDir: petDir, scale: scale, notice: notice)
app.delegate = delegate
app.run()
