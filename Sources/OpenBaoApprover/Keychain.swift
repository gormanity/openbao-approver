import ApproverCore
import Foundation
import Security
import LocalAuthentication

enum PrivateCredential {
    static let service = Bundle.main.bundleIdentifier ?? "org.example.OpenBaoApprover"
    static var group: String? {
        var code: SecCode?; var staticCode: SecStaticCode?; var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any], let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let groups = entitlements["keychain-access-groups"] as? [String],
              groups.contains(team + "." + service) else { return nil }
        return team + "." + service
    }
    static func base(namespace: String? = nil) throws -> [String: Any] {
        if let namespace, !ProjectScope.valid(namespace) { throw PrivateError.keychain }
        guard let group else { throw PrivateError.signing }
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: namespace.map { "approver/" + $0 } ?? "approver", kSecAttrAccessGroup as String: group,
                kSecUseDataProtectionKeychain as String: true]
    }
    enum Enrollment: String {
        case enrolled, missing, unavailable

        init(status: OSStatus, control: OSStatus? = nil) {
            switch status {
            case errSecSuccess: self = .enrolled
            case errSecInteractionNotAllowed where control == errSecItemNotFound:
                self = .enrolled
            case errSecItemNotFound: self = .missing
            default: self = .unavailable
            }
        }
    }

    // Ask only whether the exact item matches. Never request password data,
    // present authentication UI, or interpret a locked Keychain as missing.
    static func enrollment(namespace: String? = nil) -> Enrollment {
        guard var query = try? base(namespace: namespace) else { return .unavailable }
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        query[kSecUseAuthenticationContext as String] = context
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        let status = metadataStatus(query)
        if status == errSecInteractionNotAllowed {
            // A user-presence item can require interaction even for metadata.
            // Distinguish this from a Keychain-wide lock using a nonexistent account.
            query[kSecAttrAccount as String] = UUID().uuidString
            let control = metadataStatus(query)
            return Enrollment(status: status, control: control)
        }
        return Enrollment(status: status)
    }

    private static func metadataStatus(_ query: [String: Any]) -> OSStatus {
        SecItemCopyMatching(query as CFDictionary, nil)
    }

    // Separate from the user-presence item, including in the root namespace.
    private static func readerQuery(_ namespace: String?) throws -> [String: Any] {
        var query = try base(namespace: namespace)
        query[kSecAttrAccount as String] = "metadata-reader/" + (namespace ?? "root")
        return query
    }
    static func addReader(_ password: String, namespace: String?) throws {
        guard password.range(of: #"\A[A-Za-z0-9_-]{48}\z"#, options: .regularExpression) != nil else { throw PrivateError.keychain }
        var query = try readerQuery(namespace)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecValueData as String] = Data(password.utf8)
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw PrivateError.keychain }
    }
    static func reader(namespace: String?) throws -> String? {
        var query = try readerQuery(namespace)
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var data: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &data)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = data as? Data,
              let password = String(data: bytes, encoding: .utf8), password.utf8.count == 48 else { throw PrivateError.keychain }
        return password
    }

    static func enroll(_ password: String, namespace: String? = nil) throws {
        guard !password.isEmpty, password.utf8.count <= 4096 else { throw PrivateError.keychain }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, &error) else { throw PrivateError.keychain }
        var query = try base(namespace: namespace)
        query[kSecAttrAccessControl as String] = access
        query[kSecValueData as String] = Data(password.utf8)
        // Refuse replacement. Owner must remove the old entry explicitly first.
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw PrivateError.keychain }
    }
    static func read(reason: String, namespace: String? = nil) throws -> String {
        var query = try base(namespace: namespace)
        let context = LAContext()
        context.localizedReason = reason
        context.touchIDAuthenticationAllowableReuseDuration = 0
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        defer { context.invalidate() }
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let password = String(data: data, encoding: .utf8) else { throw PrivateError.keychain }
        return password
    }
    static func remove(namespace: String? = nil) throws {
        let status = SecItemDelete(try base(namespace: namespace) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PrivateError.keychain }
    }
}
enum PrivateError: Error { case signing, keychain, transport }
