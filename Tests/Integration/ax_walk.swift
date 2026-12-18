// Read only the isolated demo application's accessibility tree.
import AppKit
import ApplicationServices

func require(_ value: Bool, _ message: String) {
    if !value { print(message); exit(1) }
}
let pid = pid_t(CommandLine.arguments[1])!
let target = AXUIElementCreateApplication(pid)
require(AXIsProcessTrusted(), "Accessibility permission unavailable")
func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}
func descendants(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 16 else { return [] }
    return [element] + ((read(element, "AXChildren") as? [AXUIElement]) ?? []).flatMap {
        descendants($0, depth: depth + 1)
    }
}
func name(_ element: AXUIElement) -> String {
    ["AXTitle", "AXDescription", "AXValue", "AXIdentifier"].compactMap { read(element, $0) as? String }.joined(separator: " ")
}
func wait(_ condition: () -> Bool, _ message: String) {
    for _ in 0..<50 {
        if condition() { return }
        Thread.sleep(forTimeInterval: 0.1)
    }
    require(false, message)
}
wait({ NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "org.example.OpenBaoApprover.LaunchChecks" }, "Wrong fixture identity")
func tree() -> [AXUIElement] {
    ((read(target, "AXWindows") as? [AXUIElement]) ?? []).flatMap { descendants($0) }
}
func key(_ number: CGKeyCode, _ flags: CGEventFlags = .maskCommand) {
    require(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "org.example.OpenBaoApprover.LaunchChecks", "Fixture closed")
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: number, keyDown: down)!
        event.flags = flags
        event.postToPid(pid)
    }
}
wait({ tree().contains { name($0).contains("Synthetic Demo") || name($0).contains("OpenBao Approver") } }, "Demo window unavailable")
let labels = tree().map(name)
for expected in ["Requests", "Pending", "Path verified", "Approve…", "Deny locally", "Search", "All requests", "requests.settings"] {
    require(labels.contains { $0.contains(expected) }, "Missing accessible element: " + expected)
}
func focus() -> String {
    guard let element = read(target, "AXFocusedUIElement") else { return "" }
    return name(element as! AXUIElement)
}
key(3) // Command-F
wait({ focus().localizedCaseInsensitiveContains("search") }, "Search is not keyboard reachable")
key(53, [])
print("PASS requests, decision labels and keyboard search")
key(43)
wait({ tree().contains { name($0).contains("Launch at Login") } }, "Cmd+, did not expose Settings")
let settings = tree().map(name)
for expected in ["Notify me of new requests", "Keep history", "Clear history", "Private enrollment"] {
    require(settings.contains { $0.contains(expected) }, "Missing accessible preference: " + expected)
}
key(53, [])
wait({ !tree().contains { name($0).contains("Launch at Login") } }, "Escape did not dismiss Settings")
key(13)
wait({ tree().isEmpty }, "Cmd+W did not close requests")
key(18)
wait({ tree().contains { name($0).contains("OpenBao Approver") } }, "Cmd+1 did not reopen requests")
print("PASS demo keyboard and accessibility walk")
