import Foundation

public extension ApprovalRequest {
    /// Concise verified identity/service text. No agent identity is inferred from
    /// a shared workload entity, and request TTL is not called password lifetime.
    var bubbleSummary: String {
        guard let metadata else { return "An agent is requesting credential access." }
        let service = metadata.path.split(separator: "/").last.map(String.init) ?? metadata.path
        let displayService = service.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        switch status {
        case .approved: return "Access to \(displayService) was approved."
        case .denied: return "The request for \(displayService) was denied locally."
        case .expired: return "The request for \(displayService) has expired locally."
        default: return "\(metadata.entityName) requests access to \(displayService)."
        }
    }
}
