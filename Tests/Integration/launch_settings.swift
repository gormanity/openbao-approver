import AppKit
import SwiftUI
import Combine

private final class RecordingWindow: NSWindow {
    var presentationCount = 0
    override func makeKeyAndOrderFront(_ sender: Any?) { presentationCount += 1 }
}
private final class RecordingPopover: NSPopover {
    var presentationCount = 0
    override func show(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge) {
        presentationCount += 1
    }
}

@main struct LaunchSettingsChecks {
    static func trace(_ value: String) { FileHandle.standardOutput.write(Data((value + "\n").utf8)) }
    @MainActor static func main() throws {
        precondition(OpenBaoApproverApp.useDemo(arguments: [], loginEnabled: false))
        precondition(!OpenBaoApproverApp.useDemo(arguments: [], loginEnabled: true))
        precondition(!OpenBaoApproverApp.useDemo(arguments: ["--live"], loginEnabled: false))
        precondition(OpenBaoApproverApp.useDemo(arguments: ["--demo"], loginEnabled: true))
        precondition(OpenBaoApproverApp.useDemo(arguments: ["--demo-fixtures"], loginEnabled: true))
        if CommandLine.arguments.contains("--routing-only") { try routingOnly(); return }
        var outcome: Result<Void, Error>?
        let deadline = Date(timeIntervalSinceNow: 15)
        @MainActor func inspectWhenReady() {
            guard let delegate = NSApp.delegate as? AppDelegate else { fatalError("Real application bootstrap did not install its delegate") }
            delegate.status?.isVisible = false
            guard delegate.launchComplete else {
                precondition(Date() < deadline, "Application startup did not finish: store=\(delegate.store != nil), status=\(delegate.status != nil), window=\(delegate.window != nil), popup=\(delegate.bubbleController != nil)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { inspectWhenReady() }
                return
            }
            if CommandLine.arguments.contains("--ax-walk") {
                precondition(delegate.store.demo)
                delegate.store.timer?.invalidate()
                delegate.store.seed()
                delegate.showDetails()
                return
            }
            trace("Checking completed launch")
            outcome = Result { try check(delegate, NSApp) }
            NSApp.stop(nil)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApp.postEvent(wake, atStart: false)
            }
        }
        DispatchQueue.main.async { inspectWhenReady() }
        // Run the real entry point and launch event loop, not a manual call to
        // applicationDidFinishLaunching. No SwiftUI scene may open on launch.
        trace("Starting real application lifecycle")
        OpenBaoApproverApp.main()
        guard let outcome else { fatalError("Launch check did not run") }
        try outcome.get()
    }
    @MainActor static func checkReviewPopover() {
        let delegate = AppDelegate()
        let store = Store(demo: true, seedFixtures: true, requestNotification: {})
        store.timer?.invalidate()
        delegate.store = store
        let request = store.requests.first { $0.status == .awaitingReview }!
        store.selected = request.id
        let controller = BubbleContentController(store: store)
        delegate.bubbleController = controller
        let popup = NSPopover()
        popup.animates = false
        popup.behavior = .transient
        popup.contentViewController = controller
        popup.delegate = delegate
        popup.contentSize = controller.prepareForPresentation()
        let anchor = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 30, height: 30),
                              styleMask: .borderless, backing: .buffered, defer: false)
        anchor.alphaValue = 0
        anchor.orderFront(nil)
        defer { anchor.orderOut(nil) }
        popup.show(relativeTo: anchor.contentView!.bounds, of: anchor.contentView!, preferredEdge: .minY)
        precondition(popup.isShown)
        var attempted = false
        let subscription = store.$busy.filter { $0 }.sink { _ in
            attempted = true
            popup.performClose(nil)
            precondition(popup.isShown, "Focus loss during verification dismissed the popup")
        }
        var finished = false
        Task { @MainActor in
            await store.reviewFromPopup(request.id)
            finished = true
        }
        let end = Date(timeIntervalSinceNow: 2)
        while !finished && Date() < end { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02)) }
        subscription.cancel()
        precondition(attempted && finished && popup.isShown && store.selected == request.id)
        precondition(store.requests.first { $0.id == request.id }?.status == .pending)
        let prompt = Store.Confirmation(requestID: request.id, metadata: store.mockMetadata(request.id),
                                        cutoff: Date(timeIntervalSinceNow: 30))
        var cancelled = false
        Task { @MainActor in cancelled = await !store.waitForConfirmation(prompt) }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        precondition(store.confirmation?.id == prompt.id && popup.isShown)
        popup.performClose(nil)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        precondition(cancelled && store.confirmation == nil, "Closing the popup must cancel confirmation")
        precondition(!popup.isShown, "Normal dismissal must resume after verification")
        trace("Native popup resisted dismissal during review and remained open for approval")
    }
    @MainActor static func routingOnly() throws {
        let application = NSApplication.shared
        checkReviewPopover()
        let delegate = AppDelegate()
        delegate.showSettings()
        precondition(delegate.hasQueuedFixtureSettings, "Early Settings action must wait for initialization")
        precondition(!delegate.applicationShouldHandleReopen(application, hasVisibleWindows: false))
        delegate.store = Store(demo: true, requestNotification: {})
        delegate.store.timer?.invalidate()
        let window = RecordingWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        let popover = RecordingPopover()
        let requestsWindow = RecordingWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        delegate.window = requestsWindow
        delegate.settingsWindow = window
        delegate.popover = popover
        var activations = 0
        delegate.activateApplication = { activations += 1 }
        delegate.readyForOffscreenFixture()
        let menu = delegate.makeApplicationMenu()
        guard let settings = menu.items.first(where: { $0.title == "Settings…" }) else { fatalError("Settings missing") }
        precondition(settings.action == #selector(AppDelegate.showSettings) && settings.target === delegate)
        precondition(application.sendAction(settings.action!, to: settings.target, from: settings))
        precondition(delegate.settingsWindow === window && !delegate.hasQueuedFixtureSettings && window.presentationCount == 1 && activations == 1)
        let main = delegate.makeMainMenu()
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: ",", charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43)!
        precondition(main.performKeyEquivalent(with: event))
        precondition(delegate.settingsWindow === window && window.presentationCount == 2 && activations == 2)
        precondition(!delegate.applicationShouldHandleReopen(application, hasVisibleWindows: false))
        precondition(window.presentationCount == 2 && activations == 2 && popover.presentationCount == 0)
        precondition(requestsWindow.presentationCount == 0)
        let requestsKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18)!
        precondition(main.performKeyEquivalent(with: requestsKey))
        precondition(requestsWindow.presentationCount == 1 && window.presentationCount == 2)
        let edit = main.items.first(where: { $0.title == "Edit" })!.submenu!
        precondition(edit.items.contains { $0.action == #selector(NSText.paste(_:)) && $0.keyEquivalent == "v" && $0.target == nil })
        let file = main.items.first(where: { $0.title == "File" })!.submenu!
        precondition(file.items.contains { $0.action == #selector(NSWindow.performClose(_:)) && $0.keyEquivalent == "w" })
        let result: [String: Any] = ["full_application_launch": false, "early_settings_deferred": true,
            "settings_routes_to_separate_window": true, "command_comma_uses_same_action": true,
            "empty_reopen_stays_quiet": true, "paste_and_close_shortcuts_preserved": true,
            "authentication_or_credential_actions": false]
        let output = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("routing-result.json")
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        trace("Offscreen routing checks passed: Settings, Cmd+,, early events, quiet reopen, editing/close shortcuts. Full application launch not exercised.")
    }
    @MainActor static func check(_ delegate: AppDelegate, _ application: NSApplication) throws {
        // Intercept activation and presentation rather than changing application
        // policy while its real event loop is running.
        var activations = 0
        delegate.activateApplication = { activations += 1 }
        delegate.status.isVisible = false
        delegate.store.timer?.invalidate()
        defer { NSStatusBar.system.removeStatusItem(delegate.status) }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        precondition(!delegate.window.isVisible && !delegate.popover.isShown, "Launch must remain menu-bar only")
        precondition(!delegate.window.isRestorable, "Do not restore a window during launch")
        precondition(!delegate.applicationShouldOpenUntitledFile(application))
        trace("Quiet startup verified")
        precondition(delegate.store.demo && delegate.settingsWindow == nil)
        let panel = delegate.makeSettingsWindow()
        precondition(panel !== delegate.window && !panel.isVisible && panel.sheetParent == nil)
        precondition(!panel.isRestorable && panel.styleMask.contains(.closable))
        delegate.settingsWindow = panel
        let outputFolder = URL(fileURLWithPath: CommandLine.arguments[1])
        delegate.store.seed()
        let button = delegate.status.button!
        func tooltip(at point: NSPoint) -> String {
            delegate.view(button, stringForToolTip: 0, point: point, userData: nil)
        }
        precondition(tooltip(at: NSPoint(x: button.bounds.midX, y: button.bounds.midY)) == "OpenBao Approver — 3 requests waiting")
        precondition(tooltip(at: NSPoint(x: 8, y: 350)).isEmpty)
        precondition(delegate.status.button?.title == " 3")
        precondition(delegate.status.button?.accessibilityValue() as? String == "3")
        precondition(delegate.status.button?.accessibilityLabel() == "OpenBao Approver — 3 requests waiting")
        precondition(!EnrollmentView.alertsEnabled(.denied, muted: false))
        precondition(!EnrollmentView.alertsEnabled(.notDetermined, muted: false))
        precondition(!EnrollmentView.alertsEnabled(.authorized, muted: true))
        precondition(EnrollmentView.alertsEnabled(.authorized, muted: false))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
        guard let toolbar = delegate.window.toolbar else { fatalError("Missing requests toolbar") }
        precondition(toolbar.items.contains { $0.label == "Settings" })
        precondition(toolbar.items.contains { $0.itemIdentifier.rawValue.contains("toggleSidebar") })
        precondition(delegate.store.requests.allSatisfy { NSImage(systemSymbolName: $0.status.symbol, accessibilityDescription: nil) != nil })
        precondition(delegate.window.subtitle.contains("3"), "Toolbar count unavailable")
        for (name, mode) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua),
                             ("light-contrast", .accessibilityHighContrastAqua), ("dark-contrast", .accessibilityHighContrastDarkAqua)] {
            for (title, surface) in [("window", delegate.window!), ("settings", panel)] {
                surface.appearance = NSAppearance(named: mode)
                let view = surface.contentView!
                view.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.16))
                view.layoutSubtreeIfNeeded()
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                surface.effectiveAppearance.performAsCurrentDrawingAppearance {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                }
                if title == "window" {
                    // Catch black-on-black or invisible labels after an in-place appearance switch.
                    let scale = bitmap.pixelsWide / Int(view.bounds.width)
                    precondition(bitmap.bitsPerSample == 8 && bitmap.bitsPerPixel == 32)
                    let pixels = bitmap.bitmapData!
                    var light = 0, dark = 0
                    for x in stride(from: 15 * scale, to: 165 * scale, by: scale) {
                        // The search field and its padding occupy the first 38 points.
                        for y in stride(from: 50 * scale, to: 108 * scale, by: scale) {
                            // The selected row uses grayscale label and background colors.
                            let component = pixels[y * bitmap.bytesPerRow + x * 4 + 1]
                            if component < 85 { dark += 1 }
                            if component > 170 { light += 1 }
                        }
                    }
                    precondition(min(light, dark) > 60, "Selected sidebar text is unreadable in \(name)")
                }
                let data = bitmap.representation(using: .png, properties: [:])!
                precondition(data.count > 4000)
                try data.write(to: outputFolder.appendingPathComponent(name + "-" + title + ".png"))
            }
        }
        panel.cancelOperation(nil)
        precondition(delegate.settingsWindow == nil, "Settings content must be released on close")
        delegate.store.requests = []
        delegate.store.selected = nil
        precondition(tooltip(at: NSPoint(x: button.bounds.midX, y: button.bounds.midY)) == "OpenBao Approver — no requests waiting")
        precondition(tooltip(at: NSPoint(x: -150, y: 350)).isEmpty)
        precondition(delegate.status.button?.title == "")
        precondition(delegate.status.button?.accessibilityLabel() == "OpenBao Approver — no requests waiting")
        trace("Independent settings, accessible request count, toolbar and four appearances verified")

        // Replace only presentation surfaces; retain the real delegate, menu
        // targets, action methods and shared settings state.
        delegate.window.contentView = nil
        let window = RecordingWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        let popover = RecordingPopover()
        let requestsWindow = RecordingWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        delegate.window = requestsWindow
        delegate.settingsWindow = window
        delegate.popover = popover
        let context = delegate.makeApplicationMenu()
        guard let settings = context.items.first(where: { $0.title == "Settings…" }) else { fatalError("Settings missing from context menu") }
        precondition(settings.action == #selector(AppDelegate.showSettings) && settings.target === delegate)
        precondition(settings.keyEquivalent == "," && settings.keyEquivalentModifierMask == .command)
        precondition(application.sendAction(settings.action!, to: settings.target, from: settings))
        precondition(window.presentationCount == 1 && activations == 1 && delegate.settingsWindow === window)
        trace("Context Settings action verified")

        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: ",", charactersIgnoringModifiers: ",",
            isARepeat: false, keyCode: 43) else { fatalError("Keyboard event unavailable") }
        precondition(application.mainMenu!.performKeyEquivalent(with: event), "Cmd+, must use the real settings action")
        precondition(window.presentationCount == 2 && activations == 2 && delegate.settingsWindow === window)
        trace("Cmd+, action verified")

        precondition(!delegate.applicationShouldHandleReopen(application, hasVisibleWindows: false))
        precondition(window.presentationCount == 2 && activations == 2 && popover.presentationCount == 0, "An empty wake-up must not open UI")
        precondition(requestsWindow.presentationCount == 0)
        trace("Quiet empty reopen verified")
        delegate.store.openSettings?()
        precondition(delegate.settingsWindow === window && window.presentationCount == 3 && activations == 3)
        trace("Popup Settings route verified")
        delegate.status.button?.performClick(nil)
        precondition(popover.presentationCount == 1, "Menu bar click must still open the popover")
        guard let edit = application.mainMenu?.items.first(where: { $0.title == "Edit" })?.submenu else { fatalError("Edit menu missing") }
        precondition(edit.items.contains { $0.action == #selector(NSText.paste(_:)) && $0.keyEquivalent == "v" && $0.target == nil })
        let result: [String: Any] = ["launch_has_no_window_or_popover": true,
            "settings_independent_and_escape_closes": true, "accessible_status_count": true,
            "login_mode_and_notification_states": true, "sidebar_contrast_after_appearance_switch": true, "popup_settings_route": true,
            "window_restoration_disabled": true, "settings_routes_to_separate_window": true,
            "command_comma_uses_same_action": true, "empty_reopen_stays_quiet": true,
            "text_paste_shortcut_preserved": true, "authentication_or_credential_actions": false]
        let output = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("result.json")
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        print("Launch/settings checks passed: quiet launch/reopen, Settings and Cmd+, routing, and Edit menu shortcuts.")
    }
}
