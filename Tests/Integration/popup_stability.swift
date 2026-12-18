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
        let context = try RequestContext(reason: "Check the staging service after deployment. Read the test credential to verify the health check and report whether the service is reachable.", field: "value", command: "/usr/bin/false (synthetic; never executed)", directory: "/tmp/synthetic-popup-check", credentialPath: "kv/data/approval/operator/example-service")
        return try RequestPacket(accessor: UUID().uuidString.lowercased(), nonce: UUID().uuidString.lowercased(), mode: "demo", context: context)
    }
    static func publish(_ packet: RequestPacket, in inbox: URL) throws {
        let path = inbox.appendingPathComponent(packet.nonce + ".request")
        let data = try JSONEncoder().encode(packet)
        precondition(FileManager.default.createFile(atPath: path.path, contents: data, attributes: [.posixPermissions: 0o600]))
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
        precondition(presentations == 2, "A delivery batch must present only once")
        precondition(!controller.detailsExpanded && controller.displayedRequestID == store.selected)
        var unverified = try ApprovalRequest(accessor: first.accessor)
        unverified.context = first.context
        store.requests = [unverified]
        store.selected = first.accessor
        controller.prepareForPresentation()
        settle(window)
        precondition(unverified.verificationButtonTitle == "Start approval…")
        _ = try snapshot(controller, "start-approval", to: output)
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
            "delivery_batch_presents_once": true, "new_selection_collapses": true,
            "compact_height": compactSize.height, "expanded_height": expanded.size.height,
            "live_requests": false, "authentication_or_approval_actions": false]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("result.json"))
        print("Popup stability checks passed: ready before presentation; unchanged summary/action pixels; stable expansion, collapse and delivery batching.")
    }
}
