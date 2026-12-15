// herdr-pet — a tiny desktop pet that follows Claude Code and Codex sessions running in Herdr.
//
//   herdr-pet hook <prompt|pre|tool|permission|notify|stop|end> [claude|codex]   (called by agent hooks, JSON on stdin)
//   herdr-pet [--pet <dir>] [--scale <n>]                      (runs the pet)
//
// Click the pet: jump to the most urgent session in Herdr (or just open Herdr when none is active). Drag: move. Right-click: session list / quit.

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
/// The built-in pet's files: the Herdr ram, generated from the installed Herdr's icon.
let defaultPetDir = home.appendingPathComponent(".herdr-pet/pets/herdr-ram")
/// Folders scanned for pets (each subfolder with a pet.json).
let petRoots = [home.appendingPathComponent(".herdr-pet/pets"),   // pets made by `herdr-pet make-pet`
                home.appendingPathComponent(".codex/pets"), home.appendingPathComponent(".petdex/pets")]

struct Config: Codable {
    var petPath: String?
    var scale: Double?
    var hooksPrompted: Bool?   // asked once about installing hooks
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
    let id: String              // "claude" / "codex"
    let displayName: String
    let configDir: URL          // present = the agent is installed
    let hooksFile: URL
    let events: [(event: String, arg: String)]

