import Foundation
import Darwin

/// Owner-only, bounded packets and per-delivery acknowledgments. A receipt means
/// queue acceptance in this mode, never human approval or permission to release.
public struct RequestInbox {
    public let directory: URL
    public let mode: String
    public init(directory: URL, mode: String) { self.directory = directory; self.mode = mode }

    /// Only the synthetic runner consumes this. Live release always uses OpenBao.
    public func publishDemoDecision(_ packet: RequestPacket, status: RequestStatus) throws {
        guard mode == "demo", packet.mode == "demo", [.approved, .denied, .expired].contains(status) else {
            throw ApprovalError.invalidHandoff
        }
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { throw ApprovalError.unavailable }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw ApprovalError.invalidHandoff }
        let state = status == .approved ? "approved" : (status == .denied ? "denied" : "expired")
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "accessor": packet.accessor,
            "nonce": packet.nonce, "mode": "demo", "status": state])
        let temporary = packet.nonce + ".decision-pending"
        let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ApprovalError.unavailable }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard written == data.count && renameat(folder, temporary, folder, packet.nonce + ".decision") == 0 else {
            unlinkat(folder, temporary, 0); throw ApprovalError.unavailable
        }
    }

    public func drain(accept: (RequestPacket) -> Bool) throws {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { throw ApprovalError.unavailable }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              let stream = fdopendir(dup(folder)) else { throw ApprovalError.invalidHandoff }
        defer { closedir(stream) }
        var scanned = 0
        while let entry = readdir(stream), scanned < 1000 {
            scanned += 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            guard name.hasSuffix(".request"),
                  let nonce = try? Handoff.validateUUID(String(name.dropLast(8))) else { continue }
            let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard file >= 0 else { continue }
            var st = stat()
            guard fstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_uid == getuid(), st.st_mode & 0o077 == 0,
                  st.st_size > 0, st.st_size <= 8192 else { close(file); continue }
            var bytes = [UInt8](repeating: 0, count: 8193)
            let count = read(file, &bytes, bytes.count)
            close(file)
            guard count > 0, count <= 8192 else { continue }
            let data = Data(bytes.prefix(count))
            // Only bounded display context may include an unverified credential path.
            // No authoritative identity, endpoint, token or operation claims.
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys) == Set(["version", "accessor", "nonce", "mode", "context"]),
                  let context = object["context"] as? [String: Any],
                  Set(context.keys) == Set(["reason", "field", "command", "directory"]) ||
                    Set(context.keys) == Set(["reason", "field", "command", "directory", "credentialPath"]),
                  context["credentialPath"] == nil || context["credentialPath"] is String,
                  let packet = try? JSONDecoder().decode(RequestPacket.self, from: data),
                  packet.nonce == nonce, (try? packet.validate(mode: mode)) != nil else {
                // Invalid packets never reach the UI and never acknowledge.
                continue
            }
            let accepted = accept(packet)
            let receipt: [String: Any] = ["version": 1, "accessor": packet.accessor,
                "nonce": nonce, "mode": mode, "status": accepted ? "received" : "rejected"]
            let ack = try JSONSerialization.data(withJSONObject: receipt)
            let fd = openat(folder, nonce + ".ack-pending", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { continue }
            let written = ack.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            close(fd)
            if written == ack.count && renameat(folder, nonce + ".ack-pending", folder, nonce + ".receipt") == 0 {
                unlinkat(folder, name, 0)
            } else { unlinkat(folder, nonce + ".ack-pending", 0) }
        }
    }
}
