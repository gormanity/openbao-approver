import SwiftUI
import AppKit
import Combine
import ApproverCore

// The system labels track both the background and Increase Contrast.
extension RequestStatus {
    var symbol: String {
        switch self {
        case .approved: return "checkmark.circle"
        case .denied: return "xmark.circle"
        case .expired: return "clock.badge.xmark"
        case .changed: return "exclamationmark.triangle"
        case .offline: return "wifi.slash"
        case .awaitingReview: return "questionmark.circle"
        case .pending: return "clock"
        }
    }
}

extension Color {
    static let verification = Color(nsColor: NSColor(name: nil) { appearance in
        switch appearance.bestMatch(from: [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .aqua, .darkAqua]) {
        case .accessibilityHighContrastAqua: return .black
        case .accessibilityHighContrastDarkAqua: return .white
        case .darkAqua: return NSColor(srgbRed: 0.35, green: 0.86, blue: 0.83, alpha: 1)
        default: return NSColor(srgbRed: 0.0, green: 0.37, blue: 0.37, alpha: 1)
        }
    })
}

extension ApprovalRequest {
    var verificationButtonTitle: String {
        switch status {
        case .offline, .changed: return "Retry verification…"
        case .pending: return "Verify again…"
        default: return "Start approval…"
        }
    }
}

private struct BubbleContentSize: PreferenceKey {
    static let defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

/// Top-pinned content with one explicit sizing owner. Prepare before showing;
/// expansion updates the hosted content and popover size in the same turn.
@MainActor final class BubbleContentController: NSViewController {
    let store: Store
    var onSizeChange: ((NSSize) -> Void)?
    private(set) var contentSize = NSSize(width: 360, height: 140)
    private(set) var detailsExpanded = false
    private(set) var displayedRequestID: String?
    private let hosting = NSHostingView(rootView: AnyView(EmptyView()))
    private var layoutGeneration = UUID()
    private var selectionSubscription: AnyCancellable?

    init(store: Store) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
        selectionSubscription = store.$selected.dropFirst().removeDuplicates().sink { [weak self] _ in
            // @Published emits before storage changes. Observe the committed selection.
            DispatchQueue.main.async { self?.refreshSelection() }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: contentSize))
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }
    @discardableResult func prepareForPresentation() -> NSSize {
        _ = view
        displayedRequestID = store.selected
        detailsExpanded = false
        renderContent()
        return contentSize
    }
    func setExpanded(_ expanded: Bool) {
        guard detailsExpanded != expanded else { return }
        detailsExpanded = expanded
        renderContent()
    }
    private func refreshSelection() {
        guard displayedRequestID != store.selected else { return }
        prepareForPresentation()
    }
    private func renderContent() {
        let generation = UUID()
        layoutGeneration = generation
        hosting.rootView = AnyView(ApprovalBubble(store: store, detailsExpanded: detailsExpanded,
            onExpansionChange: { [weak self] in self?.setExpanded($0) },
            onSizeChange: { [weak self] size in
                guard let self, self.layoutGeneration == generation else { return }
                self.applySize(size)
            }))
        view.layoutSubtreeIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        applySize(hosting.fittingSize)
    }
    private func applySize(_ size: CGSize) {
        guard size.height.isFinite, size.height > 0 else { return }
        let next = NSSize(width: 360, height: ceil(size.height))
        guard next != contentSize else { return }
        contentSize = next
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            view.setFrameSize(next)
            onSizeChange?(next)
        }
    }
}

/// The primary interaction: a small native popover anchored to the status icon.
/// Verified metadata and requester-supplied display context stay distinct.
struct ApprovalBubble: View {
    @ObservedObject var store: Store
    var detailsExpanded = false
    var onExpansionChange: ((Bool) -> Void)?
    var onSizeChange: ((CGSize) -> Void)?
    private var request: ApprovalRequest? { store.requests.first { $0.id == store.selected } }

    private var waitingRequests: [ApprovalRequest] { store.requests.filter { !$0.terminal } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill").foregroundStyle(Color.verification).accessibilityHidden(true)
                Text("OpenBao Approver").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if let request, !request.terminal {
                    HStack(spacing: 4) {
                        Text("Local")
                        Text(request.deadline, style: .timer).monospacedDigit()
                    }.font(.caption).foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Local time remaining")
                        .accessibilityValue(Text(request.deadline, style: .timer))
                        .help("Local approval window; OpenBao may expire this request sooner.")
                }
                if store.demo { Text("DEMO").font(.caption2.bold()).foregroundStyle(.secondary) }
                Button { store.openSettings?() } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings").accessibilityIdentifier("popup.settings")
                .help("Settings…")
            }
            if let request {
                CredentialReferenceView(request: request, compact: true)
                if let context = request.context {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Reason from requester").font(.caption).foregroundStyle(.secondary)
                        Text(context.reason).font(.callout).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if ![.awaitingReview, .pending].contains(request.status) && !request.credentialPathMismatch {
                    Label(request.status.rawValue, systemImage: request.status.symbol).font(.caption.bold())
                }
                importantMessage
                HStack(spacing: 8) {
                    if request.metadata == nil || request.status == .changed || request.status == .offline {
                        Button(request.verificationButtonTitle) { Task { await store.act(request.id, approve: false) } }
                            .buttonStyle(.borderedProminent)
                            .accessibilityHint("Verifies the request with OpenBao. Approval requires another action.")
                            .disabled(store.busy || request.terminal)
                    } else {
                        Button("Approve…") { Task { await store.act(request.id, approve: true) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(store.busy || request.status != .pending)
                    }
                    Button("Deny") { store.deny(request.id) }.accessibilityHint("Stops the local requester.").disabled(store.busy || request.terminal)
                    Spacer(minLength: 0)
                }
                DisclosureGroup("More details", isExpanded: Binding(
                    get: { detailsExpanded }, set: { onExpansionChange?($0) })) {
                    VStack(alignment: .leading, spacing: 8) {
                        ScrollView {
                            expandedDetails(request).padding(.top, 8).padding(.trailing, 8)
                        }.frame(height: 250)
                        Button("Open full window") { store.openDetails?() }
                    }
                }.font(.caption)
            } else {
                Text("No requests waiting").font(.title3)
                if store.hasHistory {
                    HStack {
                        Spacer()
                        Button("Request history") { store.showHistory() }
                    }
                }
            }
            if let warning = store.historyWarning {
                Text(warning).font(.caption).foregroundStyle(.primary).fontWeight(.semibold)
            }
            if request == nil { importantMessage }
            if let request, !request.terminal && waitingRequests.count > 1 {
                Divider()
                Picker("Waiting requests", selection: $store.selected) {
                    ForEach(waitingRequests) { item in
                        Text("\(item.metadata?.entityName ?? "Unverified agent") · \(item.status.rawValue)")
                            .tag(Optional(item.id))
                    }
                }.labelsHidden().accessibilityLabel("Waiting requests")
            }
            if store.busy { ProgressView().controlSize(.small) }
        }.padding(16).frame(width: 360).fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { geometry in
                Color.clear.preference(key: BubbleContentSize.self, value: geometry.size)
            })
            .onPreferenceChange(BubbleContentSize.self) { onSizeChange?($0) }
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
    }

