import Darwin
import Foundation

// The caller holds the launcher folder lease for the lifetime of this transaction.
final class HederaGameModule {
    private struct Identity: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ file: stat) {
            device = file.st_dev
            inode = file.st_ino
            size = file.st_size
            modifiedSeconds = file.st_mtimespec.tv_sec
            modifiedNanoseconds = file.st_mtimespec.tv_nsec
        }
    }

    private static let heldName = ".kcd2mp-whgame-arm.hold"
    private static let receiptName = ".kcd2mp-whgame-arm.json"
    private let directory: URL
    private let directoryIdentity: Identity
    private let arm: URL
    private let x64: URL
    private let held: URL
    private let receipt: URL

    init(directory: URL) throws {
        let path = directory.standardizedFileURL
        guard path.path == path.resolvingSymlinksInPath().path,
              let info = try Self.inspect(path), info.st_mode & S_IFMT == S_IFDIR else {
            throw Self.failure("Cannot verify the game module directory.")
        }
        self.directory = path
        directoryIdentity = Identity(info)
        arm = path.appendingPathComponent("WHGameArm.dll")
        x64 = path.appendingPathComponent("WHGame.dll")
        held = path.appendingPathComponent(Self.heldName)
        receipt = path.appendingPathComponent(Self.receiptName)
    }

    static func hasPendingRecovery(in directory: URL) -> Bool {
        // An inspection failure must not turn a potentially pending change into absence.
        for name in [heldName, receiptName] {
            do {
                if try inspect(directory.appendingPathComponent(name)) != nil { return true }
            } catch {
                return true
            }
        }
        return false
    }

    @discardableResult
    func begin() throws -> Bool {
        try checkDirectory()
        guard try Self.inspect(held) == nil, try Self.inspect(receipt) == nil else {
            throw Self.failure("Restore the previous ARM game module before starting again.")
        }
        guard let x64File = try Self.regularFile(x64), x64File.size > 0 else {
            throw Self.failure("The x64 WHGame.dll is missing or empty.")
        }
        guard let armFile = try Self.regularFile(arm) else { return false }
        guard armFile.size > 0, armFile != x64File else {
            throw Self.failure("Cannot distinguish the ARM and x64 game modules.")
        }

        try writeReceipt(for: armFile)
        guard try Self.regularFile(arm) == armFile, try Self.regularFile(x64) == x64File else {
            throw Self.failure("The game modules changed while preparing the launch.")
        }
        try Self.renameExclusively(arm, to: held)
        return true
    }

    @discardableResult
    func restore() throws -> Bool {
        try checkDirectory()
        guard let receiptFile = try Self.regularFile(receipt) else {
            guard try Self.inspect(held) == nil else {
                throw Self.failure("A held ARM game module has no recovery record.")
            }
            return false
        }
        let owned = try readReceipt()
        let armFile = try Self.regularFile(arm)
        let heldFile = try Self.regularFile(held)
        if let heldFile {
            guard armFile == nil, heldFile == owned else {
                throw Self.failure("The game module names or files changed. The held module was preserved.")
            }
            try Self.renameExclusively(held, to: arm)
        } else {
            guard armFile == owned else {
                throw Self.failure("Cannot identify the original ARM game module.")
            }
        }
        guard try Self.regularFile(arm) == owned, try Self.regularFile(receipt) == receiptFile else {
            throw Self.failure("Cannot verify the restored game module and its recovery record.")
        }
        try FileManager.default.removeItem(at: receipt)
        return true
    }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "HederaGameModule", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    private static func inspect(_ path: URL) throws -> stat? {
        var info = stat()
        guard lstat(path.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw failure("Cannot inspect \(path.lastPathComponent).")
        }
        return info
    }

    private static func regularFile(_ path: URL) throws -> Identity? {
        guard let info = try inspect(path) else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw failure("Expected a regular file for \(path.lastPathComponent).")
        }
        return Identity(info)
    }

    private func checkDirectory() throws {
        guard let info = try Self.inspect(directory), info.st_mode & S_IFMT == S_IFDIR,
              info.st_dev == directoryIdentity.device, info.st_ino == directoryIdentity.inode else {
            throw Self.failure("The game module directory changed during launch.")
        }
    }

    private func writeReceipt(for identity: Identity) throws {
        let temporary = directory.appendingPathComponent(".kcd2mp-game-module-\(UUID().uuidString).staging")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Self.failure("Cannot prepare the ARM game module recovery record.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); try? FileManager.default.removeItem(at: temporary) }
        try file.write(contentsOf: JSONEncoder().encode(identity))
        try file.synchronize()
        try file.close()
        try Self.renameExclusively(temporary, to: receipt)
    }

    private func readReceipt() throws -> Identity {
        let fd = open(receipt.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Self.failure("Cannot open the ARM game module recovery record.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096 else {
            throw Self.failure("Cannot verify the ARM game module recovery record.")
        }
        return try JSONDecoder().decode(Identity.self, from: file.read(upToCount: 4096) ?? Data())
    }

    private static func renameExclusively(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw failure("Cannot move \(source.lastPathComponent) without replacing an existing file.")
        }
    }
}
