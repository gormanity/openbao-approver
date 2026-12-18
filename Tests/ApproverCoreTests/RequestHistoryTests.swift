import XCTest
@testable import ApproverCore

final class RequestHistoryTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var history: RequestHistory { RequestHistory(base: root) }
    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testRestartAndRedaction() throws {
        var request = try ApprovalRequest(accessor: UUID().uuidString)
        request.context = try RequestContext(reason: "EXCLUDED", field: "EXCLUDED", command: "EXCLUDED",
                                             directory: "/EXCLUDED", credentialPath: "kv/data/approval/operator/test")
        try history.save(HistoryEntry(request))
        let initial = try XCTUnwrap(history.load().entries.first)
        XCTAssertEqual(initial.outcome, .interrupted)
        XCTAssertEqual(initial.preview, request.context?.credentialPath)
        let file = root.appendingPathComponent("history-v1/\(request.id).json")
        XCTAssertFalse(try String(contentsOf: file).contains("EXCLUDED"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        try request.reviewed(Metadata(path: "kv/data/approval/operator/test", operation: "read",
                                      entityID: UUID().uuidString, entityName: "Fixture", approved: true))
        try history.save(HistoryEntry(request))
        let restored = try history.load()
        XCTAssertEqual(restored.entries.count, 1)
        XCTAssertEqual(restored.entries.first?.outcome, .approved)
        XCTAssertEqual(restored.entries.first?.metadata, request.metadata)
        XCTAssertFalse(restored.skipped)
    }

    func testLegacyDenialAndDuplicate() throws {
        let key = "aBcDeFgHiJkLmNoPqRsTuVwX"
        let cancelled = root.appendingPathComponent("cancelled")
        try FileManager.default.createDirectory(at: cancelled, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let file = cancelled.appendingPathComponent(try Handoff.receiptName(key))
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data("denied\n".utf8),
                                                     attributes: [.posixPermissions: 0o600]))
        let entry = try XCTUnwrap(history.load().entries.first)
        XCTAssertTrue(entry.legacyReceipt)
        XCTAssertEqual(entry.id, key)
        var request = try ApprovalRequest(accessor: key)
        request.deny()
        try history.save(HistoryEntry(request))
        let restored = try history.load().entries
        XCTAssertEqual(restored.count, 1)
        XCTAssertFalse(restored[0].legacyReceipt)
        XCTAssertEqual(restored[0].outcome, .denied)
        try history.forget(key)
        XCTAssertTrue(try history.load().entries.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), Data("denied\n".utf8))
    }

    func testCorruptionAndSymlinksCannotReplaceValidHistory() throws {
        var request = try ApprovalRequest(accessor: UUID().uuidString, lifetime: 0)
        request.tick()
        try history.save(HistoryEntry(request))
        let folder = root.appendingPathComponent("history-v1")
        try Data("invalid".utf8).write(to: folder.appendingPathComponent("bad.json"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.json"),
                                                   withDestinationURL: folder.appendingPathComponent("\(request.id).json"))
        let restored = try history.load()
        XCTAssertTrue(restored.skipped)
        XCTAssertEqual(restored.entries.map(\.outcome), [.expired])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try history.load())
        XCTAssertThrowsError(try history.save(HistoryEntry(request)))
    }

    func testSearchFilterClearAndReplayMarker() throws {
        var request = try ApprovalRequest(accessor: UUID().uuidString)
        request.context = try RequestContext(reason: "Private reason", field: "value", command: "fixture", directory: "/tmp",
                                             credentialPath: "kv/data/approval/operator/Test")
        XCTAssertTrue(HistoryFilter.waiting.matches(request, search: "test"))
        XCTAssertFalse(HistoryFilter.all.matches(request, search: "Private reason"))
        request.deny()
        let entry = HistoryEntry(request)
        XCTAssertTrue(HistoryFilter.denied.matches(entry, search: request.id))
        XCTAssertFalse(HistoryFilter.waiting.matches(entry, search: ""))
        XCTAssertFalse(HistoryFilter.approved.matches(entry, search: ""))
        try history.save(entry)
        try history.forget(entry.id)
        XCTAssertTrue(try history.load().entries.isEmpty)
        XCTAssertTrue(try history.wasRemoved(entry.id))
        XCTAssertThrowsError(try history.forget("../cancelled"))
    }
}
