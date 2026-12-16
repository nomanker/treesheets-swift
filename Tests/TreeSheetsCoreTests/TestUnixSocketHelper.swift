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

    /// PID-wrap-safe Agent endpoint discovery for multi-process E2E tests.
    /// Strictly waits for `endpointMarker` to be created and contain a non-empty socket path
    /// written by the newly spawned child process (never falling back to an unverified
    /// `/tmp/TreeSheets-agent-<user>-<pid>.sock` from a recycled PID), then verifies both
    /// `socketPath` and a valid 32-hex `socketPath + ".token"` exist.
    static func waitForAgentEndpoint(
        process: Process,
        endpointMarker: URL,
        timeout: TimeInterval = 10.0,
        pollDelayMicroseconds: useconds_t = 25_000
    ) throws -> (socketPath: String, token: String) {
        let deadline = Date().addingTimeInterval(timeout)
        let fm = FileManager.default
        var lastSeenSocketPath: String? = nil

        while Date() < deadline {
            if !process.isRunning {
                let reason = process.terminationReason == .uncaughtSignal ? "signal" : "status"
                throw NSError(
                    domain: "AgentEndpointDiscovery",
                    code: Int(process.terminationStatus),
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Child process exited prematurely (\(reason) \(process.terminationStatus)) before writing agent endpoint marker \(endpointMarker.path)"
                    ]
                )
            }

            if let written = try? String(contentsOf: endpointMarker, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !written.isEmpty {
                lastSeenSocketPath = written
                let tokPath = written + ".token"
                if fm.fileExists(atPath: written),
                   let tok = try? String(contentsOfFile: tokPath, encoding: .utf8)
                       .trimmingCharacters(in: .whitespacesAndNewlines),
                   tok.count == 32,
                   tok.allSatisfy(\.isHexDigit) {
                    return (socketPath: written, token: tok)
                }
            }

            usleep(pollDelayMicroseconds)
        }

        if let sock = lastSeenSocketPath {
            throw NSError(
                domain: "AgentEndpointDiscovery",
                code: -11,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Timed out after \(timeout)s waiting for agent socket '\(sock)' and 32-hex token '\(sock).token' (marker: \(endpointMarker.path))"
                ]
            )
        }
        throw NSError(
            domain: "AgentEndpointDiscovery",
            code: -10,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Timed out after \(timeout)s waiting for child process (pid \(process.processIdentifier)) to write agent endpoint marker \(endpointMarker.path)"
            ]
        )
    }
}
