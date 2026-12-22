import Foundation
import Darwin

enum SteamProcessError: LocalizedError {
    case notRunning
    case missingEnvironment
    case ambiguousSession
    case serverNotRunning
    case gameAlreadyRunning
    case debuggerStillRunning
    case processInspectionFailed

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "Start Windows Steam in the same Wine bottle, then try Connect again."
        case .missingEnvironment:
            return "Could not verify the running Steam Wine prefix and runtime. Restart Windows Steam in the selected bottle and try again."
        case .ambiguousSession:
            return "Multiple Windows Steam sessions use this bottle with different Wine settings. Close the extra Steam session and try again."
        case .serverNotRunning:
            return "Windows Steam is visible, but its Wine server is not running in the selected bottle. Restart Steam in that bottle and try again."
        case .gameAlreadyRunning:
            return "KCD2 is already running in this Steam bottle. Close the game or its Wine debugger before connecting again. Steam can stay open."
        case .debuggerStillRunning:
            return "A Wine debugger is still open in this Steam bottle. Close it before connecting again. Steam can stay open."
        case .processInspectionFailed:
            return "Could not check whether KCD2 is still running. Try Connect again after closing the game."
        }
    }
}

private struct SteamProcessSnapshot {
    let arguments: [String]
    let environment: [String: String]
}

private func processSnapshot(pid: Int32) -> SteamProcessSnapshot? {
    var mib = [Int32(CTL_KERN), Int32(KERN_PROCARGS2), pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
        return nil
    }
    var bytes = [UInt8](repeating: 0, count: size)
    guard bytes.withUnsafeMutableBytes({ sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }) == 0 else {
        return nil
    }
    bytes = Array(bytes.prefix(size))
    let argumentCount = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    guard (1...256).contains(argumentCount) else { return nil }

    var offset = MemoryLayout<Int32>.size
    func readString() -> String? {
        guard offset < bytes.count else { return nil }
        let start = offset
        while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
        guard offset < bytes.count else { return nil }
        let result = String(decoding: bytes[start..<offset], as: UTF8.self)
        offset += 1
        return result
    }
    func skipZeros() {
        while offset < bytes.count && bytes[offset] == 0 { offset += 1 }
    }

    guard readString() != nil else { return nil } // Wine loader path
    skipZeros()
    var arguments: [String] = []
    for _ in 0..<argumentCount {
        guard let argument = readString() else { return nil }
        arguments.append(argument)
    }
    skipZeros()
    var environment: [String: String] = [:]
    while let entry = readString(), !entry.isEmpty {
        guard let separator = entry.firstIndex(of: "=") else { continue }
        environment[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
    }
    return SteamProcessSnapshot(arguments: arguments, environment: environment)
}

private func processIDs(matching name: String) throws -> [Int32] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    process.arguments = ["-f", name]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = Pipe()
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 || process.terminationStatus == 1 else {
        throw SteamProcessError.processInspectionFailed
    }
    return String(decoding: data, as: UTF8.self)
        .split(whereSeparator: \.isNewline)
        .compactMap { Int32($0) }
}

private func wineExecutablePath(_ argument: String, prefix: String) -> String? {
    let path = argument.replacingOccurrences(of: "\\", with: "/")
    if path.hasPrefix("/") { return path }
    guard path.count >= 3, path[path.index(path.startIndex, offsetBy: 1)] == ":",
          path[path.index(path.startIndex, offsetBy: 2)] == "/" else { return nil }
    switch path.prefix(1).lowercased() {
    case "c": return prefix + "/drive_c" + path.dropFirst(2)
    case "z": return String(path.dropFirst(2))
    default: return nil
    }
}

private func bottlePath(for path: String) -> String? {
    guard let drive = path.range(of: "/drive_c/"), drive.lowerBound > path.startIndex else { return nil }
    return URL(fileURLWithPath: String(path[..<drive.lowerBound])).standardizedFileURL.resolvingSymlinksInPath().path
}

struct WindowsSteamProcess {
    let executable: URL
    let bottle: String
    let environment: [String: String]

    init?(argument: String, environment: [String: String]) {
        guard let path = wineExecutablePath(argument, prefix: environment["WINEPREFIX"] ?? ""),
              let bottle = bottlePath(for: path) else { return nil }
        let executable = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard executable.lastPathComponent.lowercased() == "steam.exe" else { return nil }
        self.executable = executable
        self.bottle = bottle
        self.environment = environment
    }

