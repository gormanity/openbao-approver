import Foundation
import ApproverCore

struct TransportReply: Decodable { let ok: Bool; let metadata: Metadata?; let error: String?; let warning: String? }
struct WorkerPayload: Encodable { let namespace: String?; let action: String; let accessor: String; let password: String; let expected: Metadata?; let deadline: Double }
struct LiveTransport {
    static func perform(action: String, request: ApprovalRequest, password: String) async throws -> TransportReply {
        guard let resource = Bundle.main.resourceURL else { throw PrivateError.transport }
        let payload = WorkerPayload(namespace: ProjectScope.namespace(for: request.context?.credentialPath), action: action, accessor: request.accessor, password: password, expected: action == "approve" ? request.metadata : nil, deadline: request.deadline.timeIntervalSince1970)
        let input = try JSONEncoder().encode(payload)
        return try await Task.detached {
            let process = Process(); let stdin = Pipe(); let stdout = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", "-B", resource.appendingPathComponent("transport.py").path]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
            process.standardInput = stdin; process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            try stdin.fileHandleForWriting.write(contentsOf: input)
            try stdin.fileHandleForWriting.close()
            let output = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, output.count <= 65536 else { throw PrivateError.transport }
            return try JSONDecoder().decode(TransportReply.self, from: output)
        }.value
    }
}
