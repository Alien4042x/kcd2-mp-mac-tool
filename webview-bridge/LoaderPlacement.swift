import Foundation
import CryptoKit
import Darwin

enum PlacementError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

func fileSHA256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
}

final class LauncherFolderLease {
    let directory: URL
    private var descriptor: Int32 = -1

    init(directory: URL) throws {
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
        let path = self.directory.appendingPathComponent(".kcd2mp-webview-loader.lock")
        descriptor = open(path.path, O_RDWR | O_CREAT | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw PlacementError.message("Cannot open the launcher session lock.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            descriptor = -1
            throw PlacementError.message("KCD2MP Mac is already using this multiplayer folder.")
        }
    }

    deinit {
        if descriptor >= 0 { flock(descriptor, LOCK_UN); close(descriptor) }
    }
}

func wineSystemDirectory(prefix: URL) throws -> URL {
    let bottle = prefix.standardizedFileURL.resolvingSymlinksInPath()
    let directory = bottle.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
    guard directory.path == directory.resolvingSymlinksInPath().path,
          (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
        throw PlacementError.message("Could not verify the System32 directory in the selected Wine bottle.")
    }
    return directory
}

// Own only the DLL created by this app. Existing or replaced files are preserved.
final class LoaderPlacement {
    private struct Receipt: Codable {
        let sha256: String
        let inode: UInt64
        let device: Int32
    }
    let target: URL
    private let receiptURL: URL
    private let lease: LauncherFolderLease
    private var receipt: Receipt?

    init(directory: URL, loader: URL, expectedHash: String, lease: LauncherFolderLease? = nil,
         stateDirectory: URL? = nil) throws {
        let state = (stateDirectory ?? directory).standardizedFileURL.resolvingSymlinksInPath()
        target = directory.appendingPathComponent("WebView2Loader.dll")
        receiptURL = state.appendingPathComponent(".kcd2mp-webview-loader.json")
        if let lease {
            guard lease.directory == state else {
                throw PlacementError.message("The multiplayer folder lock belongs to another directory.")
            }
            self.lease = lease
        } else {
            self.lease = try LauncherFolderLease(directory: state)
        }
        let data = try Data(contentsOf: loader)
        guard data.starts(with: [0x4d, 0x5a]), try fileSHA256(loader) == expectedHash else {
            throw PlacementError.message("The bundled WebKit bridge is damaged.")
        }
        if FileManager.default.fileExists(atPath: receiptURL.path) {
            let previous = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptURL))
            try removeOwned(previous)
            try FileManager.default.removeItem(at: receiptURL)
        }
        let staged = state.appendingPathComponent(".kcd2mp-webview-loader-\(UUID().uuidString).staging")
        let fd = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw PlacementError.message("Cannot prepare the temporary WebKit bridge.") }
        defer { try? FileManager.default.removeItem(at: staged) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var identity = stat()
        guard fstat(fd, &identity) == 0 else {
            try? output.close()
            throw PlacementError.message("Cannot identify the temporary WebKit bridge.")
        }
        let owned = Receipt(sha256: expectedHash, inode: identity.st_ino, device: identity.st_dev)
        try output.write(contentsOf: data)
        try output.synchronize()
        try output.close()
        guard try fileSHA256(staged) == expectedHash else { throw PlacementError.message("Temporary bridge verification failed.") }
        // Record ownership before publishing the DLL. link never replaces an existing file.
        try JSONEncoder().encode(owned).write(to: receiptURL, options: .atomic)
        guard link(staged.path, target.path) == 0 else {
            let failure = errno
            try FileManager.default.removeItem(at: receiptURL)
            if failure == EEXIST {
                throw PlacementError.message("A WebView2Loader.dll already exists here. It has been left unchanged.")
            }
            throw PlacementError.message("Cannot publish the temporary WebKit bridge.")
        }
        receipt = owned
    }

    private func removeOwned(_ owned: Receipt) throws {
        var current = stat()
        guard lstat(target.path, &current) == 0 else {
            if errno == ENOENT { return }
            throw PlacementError.message("Cannot inspect the temporary WebKit bridge.")
        }
        guard current.st_mode & S_IFMT == S_IFREG, current.st_ino == owned.inode,
              current.st_dev == owned.device, try fileSHA256(target) == owned.sha256 else {
            throw PlacementError.message("The temporary bridge was changed by another program. It has been left unchanged.")
        }
        try FileManager.default.removeItem(at: target)
    }

    @discardableResult
    func cleanup() throws -> Bool {
        guard let owned = receipt else { return false }
        try removeOwned(owned)
        try FileManager.default.removeItem(at: receiptURL)
        receipt = nil
        return true
    }

    deinit {
        _ = try? cleanup()
    }
}
