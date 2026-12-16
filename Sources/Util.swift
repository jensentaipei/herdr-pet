import AppKit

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
