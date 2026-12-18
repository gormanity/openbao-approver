import AppKit
import SwiftUI
import LocalAuthentication
import UserNotifications
import ApproverCore

@MainActor final class Store: ObservableObject {
    @Published var requests: [ApprovalRequest] = []
    @Published private(set) var archived: [HistoryEntry] = []
    @Published private(set) var historyWarning: String?
    private var history: RequestHistory?
    @Published var historyFilter = HistoryFilter.all
    @Published var searchFocusRequest = 0
    @Published var search = ""
    @Published private(set) var retentionDays = 0
    private var nextRetentionCheck = Date.distantFuture
    private var archivedIDs = Set<String>()
    @Published var selected: String?
    @Published var message = "" { didSet { messageIsInformational = false } }
    @Published var messageIsInformational = false
    @Published var busy = false
    let demo: Bool
    var presentRequest: (() -> Void)?
    var openDetails: (() -> Void)?
    var openSettings: (() -> Void)?
    var timer: Timer?
    var demoInbox: DemoInbox?
    var requestInbox: RequestInbox?
    var demoDeliveries: [String: RequestPacket] = [:]
    private var deferringPresentation = false
    private var presentationPending = false
    private let requestNotification: @MainActor () -> Void
    init(demo: Bool, seedFixtures: Bool = false,
         requestNotification: @escaping @MainActor () -> Void = Store.postRequestNotification) {
        self.demo = demo
        self.requestNotification = requestNotification
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        if demo && seedFixtures { seed() }
    }
    var pendingCount: Int { requests.filter { !$0.terminal }.count }
    func restoreHistory(from directory: URL) {
        guard !demo else { return }
        let archive = RequestHistory(base: directory)
        do {
            let previous = try archive.load()
            archived = previous.entries
            archivedIDs = Set(archived.map(\.id))
            history = archive
            if previous.skipped { historyWarning = "Some history records could not be read." }
        } catch {
            historyWarning = "Request history is unavailable. Check folder permissions."
        }
    }
    func setRetention(_ days: Int) {
        guard !demo, [0, 7, 30, 90, 365].contains(days) else { return }
        retentionDays = days
        nextRetentionCheck = days == 0 ? .distantFuture : .distantPast
        pruneIfNeeded()
    }

