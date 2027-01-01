import Foundation

/// Only generated project reviewer logins. Root has no representation here.
public struct ReviewerImport {
    public let namespace: String
    public let password: String

    public init?(_ data: Data) {
        guard data.count <= 512,
              let fields = try? JSONDecoder().decode([String:String].self, from: data),
              fields.count == 3, fields["username"] == "approver",
              let name = fields["namespace"], ProjectScope.valid(name),
              let value = fields["password"],
              value.range(of: #"\A[A-Za-z0-9_-]{48}\z"#, options: .regularExpression) != nil else { return nil }
        namespace = name
        password = value
    }
}
