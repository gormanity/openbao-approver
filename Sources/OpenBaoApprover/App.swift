import SwiftUI
import AppKit
import Combine
import Darwin
import CryptoKit
import ServiceManagement
import UserNotifications
import ApproverCore

@main struct OpenBaoApproverApp {
    static func useDemo(arguments: [String], loginEnabled: Bool) -> Bool {
        if arguments.contains("--demo") || arguments.contains("--demo-fixtures") { return true }
        return !arguments.contains("--live") && !loginEnabled
    }
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--import-metadata-reader"]) {
            var info = stat()
            guard fstat(STDIN_FILENO, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
                  let fields = try? JSONDecoder().decode([String:String].self, from: FileHandle.standardInput.readData(ofLength: 513)),
                  fields.count == 3, fields["username"] == "metadata-reader",
                  let scope = fields["namespace"], scope == "root" || ProjectScope.valid(scope),
                  let password = fields["password"] else { exit(1) }
            let namespace = scope == "root" ? nil : scope
            do {
                if try PrivateCredential.reader(namespace: namespace) == nil {
                    try PrivateCredential.addReader(password, namespace: namespace)
                }
                exit(try PrivateCredential.reader(namespace: namespace) == password ? 0 : 1)
            } catch { exit(1) }
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--import-project-reviewer"]) {
            // Separate from the request inbox. Add only, no reads, replacement or network calls.
            var info = stat()
            guard fstat(STDIN_FILENO, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
                  let item = ReviewerImport(FileHandle.standardInput.readData(ofLength: 513)) else { exit(1) }
            switch PrivateCredential.enrollment(namespace: item.namespace) {
            case .enrolled: exit(2)
            case .unavailable: exit(1)
            case .missing:
                do {
                    try PrivateCredential.enroll(item.password, namespace: item.namespace)
                    exit(PrivateCredential.enrollment(namespace: item.namespace) == .enrolled ? 0 : 1)
                } catch { exit(1) }
            }
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--enrollment-status"]) {
            let state = PrivateCredential.enrollment()
            print(state.rawValue)
            exit(state == .unavailable ? 1 : 0)
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--startup-status"]) {
            let registered = SMAppService.mainApp.status == .enabled
            let observed = UserDefaults.standard.object(forKey: "lastLiveLoginLaunch") as? Date
            print("registered=\(registered) lastLiveLogin=\(observed.map { ISO8601DateFormatter().string(from: $0) } ?? "unobserved")")
            exit(0)
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--history-status"]) {
            do {
                let base = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/OpenBao Approver", isDirectory: true)
                let snapshot = try RequestHistory(base: base).load()
                guard !snapshot.skipped else { exit(1) }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let bytes = try encoder.encode(snapshot.entries.sorted { $0.id < $1.id })
                print(snapshot.entries.count, Data(SHA256.hash(data: bytes)).base64EncodedString())
                exit(0)
            } catch { exit(1) }
        }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        // AppKit owns the lifecycle. No SwiftUI Settings/Window scene is
        // registered, so launch cannot open a placeholder or restore that scene.
        withExtendedLifetime(delegate) { application.run() }
    }
}
private final class SettingsWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, NSViewToolTipOwner {
    var settingsWindow: NSWindow?
    var status: NSStatusItem!
    var window: NSWindow!
    var popover: NSPopover!
    var bubbleController: BubbleContentController!
    private var preparingBubble = false
    private(set) var launchComplete = false
    private var settingsRequestedBeforeLaunch = false
    var activateApplication: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
    var store: Store!
    var queuedURLs: [URL] = []
    private var statusToolTipTag: NSView.ToolTipTag?
    var pendingCountSubscription: AnyCancellable?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let login = event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        installMainMenu()
        let demo = OpenBaoApproverApp.useDemo(arguments: CommandLine.arguments,
            loginEnabled: PrivateCredential.group != nil && SMAppService.mainApp.status == .enabled)
        let seedFixtures = CommandLine.arguments.contains("--demo-fixtures")
        store = Store(demo: demo, seedFixtures: seedFixtures)
        if demo {
            store.demoInbox = DemoInbox(directory: Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("demo-inbox", isDirectory: true))
        }
        do {
            let base = demo ? Bundle.main.bundleURL.deletingLastPathComponent() :
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OpenBao Approver", isDirectory: true)
            let directory = base.appendingPathComponent(demo ? "demo-requests" : "live-requests", isDirectory: true)
            if !demo {
                let fd = try Receipts.directoryFD()
                close(fd)
                store.restoreHistory(from: base)
                store.setRetention(UserDefaults.standard.integer(forKey: "historyRetentionDays"))
            }
            if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw PrivateError.transport }
            store.requestInbox = RequestInbox(directory: directory, mode: demo ? "demo" : "live")
        } catch { store.message = "Request delivery unavailable. Check the app's private inbox permissions." }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: "OpenBao Approver")
        status.button?.target = self; status.button?.action = #selector(statusItemClicked(_:))
        status.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        status.button?.imagePosition = .imageLeading
        status.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        if let button = status.button {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshStatusToolTip),
                name: NSView.frameDidChangeNotification, object: button)
            button.postsFrameChangedNotifications = true
            refreshStatusToolTip()
        }
        pendingCountSubscription = store.pendingCounts
            .sink { [weak self] count in self?.updatePendingIndicator(count) }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = demo ? "OpenBao Approver — Synthetic Demo" : "OpenBao Approver"
        window.isRestorable = false
        window.isReleasedWhenClosed = false; window.minSize = NSSize(width: 700, height: 520)
        let hosting = NSHostingController(rootView: MainView(store: store))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 820, height: 640))
        window.center()
        popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        store.deferAuthentication = !demo && UserDefaults.standard.bool(forKey: Store.deferAuthenticationKey)
        popover.animates = false
        popover.contentSize = NSSize(width: 360, height: 140)
        bubbleController = BubbleContentController(store: store)
        bubbleController.onSizeChange = { [weak self] size in self?.popover.contentSize = size }
        popover.contentViewController = bubbleController
        store.presentRequest = { [weak self] in self?.showBubble(automatic: true) }
        store.openDetails = { [weak self] in self?.showDetails() }
        store.openSettings = { [weak self] in self?.showSettings() }
        launchComplete = true
        if login && !demo && store.requestInbox != nil && SMAppService.mainApp.status == .enabled {
            UserDefaults.standard.set(Date(), forKey: "lastLiveLoginLaunch")
        }
        if demo && seedFixtures { showBubble() }
        if !queuedURLs.isEmpty { store.receive(queuedURLs); queuedURLs.removeAll() }
        if settingsRequestedBeforeLaunch { showSettings() }
    }
    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        store.confirmation != nil || store.reviewingID == nil || store.reviewingID != bubbleController.displayedRequestID
    }
    func popoverWillClose(_ notification: Notification) {
        store.cancelConfirmation()
    }
    func popoverDidClose(_ notification: Notification) {
        store.popupClosed()
    }
    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        guard launchComplete else { return }
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            popover.performClose(nil)
            let menu = makeApplicationMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
        } else {
            toggleBubble()
        }
    }
    func makeApplicationMenu() -> NSMenu {
        let menu = NSMenu(title: "OpenBao Approver")
        let requests = NSMenuItem(title: "Show Requests", action: #selector(showDetails), keyEquivalent: "1")
        requests.target = self
        menu.addItem(requests)
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        settings.keyEquivalentModifierMask = .command
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit OpenBao Approver", action: #selector(quitApplication), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }
    private func installMainMenu() { NSApp.mainMenu = makeMainMenu() }
    func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let applicationItem = NSMenuItem()
        applicationItem.submenu = makeApplicationMenu()
        main.addItem(applicationItem)
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        fileItem.submenu = file
        main.addItem(fileItem)
        // Preserve normal text-field shortcuts, including private password
        // paste, when using an AppKit-owned menu instead of SwiftUI commands.
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Find Requests…", action: #selector(findRequests), keyEquivalent: "f").target = self
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }
    @objc func quitApplication() { NSApp.terminate(nil) }
    @objc func showSettings() {
        guard launchComplete else { settingsRequestedBeforeLaunch = true; return }
        settingsRequestedBeforeLaunch = false
        popover.performClose(nil)
        activateApplication()
        if settingsWindow == nil { settingsWindow = makeSettingsWindow() }
        else { store.settingsSelection += 1 }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
    func makeSettingsWindow() -> NSWindow {
        let panel = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 554),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Settings"
        panel.isRestorable = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let content = NSHostingController(rootView: EnrollmentView(store: store))
        content.sizingOptions = []
        panel.contentViewController = content
        panel.setContentSize(NSSize(width: 510, height: 554))
        panel.center()
        return panel
    }
    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSWindow, closing === settingsWindow {
            closing.contentViewController = nil
            settingsWindow = nil
        }
    }
    func toggleBubble() {
        if popover.isShown { popover.performClose(nil) } else { showBubble() }
    }
    func updatePendingIndicator(_ count: Int) {
        guard let button = status.button else { return }
        button.title = count == 0 ? "" : " \(count)"
        let description = count == 0 ? "OpenBao Approver — no requests waiting" :
            "OpenBao Approver — \(count) \(count == 1 ? "request" : "requests") waiting"
        button.setAccessibilityLabel(description)
        button.setAccessibilityValue(String(count))
    }
    @objc private func refreshStatusToolTip() {
        guard let button = status.button else { return }
        if let statusToolTipTag { button.removeToolTip(statusToolTipTag) }
        statusToolTipTag = button.addToolTip(button.bounds, owner: self, userData: nil)
    }
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData: UnsafeMutableRawPointer?) -> String {
        // AppKit can ask after a missed mouse exit, with the pointer far outside the button.
        guard view.bounds.contains(point) else { return "" }
        return view.accessibilityLabel() ?? ""
    }
    func showBubble(automatic: Bool = false) {
        guard launchComplete, !preparingBubble, let button = status.button else { return }
        preparingBubble = true
        defer { preparingBubble = false }
        if !automatic {
            store.tick()
            store.selectWaitingRequest()
            if store.selected == nil && !store.inspecting.isEmpty { return }
        }
        store.popupOpened()
        if !popover.isShown || bubbleController.displayedRequestID != store.selected {
            popover.contentSize = bubbleController.prepareForPresentation()
        }
        activateApplication()
        if !popover.isShown { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
    }
    @objc func findRequests() {
        showDetails()
        store.searchFocusRequest += 1
    }
    @objc func showDetails() {
        popover.performClose(nil)
        activateApplication()
        window.makeKeyAndOrderFront(nil)
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if let store { store.receive(urls) } else { queuedURLs.append(contentsOf: urls.prefix(50)) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard launchComplete else { return false }
        store.tick()
        // Delivery and inspection completion drive presentation, even on a bridge wake-up.
        return false
    }
}
struct MainView: View {
    @ObservedObject var store: Store
    @FocusState private var searchFocused: Bool
    private var visibleRequests: [ApprovalRequest] {
        store.requests.filter { store.historyFilter.matches($0, search: store.search) }
    }
    private var visibleHistory: [HistoryEntry] {
        store.archived.filter { store.historyFilter.matches($0, search: store.search) }
    }
    var body: some View {
        NavigationSplitView {
            List(selection: $store.selected) {
                ForEach(visibleRequests) { request in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(request.metadata?.entityName ?? "Unverified requester").font(.headline)
                        Label(request.status.rawValue, systemImage: request.status.symbol).font(.caption).foregroundStyle(.primary)
                        Text(String(request.accessor.suffix(12))).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }.foregroundStyle(Color(nsColor: .labelColor)).padding(.vertical, 5).accessibilityElement(children: .combine).tag(request.id)
                }
                if !visibleHistory.isEmpty {
                    Section("Previous sessions") {
                        ForEach(visibleHistory) { entry in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(entry.metadata?.entityName ?? entry.preview ?? "Unknown requester")
                                    .font(.headline).lineLimit(1)
                                Text(entry.outcome.title).font(.caption)
                                Text(entry.recorded.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }.foregroundStyle(Color(nsColor: .labelColor)).padding(.vertical, 5).accessibilityElement(children: .combine).tag(entry.id)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(Color(nsColor: .controlBackgroundColor))
            .accessibilityLabel("Requests")
            .safeAreaInset(edge: .top) {
                TextField("Search requests", text: $store.search)
                    .accessibilityLabel("Search requests")
                    .focused($searchFocused)
                    .onChange(of: store.searchFocusRequest) { _ in searchFocused = true }
                    .onExitCommand { store.search = ""; searchFocused = false }
                    .textFieldStyle(.roundedBorder).padding(8).background(.bar)
            }
            .safeAreaInset(edge: .bottom) {
                Picker("Status", selection: $store.historyFilter) {
                    ForEach(HistoryFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }.padding(10).background(.bar)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 240, max: 360)
        } detail: {
            VStack(spacing: 0) {
                Group {
                    if let request = visibleRequests.first(where: { $0.id == store.selected }) {
                        detail(request).id(request.id).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else if let entry = visibleHistory.first(where: { $0.id == store.selected }) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                Text(entry.outcome.title).font(.title2.bold())
                                Text(entry.legacyReceipt ? "Recovered from a local denial receipt." : "Saved history · Read only")
                                    .foregroundStyle(.secondary)
                                field("Recorded", entry.recorded.formatted(date: .long, time: .standard))
                                if let metadata = entry.metadata {
                                    field("Credential path", metadata.path)
                                    field("Requesting identity", metadata.entityName)
                                    field("Entity ID", metadata.entityID)
                                    field("Operation", metadata.operation)
                                } else if let preview = entry.preview {
                                    field("Requester-supplied path · unverified", preview)
                                }
                                field("Nonsecret accessor", entry.id)
                            }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "checkmark.shield").font(.system(size: 42)).foregroundStyle(.secondary)
                            if !visibleRequests.isEmpty || !visibleHistory.isEmpty {
                                Text("Select a request").font(.title3)
                            } else if !store.search.isEmpty || store.historyFilter != .all {
                                Text("No matching requests").font(.title3)
                                Button("Reset filters") { store.resetFilters() }
                            } else {
                                Text("No requests to review").font(.title3)
                                Text("New requests will appear here.").foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                if !store.message.isEmpty || store.busy || store.historyWarning != nil {
                    Divider()
                    HStack {
                        Text(store.historyWarning ?? store.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if store.busy { ProgressView("Working").controlSize(.small) }
                    }.padding(12)
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .navigationTitle(store.demo ? "OpenBao Approver — Demo" : "OpenBao Approver")
            .navigationSubtitle(store.pendingCount == 0 ? "No requests waiting" : "\(store.pendingCount) pending")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { store.openSettings?() } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                    .accessibilityIdentifier("requests.settings")
                    .help("Settings (⌘,)")
                }
            }
        }
    }
    func detail(_ request: ApprovalRequest) -> some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            Label(request.status.rawValue, systemImage: request.status.symbol).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            CredentialReferenceView(request: request)
            if let metadata = request.metadata {
                field("Requesting identity · server verified", metadata.entityName)
                field("Entity ID", metadata.entityID)
                field("Operation", metadata.operation)
            } else if store.inspecting.contains(request.id) {
                Text("Checking the requester, path and operation with OpenBao.").foregroundStyle(.secondary)
            } else if !request.terminal {
                Text(store.canReviewLocally(request) ? "Authenticate to verify the request, then approve in the menu bar popup." : "Unlock Keychain to retrieve the identity, path, and operation directly from OpenBao.").foregroundStyle(.secondary)
            }
            if let context = request.context { RequestContextView(context: context, compact: false) }
            field("Nonsecret accessor", request.accessor)
            if !request.terminal {
                Text("Local safety cutoff: \(request.deadline, style: .relative) remaining").font(.caption.monospacedDigit())
                Text("OpenBao checks the request again before approval. The timer shows the local cutoff.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if request.status == .pending {
                        Button("Verify again…") { Task { await store.act(request.id, approve: false) } }
                    }
                    Spacer(minLength: 4)
                    Button("Deny locally") { store.deny(request.id) }
                    if store.inspecting.contains(request.id) {
                        ProgressView("Verifying with OpenBao…").controlSize(.small)
                    } else if request.status == .pending || store.canReviewLocally(request) {
                        Button(store.canReviewLocally(request) ? "Authenticate…" : "Approve…") { Task { await store.act(request.id, approve: true) } }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button(request.verificationButtonTitle) { Task { await store.act(request.id, approve: false) } }
                            .buttonStyle(.borderedProminent)
                            .accessibilityHint("Verifies the request with OpenBao. Approval requires another action.")
                    }
                }.disabled(store.busy)
                Text("Deny stops the local requester. The server request stays unapproved until it expires.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(22) }
    }
    func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(label.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary); Text(value).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).id(value).fixedSize(horizontal: false, vertical: true) }
    }
}
struct EnrollmentView: View {
    @ObservedObject var store: Store
    static func alertsEnabled(_ status: UNAuthorizationStatus, muted: Bool) -> Bool {
        !muted && [.authorized, .provisional].contains(status)
    }

    @State private var loginStatus: SMAppService.Status = .notRegistered
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
    @AppStorage(Store.muteKey) private var muted = false
    @State private var requestingPermission = false
    @State private var preferenceError = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var result = ""
    @State private var project = ""
    private func selectRequestScope() {
        guard !store.demo else { return }
        let selected = store.requests.first { $0.id == store.selected }
        project = ProjectScope.namespace(for: selected?.context?.credentialPath) ?? ""
        password = ""; confirmation = ""; result = ""; confirmingRemoval = false
        enrollment = PrivateCredential.enrollment(namespace: selectedNamespace)
    }
    private var selectedNamespace: String? { project.isEmpty ? nil : project }
    @State private var enrollment: PrivateCredential.Enrollment = .unavailable
    @State private var confirmingRemoval = false
    @State private var confirmingClear = false
    @State private var proposedRetention: Int?
    private func applyRetention(_ days: Int) {
        UserDefaults.standard.set(days, forKey: "historyRetentionDays")
        store.setRetention(days)
    }
    var body: some View {
        Form {
            Section {
                Toggle("Launch at Login", isOn: Binding(get: {
                    loginStatus == .enabled || loginStatus == .requiresApproval
                }, set: setLogin))
                .disabled(store.demo || PrivateCredential.group == nil)
                if loginStatus == .requiresApproval {
                    Button("Allow in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
                Toggle("Notify me of new requests", isOn: Binding(get: {
                    Self.alertsEnabled(notificationStatus, muted: muted)
                }, set: setNotifications))
                .disabled(store.demo || requestingPermission || notificationStatus == .denied)
                if notificationStatus == .denied {
                    Text("Allow notifications for OpenBao Approver in System Settings → Notifications.")
                }
                if !preferenceError.isEmpty { Text(preferenceError).font(.callout) }
            } header: { Text("General") } footer: {
                Text("Notifications hide request details. The menu bar count and popup remain available when alerts are off.")
            }
            Section {
                Toggle("Require authentication to review requests", isOn: Binding(
                    get: { !store.deferAuthentication },
                    set: { required in
                        store.deferAuthentication = !required
                        UserDefaults.standard.set(!required, forKey: Store.deferAuthenticationKey)
                    }))
                    .disabled(store.demo || store.busy)
            } header: { Text("Authentication") } footer: {
                Text("When off, an enrolled metadata reader verifies requests automatically. You authenticate only to approve. Without a reader, authenticate first and confirm the verified details.")
            }
            Section("Request history") {
                Picker("Keep history", selection: Binding(get: { store.retentionDays }, set: { days in
                    if days == 0 { applyRetention(days) } else { proposedRetention = days }
                })) {
                    Text("Forever").tag(0)
                    ForEach([7, 30, 90, 365], id: \.self) { days in Text("\(days) days").tag(days) }
                }
                .disabled(store.demo || store.busy)
                .confirmationDialog("Remove older history?", isPresented: Binding(
                    get: { proposedRetention != nil }, set: { if !$0 { proposedRetention = nil } }
                ), titleVisibility: .visible, presenting: proposedRetention) { days in
                    Button("Keep \(days) days", role: .destructive) { applyRetention(days) }
                    Button("Cancel", role: .cancel) {}
                } message: { days in
                    Text("Records older than \(days) days will be permanently removed now and on future checks.")
                }
                Button("Clear history…", role: .destructive) { confirmingClear = true }
                    .disabled(store.demo || store.busy || !store.hasHistory)
                    .confirmationDialog("Clear all saved and completed requests?", isPresented: $confirmingClear, titleVisibility: .visible) {
                        Button("Clear history", role: .destructive) { store.clearHistory() }
                        Button("Cancel", role: .cancel) {}
                    } message: { Text("This cannot be undone. Waiting requests, denial receipts and enrollment are preserved.") }
                if let warning = store.historyWarning { Text(warning) }
            }
            Section("Private enrollment") {
                if store.demo {
                    Text("Preferences and enrollment are disabled in demo mode.")
                } else {
                    TextField("Project namespace (blank for root)", text: $project)
                        .onChange(of: project) { _ in
                            password = ""; confirmation = ""; result = ""; confirmingRemoval = false
                            enrollment = PrivateCredential.enrollment(namespace: selectedNamespace)
                        }
                    Text("Namespace · " + (selectedNamespace ?? "root")).font(.headline)
                    if !project.isEmpty && !ProjectScope.valid(project) {
                        Text("Use a lowercase project name with letters, digits and hyphens.")
                    } else {
                        switch enrollment {
                        case .enrolled:
                            Label("Enrolled on this Mac", systemImage: "checkmark.shield.fill")
                                .foregroundStyle(Color.verification)
                            Text("Your approver password is stored in Keychain. macOS asks you to authenticate when it’s needed.").font(.callout)
                            Button("Remove enrollment…", role: .destructive) { confirmingRemoval = true }
                                .confirmationDialog("Remove enrollment from this Mac?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                                    Button("Remove enrollment", role: .destructive) {
                                        do { try PrivateCredential.remove(namespace: selectedNamespace); result = "Enrollment removed." }
                                        catch { result = "Keychain removal failed." }
                                        enrollment = PrivateCredential.enrollment(namespace: selectedNamespace)
                                    }
                                    Button("Cancel", role: .cancel) {}
                                } message: {
                                    Text("You’ll need the approver password to enroll again.")
                                }
                        case .missing:
                            Text("No enrollment for this namespace. Import a reviewer on this Mac or enter the reviewer password below.").font(.callout)
                            SecureField("OpenBao approver password", text: $password)
                            SecureField("Repeat password", text: $confirmation)
                            Button("Store in Keychain") {
                                defer { password = ""; confirmation = "" }
                                do { try PrivateCredential.enroll(password, namespace: selectedNamespace); result = "Protected entry stored." }
                                catch { result = "Keychain refused enrollment. Existing entries are never overwritten." }
                                enrollment = PrivateCredential.enrollment(namespace: selectedNamespace)
                            }.disabled(password.isEmpty || password != confirmation)
                        case .unavailable:
                            Text("Unable to check enrollment. Unlock this Mac and try again.").fontWeight(.semibold)
                            Button("Check again") { enrollment = PrivateCredential.enrollment(namespace: selectedNamespace) }
                        }
                    }
                }
                if !result.isEmpty { Text(result).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onChange(of: store.settingsSelection) { _ in selectRequestScope() }
        .onAppear {
            guard !store.demo else { return }
            selectRequestScope()
            refreshPreferences()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !store.demo { refreshPreferences() }
        }
    }

    private func refreshPreferences() {
        loginStatus = SMAppService.mainApp.status
        Task { notificationStatus = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
    }

    private func setLogin(_ enabled: Bool) {
        guard !store.demo, PrivateCredential.group != nil else { return }
        preferenceError = ""
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { preferenceError = "Couldn’t change Launch at Login. Check Login Items in System Settings." }
        loginStatus = SMAppService.mainApp.status
    }

    private func setNotifications(_ enabled: Bool) {
        guard !store.demo else { return }
        preferenceError = ""
        if !enabled { muted = true; return }
        if notificationStatus != .notDetermined { muted = false; return }
        requestingPermission = true
        Task {
            defer { requestingPermission = false }
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                muted = !granted
            } catch { preferenceError = "Couldn’t request notification access. Check System Settings." }
            refreshPreferences()
        }
    }
}
