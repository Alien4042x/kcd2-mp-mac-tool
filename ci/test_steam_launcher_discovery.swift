import Foundation

@main
struct SteamLauncherDiscoveryChecks {
    static func main() throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent("kcdmp-steam-discovery-" + UUID().uuidString)
            .standardizedFileURL.resolvingSymlinksInPath()
        defer { try? files.removeItem(at: scratch) }
        let bottle = scratch.appendingPathComponent("Steam 2")
        let steam = "Program Files (x86)/Steam/steam.exe"

        func session(_ bottle: URL, windowsPath: Bool = false) -> WindowsSteamProcess {
            let argument = windowsPath ? #"C:\Program Files (x86)\Steam\steam.exe"# : bottle.appendingPathComponent("drive_c/" + steam).path
            guard let process = WindowsSteamProcess(argument: argument, environment: ["WINEPREFIX": bottle.path]) else {
                fatalError("Steam process fixture was rejected")
            }
            return process
        }

        func install(in steamapps: URL, common: String = "Common", appID: String = "1771300") throws -> URL {
            let installName = "KingdomComeDeliverance2"
            let directory = steamapps.appendingPathComponent("\(common)/\(installName)/Bin/Win64MasterMasterSteamPGO")
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let manifest = "\"AppState\"\n{\n\"appid\" \"\(appID)\"\n\"installdir\" \"\(installName)\"\n}"
            try manifest.write(to: steamapps.appendingPathComponent("appmanifest_1771300.acf"), atomically: true, encoding: .utf8)
            try Data().write(to: directory.appendingPathComponent("KingdomCome.exe"))
            let launcher = directory.appendingPathComponent("KcdMp_launcher.exe")
            try Data().write(to: launcher)
            return launcher
        }

        func check(_ actual: URL?, equals expected: URL?, _ scenario: String) {
            guard actual?.path == expected?.path else { fatalError("Incorrect launcher selection for \(scenario)") }
        }

        let primary = bottle.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps")
        let launcher = try install(in: primary)
        check(try steamLauncher(preferred: nil, sessions: [session(bottle), session(bottle, windowsPath: true)]),
              equals: launcher, "both forms of the process path and duplicate Steam processes")

        let renamedBottle = scratch.appendingPathComponent("Steam")
        try files.moveItem(at: bottle, to: renamedBottle)
        let relativeLauncher = String(launcher.path.dropFirst(bottle.path.count + 1))
        let renamedLauncher = renamedBottle.appendingPathComponent(relativeLauncher)
        check(try steamLauncher(preferred: nil, sessions: [session(renamedBottle, windowsPath: true)]),
              equals: renamedLauncher, "renamed bottle")
        check(try steamLauncher(preferred: launcher, sessions: [session(renamedBottle)]),
              equals: renamedLauncher, "saved path in another bottle")

        let newPrimary = renamedBottle.appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps")
        let extra = renamedBottle.appendingPathComponent("drive_c/Extra Library/steamapps")
        let extraLauncher = try install(in: extra, common: "common")
        let libraryConfig = newPrimary.appendingPathComponent("libraryfolders.vdf")
        try #"""
        "libraryfolders"
        {
            "1" { }
            "path" "C:\\Extra Library"
        }
        """#.write(to: libraryConfig, atomically: true, encoding: .utf8)
        check(try steamLauncher(preferred: nil, sessions: [session(renamedBottle)]), equals: nil, "two valid installations")
        check(try steamLauncher(preferred: renamedLauncher, sessions: [session(renamedBottle)]),
              equals: renamedLauncher, "explicit choice in the running bottle")

        try files.removeItem(at: renamedLauncher)
        try files.createDirectory(at: renamedLauncher, withIntermediateDirectories: false)
        check(try steamLauncher(preferred: nil, sessions: [session(renamedBottle)]),
              equals: extraLauncher, "only the second library has the actual launcher file")
        let extraManifest = extra.appendingPathComponent("appmanifest_1771300.acf")
        try "\"appid\" \"1771300\"\n\"installdir\" \"..\\other\"".write(to: extraManifest, atomically: true, encoding: .utf8)
        check(try steamLauncher(preferred: nil, sessions: [session(renamedBottle)]), equals: nil, "escaping install directory")
        _ = try install(in: extra, common: "common", appID: "42")
        check(try steamLauncher(preferred: nil, sessions: [session(renamedBottle)]), equals: nil, "wrong app ID")

        let outside = scratch.appendingPathComponent("Other/drive_c/Windows Library/steamapps")
        _ = try install(in: outside)
        let otherLibrary = outside.deletingLastPathComponent().path.replacingOccurrences(of: "/", with: #"\\"#)
        try "\"path\" \"Z:\(otherLibrary)\"".write(to: libraryConfig, atomically: true, encoding: .utf8)
        check(try steamLauncher(preferred: nil, sessions: [session(renamedBottle)]), equals: nil, "library in another bottle")

        let wrongPrefix = WindowsSteamProcess(argument: renamedBottle.appendingPathComponent("drive_c/" + steam).path,
                                              environment: ["WINEPREFIX": bottle.path])
        guard let wrongPrefix else { fatalError("Steam fixture failed before prefix verification") }
        do {
            _ = try steamLauncher(preferred: nil, sessions: [wrongPrefix])
            fatalError("Accepted Steam from an unverified prefix")
        } catch SteamProcessError.missingEnvironment { }
        do {
            _ = try steamLauncher(preferred: nil, sessions: [])
            fatalError("Opened the picker before Windows Steam was available")
        } catch SteamProcessError.notRunning { }

        print("Steam launcher discovery passed: path formats, renamed bottle, library selection, ambiguity and missing Steam")
    }
}
