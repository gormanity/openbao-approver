import XCTest
import ApproverCore

final class ReviewerImportTests: XCTestCase {
    func testProjectOnly() throws {
        let value = String(repeating: "x", count: 48)
        func parse(_ name: String, _ user: String = "approver", _ password: String? = nil) throws -> ReviewerImport? {
            ReviewerImport(try JSONEncoder().encode(["namespace": name, "username": user, "password": password ?? value]))
        }
        XCTAssertEqual(try parse("example")?.namespace, "example")
        for bad in ["root", "", "sys", "a/b", "a\n", "../x"] { XCTAssertNil(try parse(bad)) }
        XCTAssertNil(try parse("example", "owner"))
        XCTAssertNil(try parse("example", "approver", value + "\n"))
        XCTAssertNil(ReviewerImport(Data(repeating: 32, count: 513)))
    }
}
