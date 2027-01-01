import Foundation
import Security
import LocalAuthentication

// Only compiled into the disposable fixture. The production read function
// builds its own LAContext and query. Intercept the Security.framework call.
enum Fixture {
    static let root = Bundle.main.bundleURL.deletingLastPathComponent()
    static let scenario = CommandLine.arguments[1]
    static let namespace = CommandLine.arguments[2]
    static var contexts = [LAContext]()
    static let logins = try! JSONDecoder().decode([String].self, from: FileHandle.standardInput.readDataToEndOfFile())
    static var inspections = 0
    static func lookupReader(_ raw: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>) -> OSStatus {
        let query = raw as! [String: Any]
        precondition((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
        precondition(query[kSecAttrAccount as String] as? String == "metadata-reader/" + (namespace.isEmpty ? "root" : namespace))
        inspections += 1
        result.pointee = Data(logins[1].utf8) as CFData
        return errSecSuccess
    }
    static func lookup(_ raw: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>) -> OSStatus {
        let query = raw as! [String: Any]
        guard let context = query[kSecUseAuthenticationContext as String] as? LAContext,
              context.touchIDAuthenticationAllowableReuseDuration == 0,
              query[kSecReturnData as String] as? Bool == true,
              query[kSecUseDataProtectionKeychain as String] as? Bool == true,
              !contexts.contains(where: { $0 === context }) else { fatalError("Invalid credential query") }
        let account = namespace.isEmpty ? "approver" : "approver/" + namespace
        precondition(query[kSecAttrAccount as String] as? String == account)
        contexts.append(context)
        let reason = scenario.hasPrefix("auto-") ? "Approve" : scenario.hasPrefix("single-") ? "Verify this" : contexts.count == 1 ? "Start approval" : "Approve"
        precondition(context.localizedReason.hasPrefix(reason))
        switch (scenario, contexts.count) {
        case ("auto-cancel", 1), ("cancel-review", 1), ("cancel-approve", 2): return errSecUserCanceled
        case ("locked", 1): return errSecInteractionNotAllowed
        case ("wrong-group", 1): return errSecMissingEntitlement
        default:
            let data = Data(logins[0].utf8)
            precondition(!data.isEmpty)
            result.pointee = data as CFData
            return errSecSuccess
        }
    }
}

@main @MainActor struct Acceptance {
    static func main() async throws {
        let store = Store(demo: false, requestNotification: {})
        store.timer?.invalidate()
        store.deferAuthentication = Fixture.scenario.hasPrefix("auto-")
        store.restoreHistory(from: Fixture.root)
        precondition(store.historyWarning == nil && store.pendingCount == 0)
        store.requestInbox = RequestInbox(directory: Fixture.root.appendingPathComponent("live-requests"), mode: "live")
        let end = Date(timeIntervalSinceNow: 12)
        while store.requests.isEmpty && Date() < end {
            store.tick()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard let request = store.requests.first else {
            fatalError("Missing acknowledged request")
        }
        let id = request.id
        let mount = Fixture.namespace.isEmpty ? "kv" : Fixture.namespace + "/secrets"
        let scenario = Fixture.scenario
        if scenario.hasPrefix("auto-") {
            while store.inspecting.contains(id) && Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
            precondition(Fixture.inspections == 1 && Fixture.contexts.isEmpty)
            precondition(store.requests[0].status == .pending && store.requests[0].metadata?.path == mount + "/data/approval/operator/test")
            precondition(store.confirmation == nil && !store.busy)
            await store.act(id, approve: true)
            precondition(Fixture.contexts.count == 1 && store.confirmation == nil)
            precondition(store.requests[0].status == (scenario == "auto-approve" ? .approved : .pending))
        } else if scenario == "deny" {
            store.deny(id)
            precondition(store.requests[0].status == .denied && Fixture.contexts.isEmpty)
        } else if scenario == "expiry" {
            store.requests[0] = try ApprovalRequest(accessor: id, lifetime: 0)
            store.tick()
            await store.act(id, approve: false)
            precondition(store.requests[0].status == .expired && Fixture.contexts.isEmpty)
        } else if scenario.hasPrefix("single-") {
            store.deferAuthentication = true
            var confirmations = 0
            store.presentRequest = {
                guard let prompt = store.confirmation else { return }
                let metadata = prompt.metadata
                confirmations += 1
                precondition(metadata.path == mount + "/data/approval/operator/test" && !metadata.approved)
                store.finishConfirmation(prompt.id, approve: scenario == "single-approve")
            }
            await store.act(id, approve: true)
            store.presentRequest = nil
            precondition(confirmations == 1 && Fixture.contexts.count == 1)
            precondition(store.requests[0].status == (scenario == "single-approve" ? .approved : .pending))
        } else {
            await store.act(id, approve: false)
            if ["cancel-review", "locked", "wrong-group"].contains(scenario) {
                precondition(store.requests[0].status == .awaitingReview && Fixture.contexts.count == 1)
            } else {
                precondition(store.requests[0].status == .pending && Fixture.contexts.count == 1)
                precondition(store.requests[0].metadata?.path == mount + "/data/approval/operator/test")
                await store.act(id, approve: true)
                precondition(Fixture.contexts.count == 2)
                precondition(store.requests[0].status == (scenario == "approve" ? .approved : .pending))
            }
        }
        precondition(!store.busy)
        let restarted = Store(demo: false, requestNotification: {})
        restarted.timer?.invalidate()
        restarted.restoreHistory(from: Fixture.root)
        precondition(store.historyWarning == nil && restarted.historyWarning == nil)
        precondition(restarted.pendingCount == 0 && restarted.requests.isEmpty && restarted.hasHistory)
        let matches = restarted.archived.filter { $0.id == id }
        precondition(matches.count == 1 && !matches[0].legacyReceipt)
        let expected: HistoryEntry.Outcome = ["auto-approve": .approved, "approve": .approved, "single-approve": .approved, "deny": .denied, "expiry": .expired][scenario] ?? .interrupted
        precondition(matches[0].outcome == expected)
        restarted.showHistory()
        precondition(restarted.selected == id)
        let replay = URL(string: "openbao-approver://request?accessor=" + id)!
        precondition(!restarted.receive([replay]))
        await restarted.act(id, approve: true)
        precondition(restarted.requests.isEmpty)
        let demo = Store(demo: true, requestNotification: {})
        demo.timer?.invalidate()
        demo.restoreHistory(from: Fixture.root)
        precondition(!demo.hasHistory)
        if scenario == "approve" {
            // Exercise retention and clearing only on disposable data.
            let archive = RequestHistory(base: Fixture.root)
            let stale = try ApprovalRequest(accessor: UUID().uuidString)
            try archive.save(HistoryEntry(stale, recorded: Date(timeIntervalSinceNow: -86400 * 31)))
            let active = try ApprovalRequest(accessor: UUID().uuidString)
            restarted.requests.append(active)
            try archive.save(HistoryEntry(active))
            restarted.setRetention(30)
            let pruned = try archive.load()
            precondition(!pruned.entries.contains { $0.id == stale.id })
            precondition(pruned.entries.contains { $0.id == id })
            restarted.clearHistory()
            let remaining = try archive.load()
            precondition(remaining.entries.map(\.id) == [active.id])
            precondition(restarted.pendingCount == 1 && !restarted.hasHistory)
            let afterClear = Store(demo: false, requestNotification: {})
            afterClear.timer?.invalidate()
            afterClear.restoreHistory(from: Fixture.root)
            precondition(!afterClear.receive([replay]))
        }
        print("complete")
    }
}
