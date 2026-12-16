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