    @ViewBuilder private var importantMessage: some View {
        if !store.message.isEmpty && !store.messageIsInformational {
            Text(store.message).font(.caption).foregroundStyle(.primary).fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func expandedDetails(_ request: ApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let path = request.credentialPathForDisplay {
                detailField(request.metadata == nil ? "Credential path · unverified" : "Credential path · server verified", path)
            }
            if request.credentialPathMismatch, let path = request.context?.credentialPath {
                detailField("Different path supplied by requester", path)
            }
            if let metadata = request.metadata {
                detailField("Requesting identity · server verified", metadata.entityName)
                detailField("Entity ID", metadata.entityID)
                detailField("Operation · server verified", metadata.operation)
            } else {
                Text("Start approval to verify the requester, path and operation with OpenBao. You’ll confirm access separately.")
            }
            if let context = request.context {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Full reason · supplied by requester").fontWeight(.medium)
                    Text(context.reason).font(.callout).foregroundStyle(.primary).textSelection(.enabled)
                }
                detailField("Command · supplied by requester", context.command)
                detailField("Working directory · supplied by requester", context.directory)
                Text("OpenBao approves the credential path; it does not enforce the requested field, command or working directory.")
            }
            detailField("Nonsecret accessor", request.accessor)
            Text("The local timer is a safety cutoff, not the server expiry or credential lifetime. Each approval requires a separate action.")
            Text("Deny stops the cooperating local requester. The server request remains unapproved until expiry.")
            if !store.message.isEmpty && store.messageIsInformational {
                detailField("Last result", store.message)
            }
        }.font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func detailField(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).fontWeight(.medium)
            Text(value).textSelection(.enabled).foregroundStyle(.primary)
        }
    }


}

struct CredentialReferenceView: View {
    let request: ApprovalRequest
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !compact { Text("Credential").font(.headline) }
            if let path = request.credentialPathForDisplay {
                Text(compact && path.hasPrefix("kv/data/") ? String(path.dropFirst(8)) : path)
                    .font(.system(size: compact ? 15 : 13, weight: compact ? .semibold : .regular, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .firstTextBaseline) {
                    if compact, let context = request.context {
                        Text("Field: \(context.field)").foregroundStyle(.secondary)
                    }
                    if compact { Spacer(minLength: 8) }
                    Label(request.metadata == nil ? "Path unverified" : "Path verified", systemImage: request.metadata == nil ? "questionmark.circle" : "checkmark.shield")
                        .foregroundStyle(request.metadata == nil ? Color.primary : .verification)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(request.metadata == nil ? "Start approval to verify this path with OpenBao." : "Path and requesting identity verified with OpenBao.")
                }.font(.caption)
            } else {
                Text("Start approval to see which credential was requested.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !compact, let context = request.context {
                Text("Field: \(context.field) · provided by requester").font(.caption).foregroundStyle(.secondary)
            }
            if compact {
                Text(request.metadata.map { "\($0.entityName) · \($0.operation)" } ?? "Requester not yet verified")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if request.credentialPathMismatch {
                Text(compact ? "Credential differs from the request. Approval is blocked." : "The requester named a different credential: \(request.context?.credentialPath ?? ""). Approval is blocked.")
                    .font(.caption).foregroundStyle(.primary).fontWeight(.semibold).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RequestContextView: View {
    let context: RequestContext
    var compact = true
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(context.reason).font(.callout).lineLimit(compact ? 2 : nil).fixedSize(horizontal: false, vertical: true)
            Text(context.command).font(.caption.monospaced()).textSelection(.enabled)
                .lineLimit(compact ? 2 : nil)
                .fixedSize(horizontal: false, vertical: true)
            Text("In \(context.directory)").font(.caption).textSelection(.enabled)
                .lineLimit(compact ? 1 : nil)
                .fixedSize(horizontal: false, vertical: true)
            Text("Requester-supplied context · OpenBao does not restrict use to this command.")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045)).cornerRadius(8)
    }
}
