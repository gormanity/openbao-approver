import XCTest
@testable import ApproverCore
final class RequestTests: XCTestCase {
    let accessor = "0ad21b78-e9bb-64fa-88b8-1e38db217bde"
    func testOpaqueAccessorPreservesCaseWithoutBroadeningNonceOrEntityIDs() throws {
        let key = "AbCdEfGhIjKlMnOpQrStUvWx"
        XCTAssertEqual(try Handoff.validate(key), key)
        XCTAssertEqual(try Handoff(url: URL(string: "openbao-approver://request?accessor=\(key)")!).accessor, key)
        XCTAssertThrowsError(try Handoff.validateUUID(key))
        XCTAssertEqual(try Handoff.receiptName(key), "opaque-4162436445664768496a4b6c4d6e4f705172537455765778")
        XCTAssertNotEqual(try Handoff.receiptName(key), try Handoff.receiptName(key.lowercased()))
        let context = try RequestContext(reason: "Synthetic", field: "password", command: "false", directory: "/tmp")
        XCTAssertThrowsError(try RequestPacket(accessor: key, nonce: key, mode: "live", context: context))
        XCTAssertThrowsError(try Metadata(path: "kv/data/approval/operator/test", operation: "read", entityID: key, entityName: "Agent"))
        for bad in [String(repeating: "a", count: 23), String(repeating: "a", count: 25), "AbCdEfGhIjKlMnOpQrStUvW/", "AbCdEfGhIjKlMnOpQrStUvWé"] {
            XCTAssertThrowsError(try Handoff.validate(bad))
        }
    }
    func metadata(_ path: String = "kv/data/approval/operator/synthetic") throws -> Metadata { try Metadata(path: path, operation: "read", entityID: "c8b6e404-de4b-50a4-2917-715ff8beec8e", entityName: "Synthetic agent") }
    func testProjectScopeAndAccessor() throws {
        let key = String(repeating: "Ab", count: 12) + ".Abc123"
        XCTAssertEqual(try Handoff.validate(key), key)
        XCTAssertNotEqual(try Handoff.receiptName(key), try Handoff.receiptName(key.lowercased()))
        XCTAssertThrowsError(try Handoff.validate(key + "x"))
        XCTAssertThrowsError(try Handoff.validateUUID(key))
        let suffix = "/secrets/data/approval/operator/test"
        var request = try ApprovalRequest(accessor: key)
        request.context = try RequestContext(reason: "Test", field: "value", command: "true",
                                             directory: "/tmp", credentialPath: "project-one" + suffix)
        XCTAssertEqual(ProjectScope.namespace(for: request.credentialPathForDisplay), "project-one")
        let other = try Metadata(path: "project-two" + suffix, operation: "read",
                                 entityID: accessor + ".Abc123", entityName: "Test")
        XCTAssertThrowsError(try request.reviewed(other))
        XCTAssertTrue(request.credentialPathMismatch)
        for invalid in ["root", "sys", "auth", "kv", "a/b", "..", "a%2fb", "foo?", ""] {
            XCTAssertThrowsError(try metadata(invalid + suffix))
        }
    }

    func testHandoffRejectsFabrication() throws {
        XCTAssertEqual(try Handoff(url: URL(string: "openbao-approver://request?accessor=\(accessor)")!).accessor, accessor)
        for extra in ["&path=kv/data/owner-only/test", "&token=secret", "&endpoint=https://evil.test", "&accessor=\(accessor)", "#secret"] {
            XCTAssertThrowsError(try Handoff(url: URL(string: "openbao-approver://request?accessor=\(accessor)\(extra)")!))
        }
        for bad in ["../../a", "s.token", "", "$(whoami)", "00000000-0000-0000-0000-0000000000000"] { XCTAssertThrowsError(try Handoff.validate(bad)) }
    }
    func testLifecycleRecheckAndExpiry() throws {
        let now = Date(timeIntervalSince1970: 1000)
        var request = try ApprovalRequest(accessor: accessor, now: now)
        try request.reviewed(metadata(), now: now)
        try request.checkApproval(metadata(), now: now)
        XCTAssertThrowsError(try request.checkApproval(metadata("kv/data/approval/operator/changed"), now: now))
        XCTAssertThrowsError(try request.checkApproval(metadata(), now: now.addingTimeInterval(300)))
        request.tick(now: now.addingTimeInterval(300)); XCTAssertEqual(request.status, .expired)
    }
    func testServerPathReplacesPreviewAndMismatchCannotBeApproved() throws {
        var request = try ApprovalRequest(accessor: accessor)
        request.context = try RequestContext(reason: "Check", field: "password", command: "false", directory: "/tmp", credentialPath: "kv/data/approval/operator/synthetic")
        XCTAssertNil(request.metadata)
        try request.reviewed(metadata())
        XCTAssertEqual(request.status, .pending)
        try request.checkApproval(metadata())
        let different = try metadata("kv/data/approval/operator/different")
        XCTAssertThrowsError(try request.reviewed(different))
        XCTAssertEqual(request.credentialPathForDisplay, different.path)
        XCTAssertTrue(request.credentialPathMismatch)
        XCTAssertEqual(request.status, .changed)
        XCTAssertThrowsError(try request.checkApproval(different))
    }
    func testDenyCannotBeRevived() throws {
        var request = try ApprovalRequest(accessor: accessor)
        request.deny(); XCTAssertEqual(request.status, .denied)
        XCTAssertThrowsError(try request.reviewed(metadata()))
        XCTAssertThrowsError(try request.checkApproval(metadata()))
    }
    func testInvalidServerMetadataFailsClosed() {
        XCTAssertThrowsError(try Metadata(path: "kv/data/owner-only/test", operation: "read", entityID: accessor, entityName: "Agent"))
        XCTAssertThrowsError(try Metadata(path: "kv/data/approval/operator/test", operation: "delete", entityID: accessor, entityName: "Agent"))
        XCTAssertThrowsError(try Metadata(path: "kv/data/approval/../test", operation: "read", entityID: accessor, entityName: "Agent"))
        XCTAssertThrowsError(try Metadata(path: "kv/data/approval/operator/test", operation: "read", entityID: accessor, entityName: "Agent\nFake"))
    }
    func testApprovedServerStateIsTerminal() throws {
        var request = try ApprovalRequest(accessor: accessor)
        try request.reviewed(Metadata(path: "kv/data/approval/operator/test", operation: "read", entityID: accessor, entityName: "Agent", approved: true))
        request.tick(now: Date.distantFuture); request.deny(); XCTAssertEqual(request.status, .approved)
    }
    func testBubbleUsesOnlyReviewedIdentityAndService() throws {
        var request = try ApprovalRequest(accessor: accessor)
        XCTAssertEqual(request.bubbleSummary, "An agent is requesting credential access.")
        try request.reviewed(Metadata(path: "kv/data/approval/operator/example-service", operation: "read", entityID: accessor, entityName: "Verified requester"))
        XCTAssertEqual(request.bubbleSummary, "Verified requester requests access to example service.")
        XCTAssertFalse(request.bubbleSummary.contains("minutes"))
        request.deny()
        XCTAssertEqual(request.bubbleSummary, "The request for example service was denied locally.")
    }

}
