import XCTest
@testable import ApproverCore

final class RequestInboxTests: XCTestCase {
    func fixture() throws -> (URL, RequestPacket) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let context = try RequestContext(reason: "Check a synthetic credential", field: "password", command: "/usr/bin/false", directory: "/tmp")
        let packet = try RequestPacket(accessor: UUID().uuidString.lowercased(), nonce: UUID().uuidString.lowercased(), mode: "demo", context: context)
        return (directory, packet)
    }
    func write(_ packet: RequestPacket, directory: URL, transform: ([String: Any]) -> [String: Any] = { $0 }) throws {
        let data = try JSONEncoder().encode(packet)
        let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let path = directory.appendingPathComponent(packet.nonce + ".request")
        XCTAssertTrue(FileManager.default.createFile(atPath: path.path, contents: try JSONSerialization.data(withJSONObject: transform(object)), attributes: [.posixPermissions: 0o600]))
    }
    func testOpaqueAccessorCrossesLiveInboxWithUUIDNonce() throws {
        let (directory, fixture) = try fixture()
        let key = "AbCdEfGhIjKlMnOpQrStUvWx"
        let packet = try RequestPacket(accessor: key, nonce: fixture.nonce, mode: "live", context: fixture.context)
        try write(packet, directory: directory)
        var requests: [ApprovalRequest] = []
        try RequestInbox(directory: directory, mode: "live").drain { try! requests.receive($0) }
        XCTAssertEqual(requests.first?.accessor, key)
        XCTAssertEqual(requests.first?.status, .awaitingReview)
        let receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(packet.nonce + ".receipt"))) as! [String: Any]
        XCTAssertEqual(receipt["accessor"] as? String, key)
        XCTAssertEqual(receipt["status"] as? String, "received")
    }
    func testReceiptBindsAccessorNonceAndModeAndDoesNotApprove() throws {
        let (directory, packet) = try fixture()
        try write(packet, directory: directory)
        var requests: [ApprovalRequest] = []
        try RequestInbox(directory: directory, mode: "demo").drain { try! requests.receive($0) }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].status, .awaitingReview)
        XCTAssertNil(requests[0].metadata)
        XCTAssertEqual(requests[0].context, packet.context)
        let receipt = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(packet.nonce + ".receipt"))) as! [String: Any]
        XCTAssertEqual(receipt["accessor"] as? String, packet.accessor)
        XCTAssertEqual(receipt["nonce"] as? String, packet.nonce)
        XCTAssertEqual(receipt["mode"] as? String, "demo")
        XCTAssertEqual(receipt["status"] as? String, "received")
        try RequestInbox(directory: directory, mode: "demo").drain { _ in XCTFail("No replay"); return true }
    }
    func testWrongModeUnknownClaimsAndUnsafeFilesNeverReachUI() throws {
        for kind in ["mode", "unknown", "nested", "permissions", "symlink", "oversized"] {
            let (directory, packet) = try fixture()
            try write(packet, directory: directory) { object in
                var value = object
                if kind == "mode" { value["mode"] = "live" }
                if kind == "unknown" { value["endpoint"] = "https://evil.test" }
                if kind == "nested" { var context = value["context"] as! [String: Any]; context["entityName"] = "Owner"; value["context"] = context }
                return value
            }
            let path = directory.appendingPathComponent(packet.nonce + ".request")
            if kind == "permissions" { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path.path) }
            if kind == "symlink" {
                let target = directory.appendingPathComponent("target")
                try FileManager.default.moveItem(at: path, to: target)
                try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
            }
            if kind == "oversized" { try Data(repeating: 65, count: 8193).write(to: path) }
            try RequestInbox(directory: directory, mode: "demo").drain { _ in XCTFail("Accepted \(kind)"); return true }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(packet.nonce + ".receipt").path))
        }
    }
    func testReplayCannotChangeContextResetDeadlineOrReviveDecision() throws {
        let (_, packet) = try fixture()
        var requests: [ApprovalRequest] = []
        let now = Date()
        XCTAssertTrue(try requests.receive(packet, now: now))
        let deadline = requests[0].deadline
        XCTAssertTrue(try requests.receive(packet, now: now.addingTimeInterval(10)))
        XCTAssertEqual(requests[0].deadline, deadline)
        let other = try RequestPacket(accessor: packet.accessor, nonce: UUID().uuidString.lowercased(), mode: "demo", context: RequestContext(reason: "Different purpose", field: "token", command: "other", directory: "/tmp"))
        XCTAssertFalse(try requests.receive(other))
        XCTAssertEqual(requests[0].context, packet.context)
        requests[0].deny()
        XCTAssertFalse(try requests.receive(packet))
        XCTAssertEqual(requests[0].status, .denied)
    }
    func testContextRejectsVisualSpoofingAndSizeLimits() throws {
        for reason in ["Fake\nApprove", "\u{1b}[2J", "\u{202e}fake", String(repeating: "é", count: 121)] {
            XCTAssertThrowsError(try RequestContext(reason: reason, field: "password", command: "false", directory: "/tmp"))
        }
        XCTAssertThrowsError(try RequestContext(reason: "Check", field: "password", command: "false", directory: "relative"))
    }
    func testCredentialReferenceCrossesInboxWithoutBecomingServerMetadata() throws {
        let (directory, fixture) = try fixture()
        let path = "kv/data/approval/operator/test"
        let context = try RequestContext(reason: "Check", field: "value", command: "false", directory: "/tmp", credentialPath: path)
        let packet = try RequestPacket(accessor: fixture.accessor, nonce: fixture.nonce, mode: "live", context: context)
        try write(packet, directory: directory)
        var requests: [ApprovalRequest] = []
        try RequestInbox(directory: directory, mode: "live").drain { try! requests.receive($0) }
        XCTAssertEqual(requests.first?.credentialPathForDisplay, path)
        XCTAssertNil(requests.first?.metadata)
        XCTAssertEqual(requests.first?.status, .awaitingReview)
        for bad in ["https://evil.test", "kv/data/approval/../owner/test", "kv/data/approval/test\nApprove", String(repeating: "x", count: 257)] {
            XCTAssertThrowsError(try RequestContext(reason: "Check", field: "value", command: "false", directory: "/tmp", credentialPath: bad))
        }
    }
    func testLocalDecisionChannelIsDemoOnlyAndTerminal() throws {
        let (directory, packet) = try fixture()
        let inbox = RequestInbox(directory: directory, mode: "demo")
        XCTAssertThrowsError(try inbox.publishDemoDecision(packet, status: .pending))
        XCTAssertThrowsError(try RequestInbox(directory: directory, mode: "live").publishDemoDecision(packet, status: .approved))
        try inbox.publishDemoDecision(packet, status: .denied)
        let decision = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(packet.nonce + ".decision"))) as! [String: Any]
        XCTAssertEqual(decision["status"] as? String, "denied")
        XCTAssertEqual(decision["mode"] as? String, "demo")
        XCTAssertEqual(decision["nonce"] as? String, packet.nonce)
    }
}