    var belongsToBottle: Bool {
        guard let prefix = environment["WINEPREFIX"], prefix.hasPrefix("/") else { return false }
        return URL(fileURLWithPath: prefix).standardizedFileURL.resolvingSymlinksInPath().path == bottle
            && bottlePath(for: executable.path) == bottle
    }
}

func runningWindowsSteam() throws -> [WindowsSteamProcess] {
    try processIDs(matching: "steam.exe").compactMap { pid in
        guard let snapshot = processSnapshot(pid: pid), let argument = snapshot.arguments.first else { return nil }
        return WindowsSteamProcess(argument: argument, environment: snapshot.environment)
    }
}

private func steamMetadata(at path: URL) throws -> String? {
    do { return try String(contentsOf: path, encoding: .utf8) }
    catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
}

private func steamValues(_ text: String, key: String) -> [String] {
    text.split(whereSeparator: \.isNewline).compactMap { line in
        let fields = line.trimmingCharacters(in: .whitespaces).split(separator: "\"", omittingEmptySubsequences: false)
        guard fields.count >= 5, fields[0].isEmpty, fields[1] == key else { return nil }
        return String(fields[3])
    }
}

private func steamGameLaunchers(steam: WindowsSteamProcess) throws -> [URL] {
    let primary = steam.executable.deletingLastPathComponent().appendingPathComponent("steamapps")
        .standardizedFileURL.resolvingSymlinksInPath()
    guard bottlePath(for: primary.path) == steam.bottle else { return [] }
    let folders = try steamMetadata(at: primary.appendingPathComponent("libraryfolders.vdf")) ?? ""
    let extraLibraries = steamValues(folders, key: "path").compactMap { value -> URL? in
        guard let path = wineExecutablePath(value.replacingOccurrences(of: "\\\\", with: "\\"), prefix: steam.bottle) else { return nil }
        return URL(fileURLWithPath: path).appendingPathComponent("steamapps").standardizedFileURL.resolvingSymlinksInPath()
    }

    var launchers: [URL] = []
    for steamapps in Set([primary] + extraLibraries) where bottlePath(for: steamapps.path) == steam.bottle {
        guard let manifest = try steamMetadata(at: steamapps.appendingPathComponent("appmanifest_1771300.acf")),
              steamValues(manifest, key: "appid") == ["1771300"],
              let install = steamValues(manifest, key: "installdir").first, !install.isEmpty,
              install != ".", install != "..", !install.contains("/"), !install.contains("\\") else { continue }
        let libraries = try FileManager.default.contentsOfDirectory(at: steamapps, includingPropertiesForKeys: nil)
        for common in libraries where common.lastPathComponent.lowercased() == "common" {
            let bin = common.appendingPathComponent(install).appendingPathComponent("Bin/Win64MasterMasterSteamPGO")
            let launcher = bin.appendingPathComponent("KcdMp_launcher.exe").standardizedFileURL.resolvingSymlinksInPath()
            let game = bin.appendingPathComponent("KingdomCome.exe").standardizedFileURL.resolvingSymlinksInPath()
            guard bottlePath(for: launcher.path) == steam.bottle, bottlePath(for: game.path) == steam.bottle,
                  launcher.lastPathComponent == "KcdMp_launcher.exe",
                  game.deletingLastPathComponent().path == launcher.deletingLastPathComponent().path,
                  (try? launcher.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  (try? game.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            launchers.append(launcher)
        }
    }
    return launchers
}

func steamLauncher(preferred: URL?, sessions: [WindowsSteamProcess]) throws -> URL? {
    let active = sessions.filter(\.belongsToBottle)
    if let preferred, active.isEmpty || active.contains(where: { $0.bottle == bottlePath(for: preferred.path) }) {
        return preferred
    }
    guard !sessions.isEmpty else { throw SteamProcessError.notRunning }
    guard !active.isEmpty else { throw SteamProcessError.missingEnvironment }
    var scanned = Set<String>()
    var candidates = Set<URL>()
    for steam in active where scanned.insert(steam.executable.path).inserted {
        candidates.formUnion(try steamGameLaunchers(steam: steam))
    }
    return candidates.count == 1 ? candidates.first : nil
}

private func steamGameLanguage(prefix: String) -> [String: String] {
    let manifest = URL(fileURLWithPath: prefix)
        .appendingPathComponent("drive_c/Program Files (x86)/Steam/steamapps/appmanifest_1771300.acf")
    guard let contents = try? String(contentsOf: manifest, encoding: .utf8) else { return [:] }
    let language = contents.split(whereSeparator: \.isNewline).lazy.compactMap { line -> String? in
        let fields = line.trimmingCharacters(in: .whitespaces).split(separator: "\"", omittingEmptySubsequences: false)
        guard fields.count >= 4, fields[1] == "language" else { return nil }
        return String(fields[3])
    }.first
    guard let language,
          language.range(of: #"^[A-Za-z_-]+$"#, options: .regularExpression) != nil else { return [:] }
    let locales = [
        "czech": "cs_CZ.UTF-8", "english": "en_US.UTF-8", "german": "de_DE.UTF-8",
        "french": "fr_FR.UTF-8", "italian": "it_IT.UTF-8", "spanish": "es_ES.UTF-8",
        "polish": "pl_PL.UTF-8", "russian": "ru_RU.UTF-8", "japanese": "ja_JP.UTF-8",
        "korean": "ko_KR.UTF-8", "portuguese": "pt_PT.UTF-8", "brazilian": "pt_BR.UTF-8",
        "turkish": "tr_TR.UTF-8", "ukrainian": "uk_UA.UTF-8", "schinese": "zh_CN.UTF-8",
        "tchinese": "zh_TW.UTF-8"
    ]
    var result = ["SteamAppLanguage": language]
    if let locale = locales[language] {
        result["LANG"] = locale
        result["LC_ALL"] = locale
    }
    return result
}

func gameProcessIDs(launcherPath: String) throws -> Set<Int32> {
    guard let bottleRange = launcherPath.range(of: "/drive_c/") else {
        throw SteamProcessError.notRunning
    }
    let bottle = URL(fileURLWithPath: String(launcherPath[..<bottleRange.lowerBound]))
        .standardizedFileURL.resolvingSymlinksInPath().path
    let expected = URL(fileURLWithPath: launcherPath).deletingLastPathComponent()
        .appendingPathComponent("KingdomCome.exe").standardizedFileURL.resolvingSymlinksInPath().path
    var found = Set<Int32>()
    for pid in try processIDs(matching: "KingdomCome.exe") {
        guard let snapshot = processSnapshot(pid: pid), let executable = snapshot.arguments.first,
              let prefix = snapshot.environment["WINEPREFIX"],
              URL(fileURLWithPath: prefix).standardizedFileURL.resolvingSymlinksInPath().path == bottle,
              let processPath = wineExecutablePath(executable, prefix: bottle),
              URL(fileURLWithPath: processPath).standardizedFileURL.resolvingSymlinksInPath().path
                  .caseInsensitiveCompare(expected) == .orderedSame
        else { continue }
        found.insert(pid)
    }
    return found
}

func launcherProcessIDs(launcherPath: String) throws -> Set<Int32> {
    let expected = URL(fileURLWithPath: launcherPath).standardizedFileURL.resolvingSymlinksInPath().path
    var found = Set<Int32>()
    for pid in try processIDs(matching: "KcdMp_launcher.exe") {
        guard let snapshot = processSnapshot(pid: pid) else {
            if kill(pid, 0) != 0 && errno == ESRCH { continue }
            throw SteamProcessError.processInspectionFailed
        }
        guard let executable = snapshot.arguments.first, let prefix = snapshot.environment["WINEPREFIX"],
              let path = wineExecutablePath(executable, prefix: prefix) else { continue }
        if URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
            .caseInsensitiveCompare(expected) == .orderedSame { found.insert(pid) }
    }
    return found
}

func debuggerProcessIDs(launcherPath: String) throws -> Set<Int32> {
    guard let bottleRange = launcherPath.range(of: "/drive_c/") else {
        throw SteamProcessError.notRunning
    }
    let bottle = URL(fileURLWithPath: String(launcherPath[..<bottleRange.lowerBound]))
        .standardizedFileURL.resolvingSymlinksInPath().path
    var found = Set<Int32>()
    for pid in try processIDs(matching: "winedbg.exe") {
        guard let snapshot = processSnapshot(pid: pid), let executable = snapshot.arguments.first,
              executable.replacingOccurrences(of: "\\", with: "/")
                  .split(separator: "/").last?.lowercased() == "winedbg.exe",
              let prefix = snapshot.environment["WINEPREFIX"],
              URL(fileURLWithPath: prefix).standardizedFileURL.resolvingSymlinksInPath().path == bottle
        else { continue }
        found.insert(pid)
    }
    return found
}

func sessionProcessIDs(launcherPath: String) throws -> Set<Int32> {
    try gameProcessIDs(launcherPath: launcherPath).union(debuggerProcessIDs(launcherPath: launcherPath))
}

func verifyGameNotRunning(launcherPath: String) throws {
    if !(try gameProcessIDs(launcherPath: launcherPath)).isEmpty {
        throw SteamProcessError.gameAlreadyRunning
    }
    if !(try debuggerProcessIDs(launcherPath: launcherPath)).isEmpty {
        throw SteamProcessError.debuggerStillRunning
    }
}

func verifyRunningWineServer(environment: [String: String]) throws {
    guard let serverPath = environment["WINESERVER"] else {
        throw SteamProcessError.missingEnvironment
    }
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: serverPath)
    probe.arguments = ["-k0"] // Signal 0 checks this prefix without stopping its wineserver.
    probe.environment = environment
    probe.standardOutput = FileHandle.nullDevice
    probe.standardError = FileHandle.nullDevice
    do { try probe.run() } catch { throw SteamProcessError.serverNotRunning }
    let deadline = Date().addingTimeInterval(3)
    while probe.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    if probe.isRunning {
        probe.terminate()
        let grace = Date().addingTimeInterval(1)
        while probe.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.05) }
        if probe.isRunning { _ = Darwin.kill(probe.processIdentifier, SIGKILL) }
    }
    probe.waitUntilExit()
    guard probe.terminationStatus == 0 else { throw SteamProcessError.serverNotRunning }
}

