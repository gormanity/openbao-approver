import XCTest
@testable import ApproverCore

final class DemoInboxTests: XCTestCase {
    func testOnlyEmptyPrivateAccessorFilesAreAcceptedAndAcknowledged() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let good = UUID().uuidString.lowercased()
        let nonempty = UUID().uuidString.lowercased()
        let publicFile = UUID().uuidString.lowercased()
        let link = UUID().uuidString.lowercased()
        for (key, data, mode) in [(good, Data(), 0o600), (nonempty, Data("fabricated metadata".utf8), 0o600), (publicFile, Data(), 0o644)] {
            XCTAssertTrue(FileManager.default.createFile(atPath: directory.appendingPathComponent(key + ".request").path, contents: data, attributes: [.posixPermissions: mode]))
        }
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent(link + ".request").path, withDestinationPath: directory.appendingPathComponent(good + ".request").path)
        var seen: [String] = []
        let inbox = DemoInbox(directory: directory)
        try inbox.drain { seen.append(try! Handoff(url: $0).accessor); return true }
        XCTAssertEqual(seen, [good])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(good + ".accepted").path))
        try inbox.drain { _ in XCTFail("Accepted request must not be replayed"); return true }
    }

    func testRefusalDoesNotAcknowledgeAndUnsafeDirectoryFailsClosed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = UUID().uuidString.lowercased()
        let request = directory.appendingPathComponent(key + ".request")
        XCTAssertTrue(FileManager.default.createFile(atPath: request.path, contents: Data(), attributes: [.posixPermissions: 0o600]))
        let inbox = DemoInbox(directory: directory)
        try inbox.drain { _ in false }
        XCTAssertTrue(FileManager.default.fileExists(atPath: request.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try inbox.drain { _ in XCTFail("Unsafe directory must not be read"); return true })
    }
}