    private func pruneIfNeeded() {
        guard !busy, retentionDays > 0, Date() >= nextRetentionCheck else { return }
        nextRetentionCheck = Date().addingTimeInterval(3600)
        if let cutoff = Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date()) {
            clearHistory(before: cutoff)
        }
    }

    func clearHistory(before cutoff: Date = .distantFuture) {
        guard !busy, let history else { return }
        do {
            let active = Set(requests.filter { !$0.terminal }.map(\.id))
            let saved = try history.load()
            var removed = Set<String>()
            defer {
                archivedIDs.formUnion(removed)
                archived.removeAll { removed.contains($0.id) }
                requests.removeAll { $0.terminal && removed.contains($0.id) }
                if let selected, removed.contains(selected) { self.selected = nil }
            }
            for entry in saved.entries where entry.recorded < cutoff && !active.contains(entry.id) {
                try history.forget(entry.id)
                removed.insert(entry.id)
            }
            if saved.skipped { historyWarning = "Unreadable history records were left in place." }
        } catch { historyWarning = "Some history could not be removed." }
    }

    func resetFilters() {
        if historyFilter != .all { historyFilter = .all }
        if !search.isEmpty { search = "" }
    }

    private func record(_ request: ApprovalRequest) {
        guard let history else { return }
        do { try history.save(HistoryEntry(request)) }
        catch { historyWarning = "Couldn’t save request history. Check disk space and folder permissions." }
    }
    var hasHistory: Bool { !archived.isEmpty || requests.contains(where: { $0.terminal }) }
    func showHistory() {
        guard let latest = requests.last(where: { $0.terminal })?.id ?? archived.first?.id else { return }
        resetFilters()
        openDetails?()
        selected = latest
    }
    func selectWaitingRequest() {
        let next = requests.waitingSelection(preferred: selected)
        if next != selected { selected = next; message = "" }
    }
    func tick() {
        guard !deferringPresentation else { return }
        pruneIfNeeded()
        deferringPresentation = true
        defer {
            deferringPresentation = false
            presentIfReady()
        }
        for i in requests.indices where !requests[i].terminal {
            requests[i].tick()
            if requests[i].terminal { record(requests[i]) }
        }
        if let requestInbox {
            do { try requestInbox.drain { receive($0) } }
            catch { message = "Request inbox unavailable. Check its owner-only permissions." }
        }
        if demo, let demoInbox {
            do { try demoInbox.drain { receive([$0]) } }
            catch { message = "Demo inbox unavailable. Check its owner-only permissions." }
        }
        flushDemoDecisions()
    }
    private func requestPresentation() {
        presentationPending = true
        presentIfReady()
    }
    private func presentIfReady() {
        guard !deferringPresentation, presentationPending else { return }
        presentationPending = false
        presentRequest?()
    }
    func seed() {
        for (index, status) in [RequestStatus.pending, .awaitingReview, .offline, .expired, .approved, .denied].enumerated() {
            let key = String(format: "00000000-0000-4000-8000-%012d", index + 1)
            var request = try! ApprovalRequest(accessor: key, lifetime: index == 3 ? 0 : 300)
            if status != .awaitingReview {
                request.metadata = mockMetadata(key); request.status = status
            }
            requests.append(request)
        }
        selected = requests.first?.id
    }
    func mockMetadata(_ key: String, approved: Bool = false) -> Metadata {
        try! Metadata(path: "kv/data/approval/operator/example-service", operation: "read", entityID: "c8b6e404-de4b-50a4-2917-715ff8beec8e", entityName: "Codex (demo)", approved: approved)
    }
    func receive(_ packet: RequestPacket) -> Bool {
        do {
            try packet.validate(mode: demo ? "demo" : "live")
            // One sender per accessor. A new delivery cannot replace displayed context.
            guard !archivedIDs.contains(packet.accessor), try history?.wasRemoved(packet.accessor) != true, !requests.contains(where: { $0.id == packet.accessor }) else { return false }
            guard try requests.receive(packet) else { return false }
            guard let index = requests.firstIndex(where: { $0.id == packet.accessor }) else { return false }
            if demo && requests[index].metadata == nil { try requests[index].reviewed(mockMetadata(packet.accessor)) }
            if !demo {
                if try Receipts.denied(packet.accessor) { requests[index].deny(); return false }
            }
            record(requests[index])
            if demo { demoDeliveries[packet.accessor] = packet }
            resetFilters()
            selected = packet.accessor; message = ""; requestPresentation(); notify()
            return true
        } catch { return false }
    }
    func flushDemoDecisions() {
        guard demo, let requestInbox else { return }
        for request in requests where request.terminal {
            guard let packet = demoDeliveries[request.id] else { continue }
            do {
                try requestInbox.publishDemoDecision(packet, status: request.status)
                demoDeliveries.removeValue(forKey: request.id)
            } catch { message = "Synthetic decision delivery failed. No child should start." }
        }
    }
    @discardableResult func receive(_ urls: [URL]) -> Bool {
        var accepted = false
        for url in urls {
            do {
                let handoff = try Handoff(url: url)
                guard !archivedIDs.contains(handoff.accessor), try history?.wasRemoved(handoff.accessor) != true else { continue }
                if let existing = requests.first(where: { $0.id == handoff.accessor }) { selected = existing.id; accepted = true; continue }
                guard requests.count < 50 else { message = "Request list full. Restart after reviewing requests."; continue }
                var request = try ApprovalRequest(accessor: handoff.accessor)
                if demo { try request.reviewed(mockMetadata(handoff.accessor)) }
                if try !demo && Receipts.denied(handoff.accessor) { request.deny() }
                requests.append(request); record(request); resetFilters(); selected = request.id; accepted = true
                message = ""
                notify()
            } catch { message = "Rejected invalid handoff. Only a request accessor is accepted." }
        }
        if accepted { requestPresentation() }
        return accepted
    }
    static let muteKey = "muteRequestNotifications"
    func notify() { requestNotification() }
    static func postRequestNotification() {
        guard !UserDefaults.standard.bool(forKey: muteKey) else { return }
        let content = UNMutableNotificationContent()
        content.title = "OpenBao approval request"; content.body = "Review the request in OpenBao Approver."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
    func deny(_ id: String) {
        guard !busy, let index = requests.firstIndex(where: { $0.id == id }), !requests[index].terminal else { return }
        requests[index].deny()
        record(requests[index])
        do {
            if !demo { try Receipts.deny(id) }
            message = demo ? "Synthetic denial recorded. No live requester or OpenBao connection." : "Denied locally. The integrated requester stops; OpenBao remains unapproved until expiry."
            messageIsInformational = true
        } catch { message = "Denied locally. Cancellation delivery failed; the requester may keep waiting until server expiry." }
    }
    func act(_ id: String, approve: Bool) async {
        guard !busy, let index = requests.firstIndex(where: { $0.id == id }) else { return }
        tick(); guard !requests[index].terminal else { return }
        let request = requests[index]
        guard !approve || request.status == .pending else { return }
        busy = true; message = ""; defer { busy = false; record(requests[index]) }
        do {
            if demo {
                if approve {
                    let context = LAContext(); context.touchIDAuthenticationAllowableReuseDuration = 0
                    defer { context.invalidate() }
                    guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Approve this synthetic OpenBao request") else { return }
                    try request.checkApproval(mockMetadata(id))
                }
                guard Date() < request.deadline else { throw ApprovalError.expired }
                if request.status == .offline { throw ApprovalError.unavailable }
                let metadata = mockMetadata(id, approved: approve)
                try requests[index].reviewed(metadata)
                message = approve ? "Synthetic request approved. No OpenBao connection was made." : "Synthetic server metadata reviewed."
                messageIsInformational = true
            } else {
                guard try !approve || !Receipts.denied(id) else { throw ApprovalError.expired }
                // A fresh context on every operation; no password or token is cached.
                let namespace = ProjectScope.namespace(for: request.context?.credentialPath)
                let reason = approve ? "Approve the verified OpenBao request" : "Start approval by verifying the request with OpenBao"
                let password = try PrivateCredential.read(reason: reason + " (" + (namespace ?? "root") + ")", namespace: namespace)
                guard Date() < request.deadline else { throw ApprovalError.expired }
                if try Receipts.denied(id) { requests[index].deny(); message = "Request was cancelled locally. No approval was sent."; return }
                let reply = try await LiveTransport.perform(action: approve ? "approve" : "review", request: request, password: password)
                guard reply.ok, let metadata = reply.metadata else {
                    if reply.error == "changed" { requests[index].status = .changed; message = "The request changed. Verify it again before approving."; return }
                    if reply.error == "expired" { requests[index].status = .expired; return }
                    message = Self.errorText(reply.error); requests[index].status = .offline; return
                }
                if metadata.approved {
                    requests[index].metadata = try metadata.validate(); requests[index].status = .approved
                } else { try requests[index].reviewed(metadata) }
                message = reply.warning == "revocation" ? "Warning: temporary approver token could not be revoked. Contact the owner." : (metadata.approved ? "Server approved." : "Server metadata verified. Approval requires a separate action.")
                messageIsInformational = reply.warning != "revocation"
            }
        } catch ApprovalError.expired { requests[index].status = .expired; message = "Local deadline passed. No approval was sent." }
        catch ApprovalError.changed { requests[index].status = .changed; message = "The requested credential does not match OpenBao. Approval is blocked; deny this request." }
        catch PrivateError.signing { message = "Live credentials require trusted signing and Keychain entitlements. See README." }
        catch PrivateError.keychain { message = "Keychain unavailable or authentication cancelled. Check enrollment in Settings." }
        catch { requests[index].status = .offline; message = "Request unavailable. No automatic retry or approval." }
    }
    static func errorText(_ code: String?) -> String {
        switch code {
        case "tls": return "TLS verification failed. Approval is blocked."
        case "permission": return "Approver login or permissions rejected."
        case "metadata": return "Unsupported server metadata. Approval is blocked."
        case "uncertain": return "Approval result uncertain. Review server status before any further action."
        case "revocation": return "Temporary token revocation failed. Contact the owner."
        default: return "OpenBao offline or request unavailable. Retry verification when connected."
        }
    }
}
