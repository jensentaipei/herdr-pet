import AppKit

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
