import Foundation

public extension Array where Element == ApprovalRequest {
    /// Reopening the approval surface prioritizes requests that still need action.
    /// Completed requests remain available in history, but are never the default.
    func waitingSelection(preferred: String?, now: Date = Date()) -> String? {
        let waiting = filter { !$0.terminal && $0.deadline > now }
        if let current = waiting.first(where: { $0.id == preferred }) { return current.id }
        return (waiting.first(where: { $0.status == .pending }) ?? waiting.first)?.id
    }
}
