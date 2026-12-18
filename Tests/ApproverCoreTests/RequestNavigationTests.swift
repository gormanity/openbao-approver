import XCTest
@testable import ApproverCore

final class RequestNavigationTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1000)
    func request(_ status: RequestStatus, lifetime: TimeInterval = 300) throws -> ApprovalRequest {
        var item = try ApprovalRequest(accessor: UUID().uuidString, now: now, lifetime: lifetime)
        item.status = status
        return item
    }
    func testReopeningApprovedSelectionOpensRemainingPendingRequest() throws {
        let approved = try request(.approved)
        let offline = try request(.offline)
        let pending = try request(.pending)
        XCTAssertEqual([approved, offline, pending].waitingSelection(preferred: approved.id, now: now), pending.id)
        XCTAssertEqual([approved, offline, pending].waitingSelection(preferred: offline.id, now: now), offline.id)
    }
    func testLastResolvedRequestOpensEmptyStateAndExpiredPendingIsSkipped() throws {
        let approved = try request(.approved)
        let denied = try request(.denied)
        let expired = try request(.pending, lifetime: 0)
        XCTAssertNil([approved, denied, expired].waitingSelection(preferred: approved.id, now: now))
        let unreviewed = try request(.awaitingReview)
        XCTAssertEqual([approved, denied, expired, unreviewed].waitingSelection(preferred: denied.id, now: now), unreviewed.id)
    }
}
