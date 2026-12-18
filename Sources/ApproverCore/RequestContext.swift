import Foundation

/// Only a validated project slug can select a separate Keychain account.
/// The full path is checked again against the server response before approval.
public enum ProjectScope {
    public static func valid(_ name: String) -> Bool {
        !["root", "sys", "audit", "auth", "cubbyhole", "identity", "kv", "secrets"].contains(name)
            && name.range(of: #"\A[a-z][a-z0-9-]{0,62}\z"#, options: .regularExpression) != nil
    }

    public static func namespace(for path: String?) -> String? {
        guard let path, !path.hasPrefix("kv/data/approval/"),
              let name = path.split(separator: "/").first.map(String.init), valid(name),
              path.range(of: #"\A[a-z][a-z0-9-]{0,62}/secrets/data/approval/[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-][A-Za-z0-9_.-]*)+\z"#,
                         options: .regularExpression) != nil
        else { return nil }
        return name
    }

    static func accepts(_ path: String) -> Bool {
        path.hasPrefix("kv/data/approval/") || namespace(for: path) != nil
    }
}

/// Requester-supplied display context. Only the validated namespace selects routing.
public struct RequestContext: Codable, Equatable {
    public let reason: String
    public let field: String
    public let command: String
    public let directory: String
    public let credentialPath: String?

    public init(reason: String, field: String, command: String, directory: String, credentialPath: String? = nil) throws {
        self.reason = reason; self.field = field; self.command = command; self.directory = directory
        self.credentialPath = credentialPath
        try validate()
    }

    public func validate() throws {
        for (text, limit) in [(reason, 240), (field, 64), (command, 512), (directory, 512)] {
            guard !text.isEmpty, text.utf8.count <= limit,
                  text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) &&
                      ![0x2028, 0x2029, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                        0x2066, 0x2067, 0x2068, 0x2069].contains($0.value) }) else {
                throw ApprovalError.invalidHandoff
            }
        }
        guard directory.hasPrefix("/") else { throw ApprovalError.invalidHandoff }
        if let path = credentialPath {
            guard ProjectScope.accepts(path), path.utf8.count <= 256,
                  !path.split(separator: "/").contains(".."),
                  path.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value < 127 }) else {
                throw ApprovalError.invalidHandoff
            }
        }
    }
}

public struct RequestPacket: Codable {
    public let version: Int
    public let accessor: String
    public let nonce: String
    public let mode: String
    public let context: RequestContext

    public init(accessor: String, nonce: String, mode: String, context: RequestContext) throws {
        version = 1; self.accessor = try Handoff.validate(accessor)
        self.nonce = try Handoff.validateUUID(nonce); self.mode = mode; self.context = context
        try validate(mode: mode)
    }

    public func validate(mode expected: String) throws {
        guard version == 1, ["demo", "live"].contains(mode), mode == expected,
              try Handoff.validate(accessor) == accessor,
              try Handoff.validateUUID(nonce) == nonce else { throw ApprovalError.invalidHandoff }
        try context.validate()
    }
}
