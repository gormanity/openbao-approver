import Foundation
import Darwin

/// Demo only: empty, owner-only files named <accessor>.request.
/// The filename carries the entire request. No file content is interpreted.
public struct DemoInbox {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    public func drain(accept: (URL) -> Bool) throws {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { throw ApprovalError.unavailable }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else { throw ApprovalError.invalidHandoff }
        // Enumerate through the pinned directory descriptor, not an untrusted replacement.
        guard let stream = fdopendir(dup(folder)) else { throw ApprovalError.unavailable }
        defer { closedir(stream) }
        var candidates = 0
        while let entry = readdir(stream), candidates < 50 {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            guard name.hasSuffix(".request"),
                  let accessor = try? Handoff.validateUUID(String(name.dropLast(8))) else { continue }
            candidates += 1
            let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard file >= 0 else { continue }
            var fileInfo = stat()
            let safe = fstat(file, &fileInfo) == 0 && fileInfo.st_mode & S_IFMT == S_IFREG &&
                fileInfo.st_uid == getuid() && fileInfo.st_mode & 0o077 == 0 && fileInfo.st_size == 0
            close(file)
            guard safe else { continue }
            let url = URL(string: "openbao-approver://request?accessor=\(accessor)")!
            if accept(url) {
                guard renameat(folder, name, folder, accessor + ".accepted") == 0 else { throw ApprovalError.unavailable }
            }
        }
    }
}
