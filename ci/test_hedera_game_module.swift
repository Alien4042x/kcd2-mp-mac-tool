import Darwin
import Foundation

@main
struct HederaGameModuleTests {
    static func check(_ condition: @autoclosure () throws -> Bool) throws {
        let passed = try condition()
        precondition(passed)
    }

    static func expectFailure(_ action: () throws -> Void) {
        do {
            try action()
            preconditionFailure("Expected the transaction to refuse the operation")
        } catch {}
    }

    static func main() throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--interrupt" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2])
            try check(HederaGameModule(directory: directory).begin())
            _exit(0)
        }

        let files = FileManager.default
        let temp = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("kcd2mp-game-module-" + UUID().uuidString)
        try files.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: temp) }
        let armBytes = Data("ARM fixture".utf8)
        let x64Bytes = Data("x64 fixture".utf8)
        let otherBytes = Data("other program file".utf8)
        var cases = 0
        func fixture(_ test: (URL, URL, URL, URL, URL) throws -> Void) throws {
            cases += 1
            let directory = temp.appendingPathComponent(String(cases))
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            let arm = directory.appendingPathComponent("WHGameArm.dll")
            let x64 = directory.appendingPathComponent("WHGame.dll")
            let held = directory.appendingPathComponent(".kcd2mp-whgame-arm.hold")
            let receipt = directory.appendingPathComponent(".kcd2mp-whgame-arm.json")
            try armBytes.write(to: arm)
            try x64Bytes.write(to: x64)
            try test(directory, arm, x64, held, receipt)
        }

        try fixture { directory, arm, x64, held, _ in
            let module = try HederaGameModule(directory: directory)
            let originalNumber = try files.attributesOfItem(atPath: arm.path)[.systemFileNumber] as? NSNumber
            try check(module.begin())
            precondition(!files.fileExists(atPath: arm.path))
            try check(Data(contentsOf: held) == armBytes)
            try check(Data(contentsOf: x64) == x64Bytes)
            expectFailure { try module.begin() }
            try check(module.restore())
            let restoredNumber = try files.attributesOfItem(atPath: arm.path)[.systemFileNumber] as? NSNumber
            precondition(originalNumber != nil && originalNumber == restoredNumber)
            try check(!module.restore())
            try check(module.begin())
            try check(module.restore())
            precondition(!HederaGameModule.hasPendingRecovery(in: directory))
        }
        try fixture { directory, arm, _, _, _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            process.arguments = ["--interrupt", directory.path]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
            precondition(HederaGameModule.hasPendingRecovery(in: directory))
            try check(HederaGameModule(directory: directory).restore())
            try check(Data(contentsOf: arm) == armBytes)
        }
        try fixture { directory, arm, _, held, _ in
            let module = try HederaGameModule(directory: directory)
            try check(module.begin())
            try files.moveItem(at: held, to: arm)
            try check(module.restore())
            try check(!module.restore())
        }
        try fixture { directory, arm, _, held, _ in
            try otherBytes.write(to: held)
            let module = try HederaGameModule(directory: directory)
            expectFailure { try module.begin() }
            expectFailure { try module.restore() }
            try check(Data(contentsOf: arm) == armBytes)
            try check(Data(contentsOf: held) == otherBytes)
        }
        try fixture { directory, arm, _, held, _ in
            let module = try HederaGameModule(directory: directory)
            try check(module.begin())
            try otherBytes.write(to: arm)
            expectFailure { try module.restore() }
            try check(Data(contentsOf: arm) == otherBytes)
            try check(Data(contentsOf: held) == armBytes)
        }
        try fixture { directory, arm, x64, _, _ in
            try files.removeItem(at: arm)
            try files.createSymbolicLink(at: arm, withDestinationURL: x64)
            let module = try HederaGameModule(directory: directory)
            expectFailure { try module.begin() }
            try check(Data(contentsOf: x64) == x64Bytes)
        }
        try fixture { directory, arm, _, _, receipt in
            try files.createSymbolicLink(at: receipt, withDestinationURL: arm)
            let module = try HederaGameModule(directory: directory)
            expectFailure { try module.begin() }
            expectFailure { try module.restore() }
            try check(Data(contentsOf: arm) == armBytes)
        }
        try fixture { directory, arm, _, _, _ in
            try files.removeItem(at: arm)
            let module = try HederaGameModule(directory: directory)
            try check(!module.begin())
            precondition(!HederaGameModule.hasPendingRecovery(in: directory))
        }
        try fixture { directory, arm, x64, _, _ in
            try files.removeItem(at: x64)
            let module = try HederaGameModule(directory: directory)
            expectFailure { try module.begin() }
            try check(Data(contentsOf: arm) == armBytes)
        }
        print("Hedera game module transaction: \(cases) cases passed")
    }
}
