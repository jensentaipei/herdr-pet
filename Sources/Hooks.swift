import AppKit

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