func environmentForRunningSteam(launcherPath: String) throws -> [String: String] {
    guard let selectedBottle = bottlePath(for: launcherPath) else { throw SteamProcessError.notRunning }
    let isCrossOver = FileManager.default.fileExists(atPath: selectedBottle + "/cxbottle.conf")
    var foundSteam = false
    var selectedEnvironment: [String: String]?
    var selectedIdentity: [String]?
    for steam in try runningWindowsSteam() where steam.bottle == selectedBottle {
        foundSteam = true
        guard steam.belongsToBottle, let prefix = steam.environment["WINEPREFIX"] else { continue }
        var environment = steam.environment
        let server: String
        let identity: [String]
        if isCrossOver {
            guard let bottleName = environment["CX_BOTTLE"], !bottleName.isEmpty,
                  let root = environment["CX_ROOT"], root.hasPrefix("/"),
                  FileManager.default.isExecutableFile(atPath: root + "/bin/wine"),
                  let runningServer = environment["WINESERVER"] else { continue }
            server = runningServer
            identity = [prefix, root, bottleName, server]
        } else {
            guard let wine = environment["WINE"], wine.hasPrefix("/"),
                  FileManager.default.isExecutableFile(atPath: wine) else { continue }
            server = environment["WINESERVER"] ??
                URL(fileURLWithPath: wine).deletingLastPathComponent().appendingPathComponent("wineserver").path
            identity = [prefix, wine, server]
        }
        guard server.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: server) else { continue }
        // The socket number belongs to the Steam process and cannot be reused by our child.
        environment.removeValue(forKey: "WINESERVERSOCKET")
        environment["WINESERVER"] = server
        environment.merge(steamGameLanguage(prefix: selectedBottle)) { _, gameValue in gameValue }
        if let selectedIdentity, selectedIdentity != identity { throw SteamProcessError.ambiguousSession }
        selectedIdentity = identity
        selectedEnvironment = environment
    }
    if let selectedEnvironment { return selectedEnvironment }
    if foundSteam { throw SteamProcessError.missingEnvironment }
    throw SteamProcessError.notRunning
}
