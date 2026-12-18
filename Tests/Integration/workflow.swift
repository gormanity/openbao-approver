import Foundation

// These types exist only in the standalone test executable. No runtime override.
enum PrivateError: Error { case signing, keychain, transport }
@MainActor enum Receipts {
    static var cancelled = Set<String>()
    static func denied(_ id: String) throws -> Bool { cancelled.contains(id) }
    static func deny(_ id: String) throws { cancelled.insert(id) }
}
@MainActor enum PrivateCredential {
    static var reasons: [String] = []
    static var failure: PrivateError?
    static func read(reason: String, namespace: String? = nil) throws -> String {
        precondition(namespace == nil)
        reasons.append(reason)
        if let failure { throw failure }
        return "fixture"
    }
}

@main @MainActor struct Workflow {
    static let root = Bundle.main.resourceURL!
    static let calls = root.appendingPathComponent("calls")
    static let scenario = root.appendingPathComponent("scenario")
    static let review = ["login", "review", "revoke"]
    static let approval = ["login", "review", "authorize", "revoke"]

    static func fixture(path: String = "kv/data/approval/operator/test") throws -> (Store, String) {
        try Data().write(to: calls)
        try Data("fixture".utf8).write(to: scenario)
        PrivateCredential.reasons = []
        PrivateCredential.failure = nil
        let store = Store(demo: false, requestNotification: {})
        store.timer?.invalidate()
        let id = UUID().uuidString.lowercased()
        let context = try RequestContext(reason: "Synthetic check", field: "value", command: "fixture",
                                         directory: "/tmp", credentialPath: path)
        let packet = try RequestPacket(accessor: id, nonce: UUID().uuidString.lowercased(), mode: "live", context: context)
        precondition(store.receive(packet))
        precondition(store.requests.first?.status == .awaitingReview)
        return (store, id)
    }

    static func check(_ store: Store, _ status: RequestStatus, reads: Int, api: [String],
                      line: UInt = #line) throws {
        let trace = try String(contentsOf: calls, encoding: .utf8).components(separatedBy: "\n").filter { !$0.isEmpty }
        precondition(!store.busy && store.requests.first?.status == status, "Unexpected state", line: line)
        precondition(PrivateCredential.reasons.count == reads, "Unexpected credential read count", line: line)
        precondition(trace == api, "Unexpected API sequence", line: line)
    }

    static func main() async throws {
        let (store, id) = try fixture()
        await store.act(id, approve: true)
        try check(store, .awaitingReview, reads: 0, api: [])
        PrivateCredential.failure = .keychain
        await store.act(id, approve: false)
        try check(store, .awaitingReview, reads: 1, api: [])
        PrivateCredential.failure = nil
        await store.act(id, approve: false)
        try check(store, .pending, reads: 2, api: review)
        PrivateCredential.failure = .keychain
        await store.act(id, approve: true)
        try check(store, .pending, reads: 3, api: review)
        PrivateCredential.failure = nil
        await store.act(id, approve: true)
        try check(store, .approved, reads: 4, api: review + approval)
        precondition(PrivateCredential.reasons.map { $0.components(separatedBy: " ")[0] } == ["Start", "Start", "Approve", "Approve"])
        await store.act(id, approve: true)
        try check(store, .approved, reads: 4, api: review + approval)
        print("PASS review and approval cancellation, explicit retry, separate reads, recheck, revocation and replay")

        let (denied, d) = try fixture()
        denied.deny(d)
        await denied.act(d, approve: false)
        try check(denied, .denied, reads: 0, api: [])
        precondition(Receipts.cancelled.contains(d))
        let (expired, e) = try fixture()
        expired.requests[0] = try ApprovalRequest(accessor: e, lifetime: 0)
        await expired.act(e, approve: false)
        try check(expired, .expired, reads: 0, api: [])
        let (unsigned, u) = try fixture()
        PrivateCredential.failure = .signing
        await unsigned.act(u, approve: false)
        try check(unsigned, .awaitingReview, reads: 1, api: [])
        print("PASS denial, expiry and rejected signing")

        let (mismatch, m) = try fixture(path: "kv/data/approval/operator/other")
        await mismatch.act(m, approve: false)
        await mismatch.act(m, approve: true)
        try check(mismatch, .changed, reads: 1, api: review)
        let (changed, c) = try fixture()
        await changed.act(c, approve: false)
        try Data("different".utf8).write(to: scenario)
        await changed.act(c, approve: true)
        try check(changed, .changed, reads: 2, api: review + review)
        let (offline, o) = try fixture()
        try Data("tls".utf8).write(to: scenario)
        await offline.act(o, approve: false)
        await offline.act(o, approve: true)
        try check(offline, .offline, reads: 1, api: review)
        precondition(offline.message.contains("TLS"))
        print("PASS preview mismatch, changed server identity and TLS failure")
    }
}
