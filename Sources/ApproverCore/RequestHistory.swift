import Foundation
import Darwin
import CryptoKit

/// A display record, never an input to authorization or request delivery.
public struct HistoryEntry: Identifiable, Codable, Equatable {
    public enum Outcome: String, Codable {
        case approved, denied, expired, interrupted
        public var title: String {
            switch self {
            case .approved: return "Approved"
            case .denied: return "Denied locally"
            case .expired: return "Expired locally"
            case .interrupted: return "No decision recorded"
            }
        }
    }
    public let id: String
    public let recorded: Date
    public let outcome: Outcome
    public let metadata: Metadata?
    public let preview: String?
    public let legacyReceipt: Bool

    public init(_ request: ApprovalRequest, recorded: Date = Date()) {
        id = request.id
        self.recorded = recorded
        metadata = request.metadata
        preview = request.metadata == nil ? request.context?.credentialPath : nil
        legacyReceipt = false
        switch request.status {
        case .approved: outcome = .approved
        case .denied: outcome = .denied
        case .expired: outcome = .expired
        default: outcome = .interrupted
        }
    }

    fileprivate init(denial: String, date: Date) {
        id = denial
        recorded = date
        outcome = .denied
        metadata = nil
        preview = nil
        legacyReceipt = true
    }

    fileprivate func validate() throws {
        guard try Handoff.validate(id) == id, recorded.timeIntervalSince1970.isFinite,
              (0...253402300799).contains(recorded.timeIntervalSince1970),
              (metadata?.approved == true) == (outcome == .approved) else { throw ApprovalError.invalidMetadata }
        _ = try metadata?.validate()
        if let preview {
            guard metadata == nil else { throw ApprovalError.invalidMetadata }
            _ = try RequestContext(reason: "-", field: "-", command: "-", directory: "/", credentialPath: preview)
        }
    }
}

public struct RequestHistory {
    private let base: URL
    public init(base: URL) { self.base = base }

    private func directory(_ name: String, create: Bool) throws -> Int32 {
        let parent = open(base.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
        guard parent >= 0 else { throw ApprovalError.unavailable }
        defer { close(parent) }
        try validate(parent)
        if create && mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw ApprovalError.unavailable }
        let fd = openat(parent, name, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
        if !create && fd < 0 && errno == ENOENT { return -1 }
        guard fd >= 0 else { throw ApprovalError.unavailable }
        do { try validate(fd); return fd } catch { close(fd); throw error }
    }

    private func validate(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw ApprovalError.unavailable
        }
    }

    public func save(_ entry: HistoryEntry) throws {
        try entry.validate()
        let data = try JSONEncoder().encode(entry)
        let folder = try directory("history-v1", create: true)
        defer { close(folder) }
        let name = try Handoff.receiptName(entry.id) + ".json"
        let temp = UUID().uuidString + ".tmp"
        let fd = openat(folder, temp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ApprovalError.unavailable }
        defer { close(fd); unlinkat(folder, temp, 0) }
        guard data.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == data.count,
              fsync(fd) == 0, renameat(folder, temp, folder, name) == 0 else {
            throw ApprovalError.unavailable
        }
    }

    // Retain only a one-way replay marker after a summary is removed. A
    // denial receipt can still be needed by a waiting requester.
    private static func marker(_ id: String) throws -> String {
        let key = try Handoff.validate(id)
        return ".removed-" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func wasRemoved(_ id: String) throws -> Bool {
        let folder = try directory("history-v1", create: false)
        guard folder >= 0 else { return false }
        defer { close(folder) }
        var info = stat()
        if fstatat(folder, try Self.marker(id), &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw ApprovalError.unavailable }
        return false
    }

    public func forget(_ id: String) throws {
        let folder = try directory("history-v1", create: true)
        defer { close(folder) }
        let marker = try Self.marker(id)
        let fd = openat(folder, marker, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        if fd >= 0 { close(fd) } else if errno != EEXIST { throw ApprovalError.unavailable }
        let name = try Handoff.receiptName(id) + ".json"
        if unlinkat(folder, name, 0) != 0 && errno != ENOENT { throw ApprovalError.unavailable }
    }

    public func load() throws -> (entries: [HistoryEntry], skipped: Bool) {
        var records = [String: HistoryEntry]()
        var skipped = false
        for name in ["history-v1", "cancelled"] {
            let legacy = name == "cancelled"
            let folder = try directory(name, create: false)
            if folder < 0 { continue }
            guard let stream = fdopendir(folder) else { close(folder); throw ApprovalError.unavailable }
            defer { closedir(stream) }
            while let item = readdir(stream) {
                let file = withUnsafePointer(to: &item.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                guard !file.hasPrefix("."), legacy || file.hasSuffix(".json") else { continue }
                do {
                    let fd = openat(folder, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                    guard fd >= 0 else { throw ApprovalError.unavailable }
                    defer { close(fd) }
                    try validate(fd)
                    var info = stat()
                    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                          info.st_nlink == 1, (1...8192).contains(info.st_size) else { throw ApprovalError.invalidMetadata }
                    var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
                    guard read(fd, &bytes, bytes.count) == info.st_size else { throw ApprovalError.unavailable }
                    let entry: HistoryEntry
                    if legacy {
                        guard bytes == Array("denied\n".utf8) else { throw ApprovalError.invalidMetadata }
                        let id = try Self.legacyID(file)
                        guard records[id] == nil, try !wasRemoved(id) else { continue }
                        entry = HistoryEntry(denial: id, date: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)))
                    } else {
                        entry = try JSONDecoder().decode(HistoryEntry.self, from: Data(bytes))
                        guard !entry.legacyReceipt, try Handoff.receiptName(entry.id) + ".json" == file else {
                            throw ApprovalError.invalidMetadata
                        }
                    }
                    try entry.validate()
                    records[entry.id] = entry
                } catch { skipped = true }
            }
        }
        return (records.values.sorted { $0.recorded > $1.recorded }, skipped)
    }

    private static func legacyID(_ file: String) throws -> String {
        var id = file
        if file.hasPrefix("opaque-") {
            let hex = Array(file.utf8.dropFirst(7))
            guard [48, 62].contains(hex.count) else { throw ApprovalError.invalidHandoff }
            let bytes = try stride(from: 0, to: hex.count, by: 2).map { i -> UInt8 in
                guard let value = UInt8(String(decoding: hex[i...i+1], as: UTF8.self), radix: 16) else {
                    throw ApprovalError.invalidHandoff
                }
                return value
            }
            id = String(decoding: bytes, as: UTF8.self)
        }
        guard try Handoff.receiptName(id) == file else { throw ApprovalError.invalidHandoff }
        return id
    }
}

public enum HistoryFilter: String, CaseIterable {
    case all = "All requests", waiting = "Waiting", approved = "Approved", denied = "Denied"
    case expired = "Expired", interrupted = "No decision"

    public func matches(_ request: ApprovalRequest, search: String) -> Bool {
        matches(HistoryEntry(request), search: search, waiting: !request.terminal)
    }

    public func matches(_ entry: HistoryEntry, search: String, waiting: Bool = false) -> Bool {
        let category: HistoryFilter
        switch entry.outcome {
        case .approved: category = .approved
        case .denied: category = .denied
        case .expired: category = .expired
        case .interrupted: category = waiting ? .waiting : .interrupted
        }
        guard self == .all || self == category else { return false }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [entry.id, entry.preview, entry.metadata?.path, entry.metadata?.entityName,
            entry.metadata?.entityID].compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}
