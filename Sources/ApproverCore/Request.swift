import Foundation

public enum ApprovalError: Error { case invalidHandoff, invalidMetadata, changed, expired, unavailable }
public struct Handoff: Equatable {
    public let accessor: String
    public init(url: URL) throws {
        guard url.scheme == "openbao-approver", url.host == "request", url.path.isEmpty,
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              parts.count == 1, parts[0].name == "accessor", let value = parts[0].value else { throw ApprovalError.invalidHandoff }
        accessor = try Self.validate(value)
    }
    public static func validate(_ value: String) throws -> String {
        if value.range(of: #"\A[A-Za-z0-9]{24}(?:\.[A-Za-z0-9]{6})?\z"#, options: .regularExpression) != nil {
            return value // OpenBao opaque accessors are case-sensitive.
        }
        return try validateUUID(value)
    }
    public static func receiptName(_ value: String) throws -> String {
        let key = try validate(value)
        // Hex preserves opaque accessor case on case-insensitive filesystems.
        return key.count != 36 ? "opaque-" + key.utf8.map { String(format: "%02x", $0) }.joined() : key
    }
    public static func validateUUID(_ value: String) throws -> String {
        guard value.count == 36, let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value.lowercased() else { throw ApprovalError.invalidHandoff }
        return value.lowercased()
    }
}
public struct Metadata: Codable, Equatable {
    public let path: String
    public let operation: String
    public let entityID: String
    public let entityName: String
    public let approved: Bool
    public init(path: String, operation: String, entityID: String, entityName: String, approved: Bool = false) throws {
        let project = ProjectScope.namespace(for: path)
        let parts = entityID.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == (project == nil ? 1 : 2),
              parts.count == 1 || parts[1].range(of: #"\A[A-Za-z0-9]{6}\z"#, options: .regularExpression) != nil,
              ProjectScope.accepts(path), !path.split(separator: "/").contains(".."),
              path.count <= 256, path.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }),
              operation == "read", UUID(uuidString: String(parts[0])) != nil,
              !entityName.isEmpty, entityName.count <= 128,
              entityName.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }) else { throw ApprovalError.invalidMetadata }
        self.path = path; self.operation = operation; self.entityID = entityID; self.entityName = entityName; self.approved = approved
    }
    public func validate() throws -> Metadata { try Metadata(path: path, operation: operation, entityID: entityID, entityName: entityName, approved: approved) }
    public func sameRequest(as other: Metadata) -> Bool { path == other.path && operation == other.operation && entityID == other.entityID && entityName == other.entityName }
}
public enum RequestStatus: String { case awaitingReview = "Awaiting verification", pending = "Pending", approved = "Approved", denied = "Denied locally", expired = "Expired locally", offline = "Offline / unavailable", changed = "Request changed — verify again" }
public struct ApprovalRequest: Identifiable {
    public var id: String { accessor }
    public let accessor: String
    public let deadline: Date
    public var metadata: Metadata?
    public var context: RequestContext?
    public var status: RequestStatus = .awaitingReview
    public init(accessor: String, now: Date = Date(), lifetime: TimeInterval = 300) throws {
        self.accessor = try Handoff.validate(accessor); deadline = now.addingTimeInterval(min(300, max(0, lifetime)))
    }
    public var terminal: Bool { [.approved, .denied, .expired].contains(status) }
    public var credentialPathForDisplay: String? { metadata?.path ?? context?.credentialPath }
    public var credentialPathMismatch: Bool {
        guard let claimed = context?.credentialPath, let server = metadata?.path else { return false }
        return claimed != server
    }
    public mutating func tick(now: Date = Date()) { if !terminal && now >= deadline { status = .expired } }
    public mutating func reviewed(_ server: Metadata, now: Date = Date()) throws {
        tick(now: now); guard !terminal else { throw ApprovalError.expired }
        metadata = try server.validate()
        guard !credentialPathMismatch else { status = .changed; throw ApprovalError.changed }
        status = server.approved ? .approved : .pending
    }
    public func checkApproval(_ fresh: Metadata, now: Date = Date()) throws {
        guard now < deadline, !terminal else { throw ApprovalError.expired }
        guard status == .pending, !credentialPathMismatch, let original = metadata, original.sameRequest(as: try fresh.validate()), !fresh.approved else { throw ApprovalError.changed }
    }
    public mutating func deny() { if !terminal { status = .denied } }
}

public extension Array where Element == ApprovalRequest {
    /// Replayed accessors cannot replace context, reset expiry or revive decisions.
    mutating func receive(_ packet: RequestPacket, now: Date = Date()) throws -> Bool {
        try packet.validate(mode: packet.mode)
        if let existing = first(where: { $0.id == packet.accessor }) {
            return !existing.terminal && now < existing.deadline && existing.context == packet.context
        }
        guard count < 50 else { return false }
        var request = try ApprovalRequest(accessor: packet.accessor, now: now)
        request.context = packet.context
        append(request)
        return true
    }
}
