import Foundation
import LocalAuthentication
import Security

// An unrelated executable asks only about a unique, nonexistent fixture item.
// No value, real service name, enrolled account or user interaction is requested.
@main struct KeychainProbe {
    static func main() throws {
        guard PrivateCredential.group == nil else { fatalError("Probe unexpectedly entitled") }
        do {
            _ = try PrivateCredential.base()
            fatalError("Unsigned caller passed the signing guard")
        } catch PrivateError.signing {}
        typealias State = PrivateCredential.Enrollment
        precondition(PrivateCredential.enrollment() == .unavailable)
        precondition(State(status: errSecSuccess) == .enrolled)
        precondition(State(status: errSecItemNotFound) == .missing)
        precondition(State(status: errSecInteractionNotAllowed, control: errSecItemNotFound) == .enrolled)
        precondition(State(status: errSecInteractionNotAllowed, control: errSecInteractionNotAllowed) == .unavailable)
        precondition(State(status: errSecMissingEntitlement) == .unavailable)
        precondition(State(status: errSecUserCanceled) == .unavailable)
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "acceptance." + UUID().uuidString,
            kSecAttrAccount as String: "fixture",
            kSecAttrAccessGroup as String: CommandLine.arguments[1],
            kSecUseDataProtectionKeychain as String: true,
            kSecUseAuthenticationContext as String: context
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        guard status == errSecMissingEntitlement else {
            fatalError("Expected access-group rejection, got OSStatus \(status)")
        }
        print("PASS unrelated caller rejected by app signing guard and macOS access group enforcement")
    }
}
