import Foundation
import Darwin
import ApproverCore

// Cancellation receipts are nonsecret, never authorization evidence. Same-uid writers
// can forge them (denial of service), but cannot release a server credential.
struct Receipts {
    static var directory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OpenBao Approver/cancelled", isDirectory: true) }
    static func directoryFD() throws -> Int32 {
        let parent = directory.deletingLastPathComponent()
        // Ensure both app-specific components are owner-only and not symlinks.
        for url in [parent, directory] {
            if mkdir(url.path, 0o700) != 0 && errno != EEXIST { throw PrivateError.transport }
            var status = stat()
            guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
                  status.st_uid == getuid(), status.st_mode & 0o077 == 0 else { throw PrivateError.transport }
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw PrivateError.transport }
        return fd
    }
    static func denied(_ accessor: String) throws -> Bool {
        let key = try Handoff.receiptName(accessor); let dir = try directoryFD(); defer { close(dir) }
        var status = stat()
        if fstatat(dir, key, &status, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw PrivateError.transport
    }
    static func deny(_ accessor: String) throws {
        let key = try Handoff.receiptName(accessor); let dir = try directoryFD(); defer { close(dir) }
        let fd = openat(dir, key, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd < 0 { if errno == EEXIST { return }; throw PrivateError.transport }
        defer { close(fd) }
        let bytes = Array("denied\n".utf8)
        guard bytes.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == bytes.count else { throw PrivateError.transport }
    }
}
