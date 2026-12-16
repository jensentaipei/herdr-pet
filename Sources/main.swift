// herdr-pet — a tiny desktop pet that follows Claude Code, Codex and Cursor CLI sessions running in Herdr.
//
//   herdr-pet hook <prompt|pre|tool|permission|notify|reply|stop|end> [claude|codex|cursor]   (called by agent hooks, JSON on stdin)
//   herdr-pet [--pet <dir>] [--scale <n>]                      (runs the pet)
//
// Click the pet: jump to the most urgent session in Herdr (or just open Herdr when none is active). Drag: move. Right-click: session list / quit.
// Right-click → 模式 → 動態島: the sessions show beside / under the MacBook notch instead, one line each.

import AppKit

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
