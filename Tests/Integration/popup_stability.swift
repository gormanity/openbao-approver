import AppKit
import SwiftUI

private final class PreviewBackground: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

@main struct PopupStabilityChecks {
    @MainActor static func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        window.contentView?.layoutSubtreeIfNeeded()
    }
    @MainActor static func snapshot(_ controller: BubbleContentController, _ name: String, to output: URL) throws -> NSBitmapImageRep {
        let view = controller.view.superview!
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError("Bitmap unavailable") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("PNG unavailable") }
        try png.write(to: output.appendingPathComponent(name + ".png"))
        return bitmap
    }
    static func prefixDifferences(_ first: NSBitmapImageRep, _ second: NSBitmapImageRep) -> Int {
        precondition(first.pixelsWide == second.pixelsWide && first.bitsPerPixel == second.bitsPerPixel)
        let width = first.pixelsWide * first.bitsPerPixel / 8
        // Snapshot buffers use backing pixels. The clock and disclosure
        // margins are layout points, including on Retina displays.
        let scale = CGFloat(first.pixelsHigh) / first.size.height
        let top = Int(40 * scale)
        let bottom = first.pixelsHigh - Int(32 * scale)
        precondition(bottom > top && second.pixelsHigh >= bottom)
        var differences = 0
        for row in top..<bottom {
            for column in 0..<width {
                if first.bitmapData![row * first.bytesPerRow + column] != second.bitmapData![row * second.bytesPerRow + column] {
                    differences += 1
                }
            }
        }
        return differences
    }
    static func packet() throws -> RequestPacket {
        let context = try RequestContext(reason: "Check request presentation and expansion without moving the credential summary or decision buttons. This extra text must stay in the expanded section.", field: "value", command: "/usr/bin/false (synthetic; never executed)", directory: "/tmp/synthetic-popup-check", credentialPath: "kv/data/approval/operator/example-service")
        return try RequestPacket(accessor: UUID().uuidString.lowercased(), nonce: UUID().uuidString.lowercased(), mode: "demo", context: context)
    }
    static func publish(_ packet: RequestPacket, in inbox: URL) throws {
        let path = inbox.appendingPathComponent(packet.nonce + ".request")
        let data = try JSONEncoder().encode(packet)
        precondition(FileManager.default.createFile(atPath: path.path, contents: data, attributes: [.posixPermissions: 0o600]))
    }
    @MainActor static func checkQueue(_ output: URL, appearance: NSAppearance) throws {
        let store = Store(demo: true, requestNotification: {})
        store.timer?.invalidate()
        func arrive(_ number: Int) throws {
            let context = try RequestContext(reason: "Queue test \(number) of 3 - synthetic approval fixture",
                field: "value", command: "/usr/bin/python3 -I (fixed synthetic field check)", directory: "/tmp")
            let packet = try RequestPacket(accessor: UUID().uuidString.lowercased(),
                nonce: UUID().uuidString.lowercased(), mode: "demo", context: context)
            precondition(store.receive(packet))
            store.requests[number - 1].metadata = try Metadata(path: "kv/data/approval/operator/test", operation: "read",
                entityID: UUID().uuidString.lowercased(), entityName: "agent-operator")
        }
        try arrive(1)
        let anchor = NSWindow(contentRect: NSRect(x: 250, y: (NSScreen.main?.visibleFrame.maxY ?? 850) - 36,
            width: 40, height: 24), styleMask: .borderless, backing: .buffered, defer: false)
        anchor.alphaValue = 0
        anchor.orderFront(nil)
        let controller = BubbleContentController(store: store)
        let popup = NSPopover()
        popup.animates = false
        popup.appearance = appearance
        popup.contentViewController = controller
        controller.onSizeChange = { [weak popup] size in popup?.contentSize = size }
        popup.contentSize = controller.prepareForPresentation()
        popup.show(relativeTo: anchor.contentView!.bounds, of: anchor.contentView!, preferredEdge: .minY)
        defer { popup.close(); anchor.orderOut(nil) }
        let panel = controller.view.window!
        let host = controller.view.subviews[0]
        let first = store.selected
        func checkFit() {
            let expected = ceil(host.fittingSize.height)
            precondition(controller.view.bounds.height == expected && popup.contentSize.height == expected,
                         "Native popup no longer fits its hosted content")
        }
        var singleHeight: CGFloat = 0
        for count in 1...3 {
            if count > 1 {
                let previousHeight = popup.contentSize.height
                let previousPosition = store.position(first!)
                try arrive(count)
                let incoming = store.requests[count - 1].id
                store.simulateInspection(incoming, active: true)
                settle(panel)
                _ = try snapshot(controller, "queue-inspecting-\(count)", to: output)
                precondition(popup.contentSize.height == previousHeight && store.position(first!) == previousPosition,
                             "Queue footer changed before inspection finished")
                store.simulateInspection(incoming, active: false)
            }
            settle(panel)
            precondition(store.selected == first)
            if count == 1 { singleHeight = popup.contentSize.height }
            checkFit()
            if count > 1 { precondition(popup.contentSize.height > singleHeight) }
            _ = try snapshot(controller, "queue-\(count)", to: output)
        }
        let pickerHeight = popup.contentSize.height
        store.deny(store.requests[1].id)
        store.deny(store.requests[2].id)
        settle(panel)
        checkFit()
        precondition(popup.contentSize.height < pickerHeight && store.selected == first)
        _ = try snapshot(controller, "queue-remaining", to: output)
        print("Queue popover heights:", singleHeight, pickerHeight, popup.contentSize.height)
    }
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: inbox) }
        let store = Store(demo: true, requestNotification: {})
        store.timer?.invalidate()
        store.requestInbox = RequestInbox(directory: inbox, mode: "demo")
        let controller = BubbleContentController(store: store)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 360, height: 140), styleMask: .borderless, backing: .buffered, defer: false)
        let modes: [String: NSAppearance.Name] = ["light": .aqua, "dark": .darkAqua,
            "light-contrast": .accessibilityHighContrastAqua, "dark-contrast": .accessibilityHighContrastDarkAqua]
        let mode = modes[CommandLine.arguments[2]]!
        let appearance = NSAppearance(named: mode)!
        try checkQueue(output, appearance: appearance)
        window.appearance = appearance
        var contrast = 0.0
        appearance.performAsCurrentDrawingAppearance {
            func luminance(_ color: NSColor) -> Double {
                let c = color.usingColorSpace(.sRGB)!
                let linear = [c.redComponent, c.greenComponent, c.blueComponent].map { component -> Double in
                    let value = Double(component)
                    return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
                }
                return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
            }
            let a = luminance(NSColor(Color.verification))
            let b = luminance(.windowBackgroundColor)
            contrast = (max(a,b) + 0.05) / (min(a,b) + 0.05)
            precondition(contrast >= 4.5, "Verification label contrast too low: \(contrast)")
        }
        let background = PreviewBackground(frame: NSRect(x: 0, y: 0, width: 360, height: 140))
        window.contentView = background
        let content = controller.view
        content.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: background.topAnchor),
            content.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: background.trailingAnchor)
        ])
        var sizes: [NSSize] = []
        controller.onSizeChange = { size in sizes.append(size); window.setContentSize(size) }
        controller.prepareForPresentation()
        settle(window)
        _ = try snapshot(controller, "empty", to: output)
        let emptyHeight = controller.contentSize.height
        sizes.removeAll()
        let first = try packet()
        var presentations = 0
        store.presentRequest = {
            presentations += 1
            // The AppDelegate may prime the inbox again on wake-up. This must
            // happen after the original packet has been acknowledged/removed.
            precondition(!FileManager.default.fileExists(atPath: inbox.appendingPathComponent(first.nonce + ".request").path))
            precondition(FileManager.default.fileExists(atPath: inbox.appendingPathComponent(first.nonce + ".receipt").path))
            store.tick()
            controller.prepareForPresentation()
        }
        try publish(first, in: inbox)
        store.tick()
        settle(window)
        precondition(presentations == 1 && controller.displayedRequestID == first.accessor)
        precondition(controller.contentSize.height > emptyHeight)
        precondition(sizes.allSatisfy { $0.height > emptyHeight }, "Stale empty-state layout after request arrival")
        let receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: inbox.appendingPathComponent(first.nonce + ".receipt"))) as! [String: Any]
        precondition(receipt["status"] as? String == "received", "Reentrant presentation corrupted the receipt")
        if CommandLine.arguments[2] == "dark" {
            let anchor = NSWindow(contentRect: NSRect(x: 250, y: (NSScreen.main?.visibleFrame.maxY ?? 850) - 36, width: 40, height: 24), styleMask: .borderless, backing: .buffered, defer: false)
            anchor.orderFrontRegardless()
            let live = BubbleContentController(store: store)
            let popup = NSPopover()
            popup.animates = false
            popup.behavior = .applicationDefined
            live.onSizeChange = { [weak popup] size in popup?.contentSize = size }
            popup.contentViewController = live
            popup.contentSize = live.prepareForPresentation()
            popup.show(relativeTo: anchor.contentView!.bounds, of: anchor.contentView!, preferredEdge: .minY)
            let panel = live.view.window!
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            settle(panel)
            let original = panel.frame.height
            let initial = live.view.bounds.height
            func clickDetails() {
                let point = live.view.convert(NSPoint(x: 20, y: live.view.bounds.height - initial + 27), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                    NSApp.postEvent(event, atStart: false)
                }
                let until = Date(timeIntervalSinceNow: 0.25)
                while let event = NSApp.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                    if Date() > until { break }
                }
                settle(panel)
            }
            clickDetails()
            print("Popover expanded", live.detailsExpanded, original, panel.frame.height, live.contentSize.height)
            fflush(stdout)
            precondition(live.detailsExpanded && panel.frame.height > original + 200, "Popover clipped expanded details")
            clickDetails()
            precondition(!live.detailsExpanded && abs(panel.frame.height - original) < 2, "Popover failed to collapse")
            popup.close()
            anchor.orderOut(nil)
        }
        let compactSize = controller.contentSize
        let compact = try snapshot(controller, "collapsed", to: output)
        controller.setExpanded(true)
        settle(window)
        precondition(controller.contentSize.width == compactSize.width && controller.contentSize.height > compactSize.height + 200)
        let expanded = try snapshot(controller, "expanded", to: output)
        let expandedDifferences = prefixDifferences(compact, expanded)
        precondition(expandedDifferences == 0, "Summary/actions reflowed during expansion: \(expandedDifferences) changed bytes")
        controller.setExpanded(false)
        settle(window)
        precondition(controller.contentSize == compactSize)
        let collapsedAgain = try snapshot(controller, "collapsed-again", to: output)
        precondition(prefixDifferences(compact, collapsedAgain) == 0, "Summary/actions moved during collapse")
        controller.setExpanded(true)
        controller.setExpanded(false)
        settle(window)
        precondition(controller.contentSize == compactSize, "Stale size callback after rapid toggle")
        controller.setExpanded(true)
        try publish(packet(), in: inbox)
        try publish(packet(), in: inbox)
        store.tick()
        settle(window)
        precondition(presentations == 1 && store.selected == first.accessor && controller.detailsExpanded,
                     "Queued arrivals displaced the active request")
        let order = store.requests.map(\.id)
        precondition(order.count == 3)
        store.deny(first.accessor)
        settle(window)
        precondition(presentations == 2 && store.selected == order[1])
        _ = try snapshot(controller, "next-request", to: output)
        store.deny(order[1])
        settle(window)
        precondition(presentations == 3 && store.selected == order[2])
        precondition(!controller.detailsExpanded && controller.displayedRequestID == store.selected)
        var unverified = try ApprovalRequest(accessor: first.accessor)
        unverified.context = first.context
        store.requests = [unverified]
        store.selected = first.accessor
        controller.prepareForPresentation()
        settle(window)
        precondition(unverified.verificationButtonTitle == "Start approval…")
        _ = try snapshot(controller, "start-approval", to: output)
        let local = Store(demo: false, requestNotification: {})
        local.timer?.invalidate()
        local.requests = [unverified]
        local.selected = unverified.id
        local.deferAuthentication = true
        let preview = BubbleContentController(store: local)
        window.contentView = preview.view
        window.setContentSize(preview.prepareForPresentation())
        settle(window)
        _ = try snapshot(preview, "local-review", to: output)
        preview.onSizeChange = { window.setContentSize($0) }
        let verified = local.mockMetadata(unverified.id)
        try local.requests[0].reviewed(verified)
        local.busy = true
        let prompt = Store.Confirmation(requestID: unverified.id, metadata: verified, cutoff: Date(timeIntervalSinceNow: 30))
        var cancelled = false
        Task { @MainActor in cancelled = await !local.waitForConfirmation(prompt) }
        settle(window)
        precondition(local.confirmation?.id == prompt.id)
        _ = try snapshot(preview, "inline-confirmation", to: output)
        local.finishConfirmation(UUID(), approve: true)
        precondition(local.confirmation?.id == prompt.id)
        local.cancelConfirmation()
        settle(window)
        precondition(cancelled && local.confirmation == nil)
        let short = Store.Confirmation(requestID: unverified.id, metadata: verified, cutoff: Date(timeIntervalSinceNow: 0.12))
        var timedOut = false
        Task { @MainActor in timedOut = await !local.waitForConfirmation(short) }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        precondition(timedOut && local.confirmation == nil)
        window.contentView = background
        window.setContentSize(controller.contentSize)
        var historyOpens = 0
        store.openDetails = { historyOpens += 1 }
        store.showHistory()
        precondition(historyOpens == 0)
        store.requests[0].deny()
        store.selectWaitingRequest()
        controller.prepareForPresentation()
        settle(window)
        precondition(store.selected == nil && controller.contentSize.height > emptyHeight)
        _ = try snapshot(controller, "history", to: output)
        store.showHistory()
        precondition(historyOpens == 1 && store.selected == first.accessor)
        store.requests = []
        store.selectWaitingRequest()
        controller.prepareForPresentation()
        settle(window)
        precondition(controller.contentSize.height == emptyHeight)
        let result: [String: Any] = ["verified_label_contrast": contrast, "inbox_acknowledged_before_presentation": true,
            "history_only_when_available": true, "no_stale_empty_size": true, "expansion_prefix_changed_bytes": expandedDifferences,
            "collapse_keeps_prefix": true, "rapid_toggle_stable": true,
            "queued_requests_present_in_order": true, "new_selection_collapses": true,
            "compact_height": compactSize.height, "expanded_height": expanded.size.height,
            "live_requests": false, "authentication_or_approval_actions": false]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("result.json"))
        print("Popup stability checks passed: ready before presentation; unchanged summary/action pixels; stable expansion, collapse and delivery batching.")
    }
}
