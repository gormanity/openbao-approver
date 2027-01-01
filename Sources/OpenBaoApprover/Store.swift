import AppKit
import Combine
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
    @Published var settingsSelection = 0
    @Published var selected: String? {
        didSet { if oldValue != selected { cancelConfirmation() } }
    }
    @Published var message = "" { didSet { messageIsInformational = false } }
    @Published var messageIsInformational = false
    @Published var busy = false
    static let deferAuthenticationKey = "deferAuthenticationUntilApproval"
    @Published var deferAuthentication = false
    struct Confirmation {
        let id = UUID()
        let requestID: String
        let metadata: Metadata
        let cutoff: Date
    }
    @Published private(set) var confirmation: Confirmation?
    private var decision: CheckedContinuation<Bool, Never>?

    func waitForConfirmation(_ prompt: Confirmation) async -> Bool {
        guard decision == nil, selected == prompt.requestID, prompt.cutoff > Date() else { return false }
        return await withCheckedContinuation { continuation in
            decision = continuation
            confirmation = prompt
            let id = prompt.id
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, prompt.cutoff.timeIntervalSinceNow)) { [weak self] in
                self?.finishConfirmation(id, approve: false)
            }
            presentRequest?()
        }
    }
    func finishConfirmation(_ id: UUID, approve: Bool) {
        guard let prompt = confirmation, prompt.id == id, let continuation = decision else { return }
        decision = nil
        confirmation = nil
        continuation.resume(returning: approve && selected == prompt.requestID && Date() < prompt.cutoff)
    }
    func cancelConfirmation() {
        if let confirmation { finishConfirmation(confirmation.id, approve: false) }
    }

    private(set) var reviewingID: String?
    @Published private(set) var inspecting = Set<String>()
    private var inspectionQueue: [String] = []
    private var inspectingNow = false

    private func enqueueInspection(_ request: ApprovalRequest) {
        guard !demo, deferAuthentication, request.status == .awaitingReview,
              inspecting.insert(request.id).inserted else { return }
        inspectionQueue.append(request.id)
        Task { await inspectNext() }
    }

    private func inspectNext() async {
        guard !inspectingNow, !busy else { return }
        inspectingNow = true
        defer { inspectingNow = false }
        while !busy, !inspectionQueue.isEmpty {
            let id = inspectionQueue.removeFirst()
            defer {
                inspecting.remove(id)
                presentIfReady()
                if requests.contains(where: { $0.id == id && !$0.terminal }) { notify() }
            }
            guard deferAuthentication, let request = requests.first(where: { $0.id == id }),
                  request.status == .awaitingReview, request.deadline > Date() else { continue }
            do {
                let scope = ProjectScope.namespace(for: request.context?.credentialPath)
                guard let password = try PrivateCredential.reader(namespace: scope) else { continue }
                guard try !Receipts.denied(id) else { deny(id); continue }
                let reply = try await LiveTransport.perform(action: "inspect", request: request, password: password)
                // A denial, expiry or preference change while the worker ran wins.
                guard deferAuthentication, let index = requests.firstIndex(where: { $0.id == id }),
                      requests[index].status == .awaitingReview else { continue }
                defer { record(requests[index]) }
                if try Receipts.denied(id) { requests[index].deny(); continue }
                guard reply.ok, let metadata = reply.metadata, reply.warning == nil else {
                    if reply.error == "expired" { requests[index].status = .expired }
                    else { inspectionErrors[id] = Self.errorText(reply.warning ?? reply.error) }
                    continue
                }
                try requests[index].reviewed(metadata)
            } catch ApprovalError.changed {
                inspectionErrors[id] = "The requested credential does not match OpenBao. Approval is blocked."
            } catch {
                inspectionErrors[id] = "Automatic verification unavailable. Authenticate to verify manually."
            }
        }
    }
    func canReviewLocally(_ request: ApprovalRequest) -> Bool {
        !demo && deferAuthentication && !inspecting.contains(request.id) && request.status == .awaitingReview && request.metadata == nil
    }
    let demo: Bool
    var presentRequest: (() -> Void)?
    var openDetails: (() -> Void)?
    var openSettings: (() -> Void)?
    var timer: Timer?
    var demoInbox: DemoInbox?
    var requestInbox: RequestInbox?
    var demoDeliveries: [String: RequestPacket] = [:]
    private var deferringPresentation = false
    private var presentationQueue: [String] = []
    private var inspectionErrors: [String: String] = [:]
    private var popupActive = false
    @Published private var batch: [String] = []
    func position(_ id: String) -> String? {
        // Match the picker's readiness gate, retaining completed requests for stable numbering.
        let visible = batch.filter { !inspecting.contains($0) }
        guard visible.count > 1, let index = visible.firstIndex(of: id) else { return nil }
        return "Request \(index + 1) of \(visible.count)"
    }
    private let requestNotification: @MainActor () -> Void
    init(demo: Bool, seedFixtures: Bool = false,
         requestNotification: @escaping @MainActor () -> Void = Store.postRequestNotification) {
        self.demo = demo
        self.requestNotification = requestNotification
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        if demo && seedFixtures { seed() }
    }
    private static func readyRequests(_ requests: [ApprovalRequest], inspecting: Set<String>) -> [ApprovalRequest] {
        requests.filter { !$0.terminal && !inspecting.contains($0.id) }
    }
    var waitingRequests: [ApprovalRequest] { Self.readyRequests(requests, inspecting: inspecting) }
    var pendingCount: Int { waitingRequests.count }
    var pendingCounts: AnyPublisher<Int, Never> {
        $requests.combineLatest($inspecting)
            .map { requests, inspecting in Self.readyRequests(requests, inspecting: inspecting).count }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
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
        let next = waitingRequests.waitingSelection(preferred: selected)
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
    private func acceptRequest(_ request: ApprovalRequest) {
        // Mark inspection before publishing the new request. Otherwise synchronous
        // subscribers briefly count it before the picker can display it.
        enqueueInspection(request)
        requests.append(request)
        record(request)
        guard !request.terminal else { return }
        // In-flight requests still belong to the same numbered batch.
        if requests.filter({ !$0.terminal }).count == 1 { batch.removeAll() }
        batch.append(request.id)
        presentationQueue.append(request.id)
        presentIfReady()
        if !inspecting.contains(request.id) { notify() }
    }

    func popupOpened() {
        popupActive = true
        presentationQueue.removeAll { $0 == selected }
    }

    func popupClosed() {
        popupActive = false
        // AppKit must finish tearing down the previous popover before showing another.
        DispatchQueue.main.async { [weak self] in self?.presentIfReady() }
    }

    private func presentIfReady() {
        guard !deferringPresentation, !busy, !presentationQueue.isEmpty else { return }
        let now = Date()
        let waiting = Set(requests.filter { !$0.terminal && $0.deadline > now }.map(\.id))
        presentationQueue.removeAll { !waiting.contains($0) }
        if popupActive, let selected, waiting.contains(selected) { return }
        guard let next = presentationQueue.first, !inspecting.contains(next) else { return }
        selected = next
        message = inspectionErrors.removeValue(forKey: next) ?? ""
        resetFilters()
        popupOpened()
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
            var staged = requests
            guard try staged.receive(packet), var request = staged.last else { return false }
            if demo {
                try request.reviewed(mockMetadata(packet.accessor))
                demoDeliveries[packet.accessor] = packet
            } else if try Receipts.denied(packet.accessor) {
                request.deny()
            }
            acceptRequest(request)
            return !request.terminal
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
                if requests.contains(where: { $0.id == handoff.accessor }) {
                    accepted = true
                    continue
                }
                guard requests.count < 50 else { message = "Request list full. Restart after reviewing requests."; continue }
                var request = try ApprovalRequest(accessor: handoff.accessor)
                if demo { try request.reviewed(mockMetadata(handoff.accessor)) }
                if try !demo && Receipts.denied(handoff.accessor) { request.deny() }
                acceptRequest(request)
                accepted = true
            } catch { message = "Rejected invalid handoff. Only a request accessor is accepted." }
        }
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
        defer { presentIfReady() }
        record(requests[index])
        do {
            if !demo { try Receipts.deny(id) }
            message = demo ? "Synthetic denial recorded. No live requester or OpenBao connection." : "Denied locally. The integrated requester stops; OpenBao remains unapproved until expiry."
            messageIsInformational = true
        } catch { message = "Denied locally. Cancellation delivery failed; the requester may keep waiting until server expiry." }
    }
    func reviewFromPopup(_ id: String) async {
        guard !busy, selected == id else { return }
        await act(id, approve: false)
        // AppKit can force-close the popover during the system prompt.
        guard selected == id, requests.contains(where: { $0.id == id && $0.status == .pending }) else { return }
        presentRequest?()
    }
    func act(_ id: String, approve: Bool) async {
        guard !busy, !inspecting.contains(id) else { return }
        tick()
        guard let index = requests.firstIndex(where: { $0.id == id }), !requests[index].terminal else { return }
        let request = requests[index]
        let combined = approve && canReviewLocally(request)
        guard !approve || request.status == .pending || combined else { return }
        if !approve || combined { reviewingID = id }
        busy = true; message = ""
        defer {
            busy = false
            record(requests[index])
            reviewingID = nil
            presentIfReady()
            if !inspectionQueue.isEmpty { Task { await inspectNext() } }
        }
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
                if let namespace, PrivateCredential.enrollment(namespace: namespace) == .missing {
                    message = "No reviewer for " + namespace + " on this Mac. Import a reviewer or open Settings."
                    return
                }
                let reason: String
                if combined { reason = "Verify this OpenBao request for your confirmation" }
                else if approve { reason = "Approve the verified OpenBao request" }
                else { reason = "Start approval by verifying the request with OpenBao" }
                let password = try PrivateCredential.read(reason: reason + " (" + (namespace ?? "root") + ")", namespace: namespace)
                guard Date() < request.deadline else { throw ApprovalError.expired }
                if try Receipts.denied(id) { requests[index].deny(); message = "Request was cancelled locally. No approval was sent."; return }
                if combined {
                    // One Keychain read, scoped to this action. Never authorize on
                    // the strength of requester-supplied details or authentication alone.
                    guard try await send(index, approve: false, password: password),
                          requests[index].status == .pending, let verified = requests[index].metadata,
                          selected == id else { return }
                    let cutoff = min(request.deadline, Date().addingTimeInterval(30))
                    let prompt = Confirmation(requestID: id, metadata: verified, cutoff: cutoff)
                    guard await waitForConfirmation(prompt),
                          selected == id, Date() < cutoff else {
                        message = "Approval cancelled or timed out. No approval was sent."
                        return
                    }
                    try requests[index].checkApproval(verified)
                    if try Receipts.denied(id) { requests[index].deny(); return }
                }
                _ = try await send(index, approve: approve, password: password)
            }
        } catch ApprovalError.expired { requests[index].status = .expired; message = "Local deadline passed. No approval was sent." }
        catch ApprovalError.changed { requests[index].status = .changed; message = "The requested credential does not match OpenBao. Approval is blocked; deny this request." }
        catch PrivateError.signing { message = "Live credentials require trusted signing and Keychain entitlements. See README." }
        catch PrivateError.keychain { message = "Keychain unavailable or authentication cancelled. Check enrollment in Settings." }
        catch { requests[index].status = .offline; message = "Request unavailable. No automatic retry or approval." }
    }
    private func send(_ index: Int, approve: Bool, password: String) async throws -> Bool {
        let request = requests[index]
        let reply = try await LiveTransport.perform(action: approve ? "approve" : "review", request: request, password: password)
        guard reply.ok, let metadata = reply.metadata else {
            if reply.error == "changed" { requests[index].status = .changed; message = "The request changed. Verify it again before approving."; return false }
            if reply.error == "expired" { requests[index].status = .expired; return false }
            message = Self.errorText(reply.error); requests[index].status = .offline; return false
        }
        if metadata.approved {
            requests[index].metadata = try metadata.validate(); requests[index].status = .approved
        } else { try requests[index].reviewed(metadata) }
        message = reply.warning == "revocation" ? "Warning: temporary approver token could not be revoked. Contact the owner." : (metadata.approved ? "Server approved." : "Server metadata verified. Approval requires a separate action.")
        messageIsInformational = reply.warning != "revocation"
        return reply.warning == nil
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