    func command(_ arg: String) -> String {
        let agent = id == "claude" ? "" : " \(id)"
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

func hookCommands(_ value: Any?) -> [String] {
    (value as? [[String: Any]] ?? []).flatMap { group in
        (group["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
    }
}

func hookStatus(_ spec: AgentSpec) -> HookStatus {
    guard spec.detected else { return .notDetected }
    let root: [String: Any]
    do { root = try readHooksFile(spec.hooksFile) } catch { return .broken(error.localizedDescription) }
    let hooks = root["hooks"] as? [String: Any] ?? [:]

    let ours = hooks.values.flatMap(hookCommands).filter(isOurHook)
    if ours.isEmpty { return .notInstalled }
    let exact = spec.events.allSatisfy { hookCommands(hooks[$0.event]).filter(isOurHook) == [spec.command($0.arg)] }
    return exact && ours.count == spec.events.count ? .installed : .outdated
}

/// Removes herdr-pet hooks, leaving everyone else's untouched.
func stripOurHooks(_ hooks: [String: Any]) -> [String: Any] {
    var out = hooks
    for (event, value) in hooks {
        guard let groups = value as? [[String: Any]] else { continue }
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
    var hooks = stripOurHooks(root["hooks"] as? [String: Any] ?? [:])
    if install {
        for (event, arg) in spec.events {
            var groups = hooks[event] as? [[String: Any]] ?? []
            groups.append(["matcher": "", "hooks": [["type": "command", "command": spec.command(arg), "timeout": 5]]])
            hooks[event] = groups
        }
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
            if dir.standardizedFileURL.path == defaultPetDir.standardizedFileURL.path { continue }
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

/// If the reply ends by asking you something, that question. A heuristic:
/// - a line that starts with ❓ among the last few lines (a recommendation may follow it), or
/// - a last line ending in ? / ？.
/// A ❓ in the middle of a sentence is just a mention, not a question.
func trailingQuestion(_ reply: String) -> String? {
    let lines = reply.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    // Markdown in front of the ❓ ("**❓", "- ❓", "> ❓") still counts as starting with it.
    func lead(_ s: String) -> String {
        s.drop { "*_->#` ".contains($0) }.description
    }
    if let q = lines.suffix(4).last(where: { lead($0).hasPrefix("❓") }) {
        return plain(lead(q).dropFirst().description, limit: 200)
    }
    if let last = lines.last, last.hasSuffix("？") || last.hasSuffix("?") {
        return plain(last, limit: 200)
    }
    return nil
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
    var agent: String?     // "claude" or "codex"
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
        let type = obj["type"] as? String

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
    case "Bash", "shell", "local_shell", "exec_command", "unified_exec":
        return "執行：" + (str("description") ?? command ?? "指令")
    case "apply_patch": return "修改檔案"
    case "Read": return "讀取 " + file("file_path")
    case "Edit", "MultiEdit": return "修改 " + file("file_path")
    case "Write": return "寫入 " + file("file_path")
    case "NotebookEdit": return "修改 " + file("notebook_path")
    case "Grep": return "搜尋 " + (str("pattern") ?? "")
    case "Glob": return "找檔案 " + (str("pattern") ?? "")
    case "WebSearch": return "上網搜尋 " + (str("query") ?? "")
    case "WebFetch": return "讀網頁 " + (str("url") ?? "")
    case "Agent", "Task": return "派出 agent：" + (str("description") ?? "")
    case "Skill": return "使用 skill " + (str("skill") ?? "")
    default:
        if name.hasPrefix("mcp__") { return "使用 " + (name.split(separator: "_").last.map(String.init) ?? name) }
        return "使用 " + name
    }
}

// MARK: - Hook mode

func runHook(_ event: String, agent: String) {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let json = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
    guard let sid = json["session_id"] as? String, !sid.isEmpty else { return }
    let file = sessionFile(sid)

    if event == "end" {
        try? FileManager.default.removeItem(at: file)
        return
    }

    var s = (try? JSONDecoder().decode(Session.self, from: Data(contentsOf: file)))
        ?? Session(sessionId: sid, terminal: nil, cwd: nil, state: .idle, message: nil, at: 0)
    if let t = ProcessInfo.processInfo.environment["HC_TERMINAL_ID"], !t.isEmpty { s.terminal = t }
    if let cwd = json["cwd"] as? String { s.cwd = cwd }
    s.agent = agent

    switch event {
    case "start":
        // A compaction restarts the session mid-turn: not a fresh start.
        if json["source"] as? String == "compact" { return }
        s.state = .idle
        s.message = nil
        s.activity = nil
    case "prompt":
        s.state = .working
        s.message = nil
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
        }
    case "tool", "denied":
        s.state = .working
        s.message = nil
    case "toolfail":
        s.state = .working
        s.message = nil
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
    case "stop":
        s.activity = nil
        // Keep the raw payload of the latest Stop, to see what the agent actually sends.
        try? FileManager.default.createDirectory(at: baseDir.appendingPathComponent("debug"), withIntermediateDirectories: true)
        try? input.write(to: baseDir.appendingPathComponent("debug/last-stop-\(agent).json"), options: .atomic)

        // An empty last_assistant_message counts as missing: fall back to the transcript.
        let given = (json["last_assistant_message"] as? String)
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let reply = given ?? (json["transcript_path"] as? String).flatMap { lastAssistantText(transcript: $0) }
        s.summary = reply.map { plain($0) }.flatMap { $0.isEmpty ? nil : $0 }
        if let q = reply.flatMap(trailingQuestion) {
            s.state = .asking
            s.message = q
        } else {
            s.state = .done
            s.message = nil
        }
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

    /// The built-in pet: the Herdr ram, generated from the bundled Herdr icon on first use.
    static func builtin() -> Sprite {
        if let s = Sprite(dir: defaultPetDir) { return s }
        if makeHerdrRamPet(defaultPetDir), let s = Sprite(dir: defaultPetDir) {
            log("generated the built-in pet from Herdr's icon")
            return s
        }
        // Only if the bundled icon is missing: an empty pet; the bubbles still work.
        log("cannot read \(LogoRam.iconPath); no built-in pet")
        return Sprite(rows: [], cellSize: CGSize(width: LogoRam.w, height: LogoRam.h))
    }

    init?(dir: URL) {
        var sheetName = "spritesheet.webp"
        if let d = try? Data(contentsOf: dir.appendingPathComponent("pet.json")),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
           let p = o["spritesheetPath"] as? String {
            sheetName = p
        }
        guard let img = NSImage(contentsOf: dir.appendingPathComponent(sheetName)),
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

// MARK: - Herdr ram (made from Herdr's own app icon)

enum LogoRam {
    static let w = 192, h = 208
    static let frameCount = 8

    enum Mood { case idle, working, waiting, happy, sad }

    /// Herdr's icon ships with herdr-pet: in the .app's Resources, or ../Resources next to build/herdr-pet.
    static var iconPath: String {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("Herdr.icns"),
                          exe.deletingLastPathComponent().appendingPathComponent("../Resources/Herdr.icns"),
                          URL(fileURLWithPath: "/Applications/Herdr.app/Contents/Resources/Herdr.icns")]
        let found = candidates.compactMap { $0?.standardizedFileURL.path }.first { FileManager.default.fileExists(atPath: $0) }
        return found ?? candidates.last!!.path
    }

    /// The ram from Herdr's icon, with the cream tile removed: cream pixels reachable from
    /// outside the tile become transparent; cream enclosed by the ram (the >- on its face) stays.
    static func silhouette() -> CGImage? {
        guard let img = NSImage(contentsOfFile: iconPath) else { return nil }
        var rect = NSRect(x: 0, y: 0, width: 1024, height: 1024)
        guard let src = img.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        let w = src.width, h = src.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))

        func light(_ i: Int) -> Bool {
            let a = Int(buf[i * 4 + 3])
            guard a >= 128 else { return false }
            let l = (Int(buf[i * 4]) * 299 + Int(buf[i * 4 + 1]) * 587 + Int(buf[i * 4 + 2]) * 114) / max(a, 1)
            return l > 600   // un-premultiplied luminance > ~0.6
        }
        var clear = [Bool](repeating: false, count: w * h)
        var stack: [Int] = []
        for i in 0..<(w * h) where buf[i * 4 + 3] < 128 {
            clear[i] = true
            stack.append(i)
        }
        while let i = stack.popLast() {
            let x = i % w, y = i / w
            for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < w && ny < h {
                let n = ny * w + nx
                if !clear[n] && light(n) {
                    clear[n] = true
                    stack.append(n)
                }
            }
        }
        // Clear the background; soften the anti-aliased rim left next to it.
        var minX = w, minY = h, maxX = 0, maxY = 0
        for i in 0..<(w * h) {
            if clear[i] { buf[i * 4] = 0; buf[i * 4 + 1] = 0; buf[i * 4 + 2] = 0; buf[i * 4 + 3] = 0; continue }
            let x = i % w, y = i / w
            let rim = (x > 0 && clear[i - 1]) || (x < w - 1 && clear[i + 1]) || (y > 0 && clear[i - w]) || (y < h - 1 && clear[i + w])
            if rim {
                let a = Int(buf[i * 4 + 3])
                let l = (Int(buf[i * 4]) * 299 + Int(buf[i * 4 + 1]) * 587 + Int(buf[i * 4 + 2]) * 114) / max(a, 1)
                let keep = max(0, min(255, (1000 - l) * 255 / 700))   // lighter rim pixel → more transparent
                for c in 0..<4 { buf[i * 4 + c] = UInt8(Int(buf[i * 4 + c]) * keep / 255) }
            }
            if buf[i * 4 + 3] > 0 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard minX < maxX, let full = ctx.makeImage() else { return nil }
        return full.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))
    }

    /// Codex pet row order. The ram faces left, so "run right" is mirrored.
    static func rows(_ ram: CGImage) -> [[CGImage]] {
        func row(_ m: Mood, flip: Bool = false) -> [CGImage] {
            (0..<frameCount).map { frame(ram, m, $0, flip: flip) }
        }
        let idle = row(.idle), working = row(.working), waiting = row(.waiting), happy = row(.happy), sad = row(.sad)
        return [idle, row(.working, flip: true), working, happy, happy, sad, waiting, working, idle]
    }

    static func sheet(_ ram: CGImage, background: CGColor? = nil) -> CGImage {
        let rows = rows(ram)
        let ctx = CGContext(data: nil, width: w * 8, height: h * rows.count, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if let background {
            ctx.setFillColor(background)
            ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        }
        for (r, frames) in rows.enumerated() {
            for (c, img) in frames.enumerated() {
                ctx.draw(img, in: CGRect(x: c * w, y: (rows.count - 1 - r) * h, width: w, height: h))
            }
        }
        return ctx.makeImage()!
    }

    static func frame(_ ram: CGImage, _ mood: Mood, _ i: Int, flip: Bool = false) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }

        let phase = CGFloat(i) / CGFloat(frameCount) * 2 * .pi
        var lift: CGFloat = 0, sy: CGFloat = 1, tilt: CGFloat = 0, alpha: CGFloat = 1
        switch mood {
        case .idle: sy = 1 + 0.025 * sin(phase)
        case .working: lift = abs(sin(phase)) * 9; tilt = -0.06 * sin(phase)      // trotting, head bobbing
        case .waiting: tilt = 0.07 * sin(phase)
        case .happy: lift = abs(sin(phase)) * 22
        case .sad: sy = 0.95 + 0.01 * sin(phase); tilt = 0.1; alpha = 0.75          // head down, faded
        }
        let cx = CGFloat(w) / 2

        // Fit the ram in the cell.
        let rw = CGFloat(ram.width), rh = CGFloat(ram.height)
        let s = min(150 / rw, 140 / rh)
        let dw = rw * s, dh = rh * s

        let shadowW = dw * 0.8 - lift * 1.5
        NSColor(white: 0, alpha: 0.16).setFill()
        NSBezierPath(ovalIn: NSRect(x: cx - shadowW / 2, y: 8, width: shadowW, height: 12)).fill()

        ctx.saveGState()
        ctx.translateBy(x: cx, y: 14 + lift)
        ctx.rotate(by: tilt)
        ctx.scaleBy(x: flip ? -1 : 1, y: sy)
        ctx.setAlpha(alpha)
        let rect = CGRect(x: -dw / 2, y: 0, width: dw, height: dh)
        // White outline: the ram's shape stamped in white at small offsets all around, under the ram.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let r: CGFloat = 3
        for k in 0..<16 {
            let a = CGFloat(k) / 16 * 2 * .pi
            ctx.draw(ram, in: rect.offsetBy(dx: cos(a) * r, dy: sin(a) * r))
        }
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(rect.insetBy(dx: -r - 2, dy: -r - 2))
        ctx.endTransparencyLayer()
        ctx.draw(ram, in: rect)
        ctx.restoreGState()

        // Extras over the ram's back (it faces left, so the right side is free).
        let top = 14 + lift + dh * sy
        let ink = NSColor(calibratedRed: 0.20, green: 0.21, blue: 0.23, alpha: 1)
        switch mood {
        case .working:
            let dots = (0..<3).map { k in
                NSRect(x: cx + 34 + CGFloat(k) * 14, y: min(top, CGFloat(h) - 16), width: 10, height: 10)
            }
            // White outline under all three first (same 3px as the ram's), so they read as one sticker.
            NSColor.white.setFill()
            for d in dots { NSBezierPath(ovalIn: d.insetBy(dx: -3, dy: -3)).fill() }
            for (k, d) in dots.enumerated() {
                let lit = k == (i / 2) % 3
                ink.withAlphaComponent(lit ? 1 : 0.3).setFill()
                NSBezierPath(ovalIn: d).fill()
            }
        case .waiting:
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 34, weight: .heavy),
                .foregroundColor: NSColor(calibratedRed: 0.93, green: 0.62, blue: 0.18, alpha: 1),
            ]
            ("?" as NSString).draw(at: NSPoint(x: cx + 46, y: min(top - 10, CGFloat(h) - 42) + 5 * sin(phase)), withAttributes: attrs)
        case .happy:
            let spots: [(CGFloat, CGFloat, CGFloat)] = [(-64, -10, 11), (62, 0, 10), (48, -30, 7), (-40, 6, 8)]
            for (k, p) in spots.enumerated() where (k + i) % 2 == 0 {
                star(center: NSPoint(x: cx + p.0, y: min(top + p.1, CGFloat(h) - 12)), r: p.2)
            }
        case .sad:
            let d = NSBezierPath()
            let dx = cx + 52, dy = min(top - 30, CGFloat(h) - 30) - 3 * sin(phase)
            d.move(to: NSPoint(x: dx, y: dy + 16))
            d.curve(to: NSPoint(x: dx, y: dy), controlPoint1: NSPoint(x: dx - 10, y: dy + 4), controlPoint2: NSPoint(x: dx - 8, y: dy))
            d.curve(to: NSPoint(x: dx, y: dy + 16), controlPoint1: NSPoint(x: dx + 8, y: dy), controlPoint2: NSPoint(x: dx + 10, y: dy + 4))
            NSColor(calibratedRed: 0.55, green: 0.78, blue: 1, alpha: 0.9).setFill()
            d.fill()
        case .idle:
            break
        }
        return ctx.makeImage()!
    }

    static func star(center c: NSPoint, r: CGFloat) {
        let p = NSBezierPath()
        for k in 0..<8 {
            let a = CGFloat(k) * .pi / 4 + .pi / 2
            let rr = k % 2 == 0 ? r : r * 0.32
            let pt = NSPoint(x: c.x + cos(a) * rr, y: c.y + sin(a) * rr)
            k == 0 ? p.move(to: pt) : p.line(to: pt)
        }
        p.close()
        NSColor(calibratedRed: 1, green: 0.86, blue: 0.35, alpha: 1).setFill()
        p.fill()
    }
}

// MARK: - View

struct BubbleItem: Equatable {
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
        let titleLineH = ceil(NSLayoutManager().defaultLineHeight(for: titleFont))
        let titleWidth = (item.title as NSString).size(withAttributes: [.font: titleFont]).width
        titleSize = NSSize(width: inner, height: titleWidth > inner ? titleLineH * 2 : titleLineH)
        titleLabel.preferredMaxLayoutWidth = inner
        addSubview(titleLabel)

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
        titleLabel.frame = NSRect(x: Self.padH, y: Self.padV, width: innerW, height: titleSize.height)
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

// MARK: - Herdr

/// Where a terminal lives in Herdr.
struct HerdrLoc {
    let spaceId: String
    let tabId: String
    let spaceName: String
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
                                         status: t["status"] as? String)
                }
            }
        }
    }
    return map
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
        let placeholders = [address.lowercased(), "claude", "claude code", "claude-code", "codex"]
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
        if view.setBubbles(bubbleItems(), width: windowWidth - 8, force: force) { layout() }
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

        petOrigin = loadPosition()
        layout()
        panel.orderFrontRegardless()
        // Displays added, removed or resized: fit back on screen.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.layout() }

        ensureHookBinary()
        checkHooksOnLaunch()
        refreshHerdr()
        poll()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refreshHerdr() }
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
            if liveState == "blocked" {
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
            let shortTitle = s.terminal.flatMap { herdrMap?[$0]?.sessionTitle }
            let detail = sessionDescription(s, herdrTitle: shortTitle).map { clipped($0, limit: 56) }
            let title = label(s, detail: detail)
            switch s.state {
            case .blocked:
                return BubbleItem(sessionId: s.sessionId, title: "⏳ \(title)",
                                  desc: s.message ?? "需要你確認", descLines: single ? 4 : 2)
            case .asking:
                return BubbleItem(sessionId: s.sessionId, title: "❓ \(title) 在等你回答",
                                  desc: s.message ?? s.summary, descLines: single ? 5 : 3)
            case .failed:
                return BubbleItem(sessionId: s.sessionId, title: "⚠️ \(title) 出錯了",
                                  desc: s.message ?? "這一輪因為錯誤中斷了", descLines: single ? 4 : 2)
            case .done:
                return BubbleItem(sessionId: s.sessionId, title: "✅ \(title) 完成",
                                  desc: s.summary, descLines: single ? 6 : 3)
            case .working, .idle:
                return BubbleItem(sessionId: s.sessionId, title: "💭 \(title)",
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

    /// Session name shared by bubbles and the context menu.
    func label(_ s: Session, detail: String? = nil) -> String {
        let space = s.terminal.flatMap { herdrMap?[$0]?.spaceName } ?? ""
        let name = space.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? s.name : space
        let agent: String?
        switch s.agent {
        case "claude": agent = "Claude"
        case "codex": agent = "Codex"
        default: agent = nil
        }
        return [name, detail, agent].compactMap { $0 }.joined(separator: " · ")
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
        log("click → \(label(s)) terminal=\(term ?? "nil") session=\(s.sessionId)")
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
            let icon: String
            switch s.state {
            case .blocked: icon = "⏳"
            case .asking: icon = "❓"
            case .failed: icon = "⚠️"
            case .done: icon = "✅"
            case .working: icon = "🏃"
            case .idle: icon = "💤"
            }
            let location = s.terminal.flatMap { herdrMap?[$0] }
            let item = NSMenuItem(title: "\(icon) \(label(s))", action: #selector(menuFocus(_:)), keyEquivalent: "")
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
        menu.addItem(settingsMenuItem())
        menu.addItem(hooksMenuItem())
        let clear = NSMenuItem(title: "清除已完成", action: #selector(clearDone), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
        menu.addItem(NSMenuItem(title: "結束 herdr-pet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    // MARK: Settings

    static let scales: [Double] = [0.4, 0.5, 0.6, 0.8, 1.0]

    func settingsMenuItem() -> NSMenuItem {
        let settings = NSMenuItem(title: "設定", action: nil, keyEquivalent: "")
        let sub = NSMenu()

        // Pet
        let petItem = NSMenuItem(title: "寵物", action: nil, keyEquivalent: "")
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
        sub.addItem(petItem)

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
        sub.addItem(sizeItem)

        settings.submenu = sub
        return settings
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

// `herdr-pet install-hooks|uninstall-hooks [all|claude|codex]`, `herdr-pet hooks-status`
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

/// App icon: the built-in pet on a macOS-style rounded square, with a chat bubble.
func renderIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    defer { NSGraphicsContext.restoreGraphicsState() }

    // macOS icon grid: 824/1024 body, ~22% corner radius, soft drop shadow.
    let inset = s * 100 / 1024
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let tile = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor(white: 0, alpha: 0.35)
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
    shadow.shadowBlurRadius = s * 0.03
    shadow.set()
    NSColor.black.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: NSColor(calibratedRed: 0.36, green: 0.30, blue: 0.78, alpha: 1),
               ending: NSColor(calibratedRed: 0.16, green: 0.13, blue: 0.40, alpha: 1))?.draw(in: tile, angle: -90)

    // The built-in pet: the Herdr ram at full resolution with a white outline.
    if let ram = LogoRam.silhouette() {
        let rw = CGFloat(ram.width), rh = CGFloat(ram.height)
        let k = min(rect.width * 0.66 / rw, rect.height * 0.62 / rh)
        let dw = rw * k, dh = rh * k
        let r = CGRect(x: rect.minX + rect.width * 0.12, y: rect.minY + rect.height * 0.10, width: dw, height: dh)
        let outline = s * 0.012
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        for n in 0..<24 {
            let a = CGFloat(n) / 24 * 2 * .pi
            ctx.draw(ram, in: r.offsetBy(dx: cos(a) * outline, dy: sin(a) * outline))
        }
        ctx.setBlendMode(.sourceIn)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(r.insetBy(dx: -outline * 2, dy: -outline * 2))
        ctx.endTransparencyLayer()
        ctx.draw(ram, in: r)
    }

    // Chat bubble, top right, with "…".
    let bw = rect.width * 0.40, bh = rect.width * 0.25
    let bx = rect.maxX - bw - rect.width * 0.08, by = rect.maxY - bh - rect.width * 0.09
    let bubble = NSBezierPath(roundedRect: NSRect(x: bx, y: by, width: bw, height: bh), xRadius: bh * 0.42, yRadius: bh * 0.42)
    let tail = NSBezierPath()
    tail.move(to: NSPoint(x: bx + bw * 0.22, y: by + bh * 0.2))
    tail.line(to: NSPoint(x: bx + bw * 0.08, y: by - bh * 0.32))
    tail.line(to: NSPoint(x: bx + bw * 0.45, y: by + bh * 0.1))
    tail.close()
    NSColor.white.setFill()
    bubble.fill()
    tail.fill()
    let dot = bh * 0.2
    for k in 0..<3 {
        NSColor(calibratedRed: 0.36, green: 0.30, blue: 0.78, alpha: k == 1 ? 1 : 0.55).setFill()
        let cx = bx + bw / 2 + CGFloat(k - 1) * dot * 1.7
        NSBezierPath(ovalIn: NSRect(x: cx - dot / 2, y: by + bh / 2 - dot / 2, width: dot, height: dot)).fill()
    }
    return ctx.makeImage()!
}

// Dev: `herdr-pet render-icon out.png [size]`
if args.count >= 3 && args[1] == "render-icon" {
    let size = args.count >= 4 ? Int(args[3]) ?? 1024 : 1024
    let rep = NSBitmapImageRep(cgImage: renderIcon(size: size))
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[2]))
    exit(0)
}


/// Generates the Herdr ram pet from the installed Herdr's icon. False if Herdr isn't installed.
@discardableResult
func makeHerdrRamPet(_ dir: URL, preview: URL? = nil) -> Bool {
    guard let ram = LogoRam.silhouette() else { return false }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? NSBitmapImageRep(cgImage: LogoRam.sheet(ram)).representation(using: .png, properties: [:])?
        .write(to: dir.appendingPathComponent("spritesheet.png"))
    let meta: [String: Any] = [
        "id": "herdr-ram",
        "displayName": "Herdr Ram",
        "description": "The ram from Herdr's app icon, animated. Personal use.",
        "spritesheetPath": "spritesheet.png",
    ]
    try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        .write(to: dir.appendingPathComponent("pet.json"))
    if let preview {   // on a light background
        try? NSBitmapImageRep(cgImage: LogoRam.sheet(ram, background: CGColor(gray: 0.93, alpha: 1)))
            .representation(using: .png, properties: [:])?.write(to: preview)
    }
    return true
}

/// The default pet is the built-in one (nil dir = built-in).
func defaultPet() -> (Sprite, URL?) {
    (Sprite.builtin(), nil)
}

// `herdr-pet make-pet herdr-ram [dir] [preview.png]`: the ram from Herdr's icon, default ~/.herdr-pet/pets/herdr-ram
if args.count >= 3 && args[1] == "make-pet" && args[2] == "herdr-ram" {
    let dir = args.count >= 4 ? URL(fileURLWithPath: (args[3] as NSString).expandingTildeInPath) : defaultPetDir
    guard makeHerdrRamPet(dir, preview: args.count >= 5 ? URL(fileURLWithPath: args[4]) : nil) else {
        print("無法讀取 \(LogoRam.iconPath)（需要安裝 Herdr）")
        exit(1)
    }
    print("wrote \(dir.path)")
    exit(0)
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

// Pet choice: --pet, else the saved one, else the default (Herdr ram, or built-in without Herdr).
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
        notice = "找不到原本的寵物（\(shown)），先用\(fallback)。右鍵 → 設定 → 寵物 可以重新選。"
    }
} else if wanted == nil {
    // First run: the default pet.
    (sprite, petDir) = defaultPet()
    let found = availablePets().filter { $0.dir.standardizedFileURL.path != petDir?.standardizedFileURL.path }.count
    notice = found > 0
        ? "找到 \(found) 隻寵物，右鍵 → 設定 → 寵物 可以換一隻。點我關閉。"
        : "右鍵 → 設定 → 寵物 → 選擇資料夾…，可以換成自己的寵物。點我關閉。"
}

log("start: pet=\(petDir?.path ?? "built-in") scale=\(scale) notice=\(notice ?? "-")")

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(sprite: sprite, petDir: petDir, scale: scale, notice: notice)
app.delegate = delegate
app.run()
