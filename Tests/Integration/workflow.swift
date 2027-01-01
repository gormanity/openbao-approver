import Foundation
import Combine

// These types exist only in the standalone test executable. No runtime override.
enum PrivateError: Error { case signing, keychain, transport }
@MainActor enum Receipts {
    static var cancelled = Set<String>()
    static func denied(_ id: String) throws -> Bool { cancelled.contains(id) }
    static func deny(_ id: String) throws { cancelled.insert(id) }
}
@MainActor enum PrivateCredential {
    enum Enrollment { case enrolled, missing }
    static func enrollment(namespace: String?) -> Enrollment { .enrolled }
    static func reader(namespace: String?) throws -> String? { "reader" }
    static var onRead: (() -> Void)?
    static var reasons: [String] = []
    static var failure: PrivateError?
    static func read(reason: String, namespace: String? = nil) throws -> String {
        precondition(namespace == nil)
        onRead?()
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
        let (queue, first) = try fixture()
        queue.deny(first)
        queue.deferAuthentication = true
        var counts = [Int]()
        let subscription = queue.pendingCounts.sink { counts.append($0) }
        var shown = [String]()
        queue.presentRequest = {
            let id = queue.selected!
            precondition(!queue.inspecting.contains(id) && queue.requests.first { $0.id == id }?.status == .pending)
            shown.append(id)
        }
        func deliver() -> String {
            let key = UUID().uuidString.lowercased()
            precondition(queue.receive([URL(string: "openbao-approver://request?accessor=" + key)!]))
            return key
        }
        let second = deliver()
        let third = deliver()
        queue.tick()
        precondition(shown.isEmpty && queue.inspecting.count == 2)
        precondition(counts == [0] && queue.pendingCount == 0, "An unverified request flashed in the menu bar")
        func settle() async throws {
            let end = Date(timeIntervalSinceNow: 5)
            while !queue.inspecting.isEmpty && Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
            precondition(queue.inspecting.isEmpty)
        }
        try await settle()
        precondition(shown == [second] && queue.selected == second)
        precondition(counts == [0, 1, 2] && queue.pendingCount == 2)
        var fourth = ""
        PrivateCredential.onRead = { fourth = deliver() }
        await queue.act(second, approve: true)
        PrivateCredential.onRead = nil
        precondition(shown == [second, third] && queue.selected == third)
        try await settle()
        precondition(queue.selected == third)
        queue.popupClosed()
        try await Task.sleep(nanoseconds: 30_000_000)
        precondition(shown == [second, third, fourth] && queue.selected == fourth)
        queue.tick()
        precondition(shown.count == 3)
        precondition(queue.position(fourth) == "Request 3 of 3")
        queue.presentRequest = nil
        queue.deny(fourth)
        queue.deny(third)
        try Data("tls".utf8).write(to: scenario)
        var fallback = false
        queue.presentRequest = {
            fallback = queue.message.contains("TLS") && queue.inspecting.isEmpty
        }
        let failed = deliver()
        precondition(!fallback && queue.pendingCount == 0 && counts.last == 0)
        let beforeFallback = counts
        try await settle()
        precondition(fallback && queue.selected == failed && queue.position(failed) == nil)
        precondition(counts == beforeFallback + [1] && queue.pendingCount == 1)
        queue.deny(failed)
        let packet = try RequestPacket(accessor: UUID().uuidString.lowercased(), nonce: UUID().uuidString.lowercased(),
            mode: "live", context: queue.requests[0].context!)
        let beforePacket = counts
        precondition(queue.receive(packet) && counts == beforePacket)
        queue.deny(packet.accessor)
        try await settle()
        precondition(counts == beforePacket && queue.pendingCount == 0)
        subscription.cancel()
        print("PASS menu count waits for verification or manual fallback and skips denied arrivals")
        queue.presentRequest = nil
        print("PASS verification before presentation, arrival during approval, queued dismissal and no duplicate wake-ups")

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

        let (popup, p) = try fixture()
        var presentations = 0
        popup.presentRequest = { presentations += 1 }
        PrivateCredential.onRead = { precondition(popup.reviewingID == p) }
        PrivateCredential.failure = .keychain
        await popup.reviewFromPopup(p)
        precondition(presentations == 0 && popup.reviewingID == nil)
        PrivateCredential.failure = nil
        PrivateCredential.onRead = {
            let next = URL(string: "openbao-approver://request?accessor=" + UUID().uuidString.lowercased())!
            precondition(popup.receive([next]) && popup.selected == p)
        }
        await popup.reviewFromPopup(p)
        precondition(presentations == 1 && popup.pendingCount == 2 && popup.reviewingID == nil && popup.selected == p)
        PrivateCredential.onRead = nil
        try check(popup, .pending, reads: 2, api: review)
        print("PASS popup stays on the reviewed request and returns to normal dismissal")

        for outcome in ["approve", "cancel", "auth-cancel", "mismatch", "changed", "denied", "switched"] {
            let (single, key) = try fixture(path: "kv/data/approval/operator/" + (outcome == "mismatch" ? "other" : "test"))
            precondition(!single.canReviewLocally(single.requests[0]))
            single.deferAuthentication = true
            precondition(single.canReviewLocally(single.requests[0]))
            try check(single, .awaitingReview, reads: 0, api: [])
            var confirmations = 0
            single.presentRequest = {
                guard let prompt = single.confirmation else { return }
                let metadata = prompt.metadata
                let cutoff = prompt.cutoff
                confirmations += 1
                precondition(metadata.entityName == "fixture" && metadata.path == "kv/data/approval/operator/test")
                precondition(cutoff > Date() && cutoff.timeIntervalSinceNow <= 30)
                if outcome == "changed" { try! Data("different".utf8).write(to: scenario) }
                if outcome == "denied" { Receipts.cancelled.insert(key) }
                if outcome == "switched" { single.selected = nil }
                single.finishConfirmation(prompt.id, approve: outcome != "cancel")
            }
            if outcome == "auth-cancel" { PrivateCredential.failure = .keychain }
            await single.act(key, approve: true)
            single.presentRequest = nil
            precondition(confirmations == (["auth-cancel", "mismatch"].contains(outcome) ? 0 : 1))
            switch outcome {
            case "approve": try check(single, .approved, reads: 1, api: review + approval)
            case "auth-cancel": try check(single, .awaitingReview, reads: 1, api: [])
            case "mismatch": try check(single, .changed, reads: 1, api: review)
            case "changed": try check(single, .changed, reads: 1, api: review + review)
            case "denied": try check(single, .denied, reads: 1, api: review)
            default: try check(single, .pending, reads: 1, api: review)
            }
        }
        print("PASS single authentication, verified confirmation, cancellation, changed identity, denial and selection")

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
