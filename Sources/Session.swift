import AppKit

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

/// If the reply ends by asking you something, that question: the last line that starts with ❓, when
/// what follows it is short: up to 3 lines of anything (a recommendation), or the options as a list
/// plus up to 2 other lines. A ❓ in the middle of a sentence is just a mention, and a line merely
/// ending in ? / ？ doesn't count (replies often end on a rhetorical one).
func trailingQuestion(_ reply: String) -> String? {
    let raw = reply.split(separator: "\n").map(String.init)
        .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    let lines = raw.map { $0.trimmingCharacters(in: .whitespaces) }
    // Markdown in front of the ❓ ("**❓", "- ❓", "> ❓") still counts as starting with it.
    func lead(_ s: String) -> String {
        s.drop { "*_->#` ".contains($0) }.description
    }
    guard let i = lines.lastIndex(where: { lead($0).hasPrefix("❓") }) else { return nil }
    let after = raw[(i + 1)...]
    let others = after.filter { !isListLine($0) }.count
    guard after.count <= 3 || others <= 2 else { return nil }
    return plain(lead(lines[i]).dropFirst().description, limit: 200)
}

/// An option in a list: "- x", "* x", "• x", "A. x", "1) x", "(2) x", "**B.** x",
/// or an indented line that continues one.
private func isListLine(_ line: String) -> Bool {
    if line.first == " " || line.first == "\t" { return true }
    if ["- ", "* ", "+ ", "• "].contains(where: { line.hasPrefix($0) }) { return true }
    let s = line.drop { "*_`".contains($0) }
    // A letter needs a space after "." / ")" ("e.g." is a sentence); a number must not run on ("3.5").
    let marker = #"^(\(?[A-Za-z][.)][*_`]*\s|\(?[A-Za-z][．、）]|\(?[0-9]{1,2}[.)．、）](?![0-9])|（([A-Za-z]|[0-9]{1,2})）)"#
    return s.range(of: marker, options: .regularExpression) != nil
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
