import Darwin
import Foundation

/// Shared Unix-domain stream socket connector for multi-process E2E tests.
/// Retries transient startup/backlog errors (`ECONNREFUSED`, `ENOENT`, `EAGAIN`, `EINTR`)
/// for up to `timeout` seconds, creating a fresh socket file descriptor on every attempt.
enum TestUnixSocketHelper {
    static func connectUnixStream(
        socketPath: String,
        timeout: TimeInterval = 0.25,
        retryDelayMicroseconds: useconds_t = 10_000,
        errorDomain: String = "AgentClient"
    ) throws -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                for (idx, b) in pathBytes.enumerated() where idx < cap {
                    dst[idx] = b
                }
            }
        }

        let connectDeadline = Date().addingTimeInterval(timeout)
        var lastConnectErrno: Int32 = 0
        while true {
            let attemptFD = socket(AF_UNIX, SOCK_STREAM, 0)
            guard attemptFD >= 0 else {
                throw NSError(
                    domain: errorDomain,
                    code: Int(errno),
                    userInfo: [NSLocalizedDescriptionKey: "socket() failed"]
                )
            }
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.connect(attemptFD, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if rc == 0 {
                return attemptFD
            }
            lastConnectErrno = errno
            Darwin.close(attemptFD)
            let isTransient = (
                lastConnectErrno == ECONNREFUSED
                || lastConnectErrno == ENOENT
                || lastConnectErrno == EAGAIN
                || lastConnectErrno == EINTR
            )
            if isTransient && Date() < connectDeadline {
                usleep(retryDelayMicroseconds)
                continue
            }
            throw NSError(
                domain: errorDomain,
                code: Int(lastConnectErrno),
                userInfo: [NSLocalizedDescriptionKey: "connect(\(socketPath)) failed (errno \(lastConnectErrno))"]
            )
        }
    }
}
