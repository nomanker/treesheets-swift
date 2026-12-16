import CryptoKit
import Darwin
import Foundation

/// Lightweight Unix domain socket single-instance IPC coordinator matching C++ TreeSheets
/// `IPCServer` + `TSApp::ForwardToRunningInstance()` (`upstream/src/tsapp.h:5-15, 74-93`).
///
/// Scoped by `userDataDirectory` (`<userDataDirectory>/treesheets-ipc.sock`) so isolated
/// (`-i` / `--isolated`), `--headless`, and parallel test launches never collide with a live
/// user `TreeSheets.app` instance.
@MainActor
final class SingleInstanceIPCController {
    nonisolated static let socketFileName = "treesheets-ipc.sock"

    private let userDataDirectory: URL
    private let ipcQueue = DispatchQueue(label: "org.treesheets.swift.single-instance-ipc", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead? = nil
    private(set) var boundSocketPath: String? = nil

    init(userDataDirectory: URL) {
        self.userDataDirectory = userDataDirectory
    }

    /// Computes the deterministic Unix domain socket path for `userDataDirectory`.
    /// Uses `<userDataDirectory>/treesheets-ipc.sock` whenever it fits inside `sockaddr_un.sun_path`
    /// (104 bytes on macOS), falling back to a SHA-256 scoped path in `/tmp/` only if the directory
    /// path exceeds kernel `sun_path` capacity.
    nonisolated static func socketPath(for userDataDirectory: URL) -> String {
        let preferred = userDataDirectory.appendingPathComponent(socketFileName).path
        let maxSunLen = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        if preferred.utf8CString.count <= maxSunLen {
            return preferred
        }
        let canonical = userDataDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let digest = SHA256.hash(data: Data(canonical.utf8))
        let hexPrefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "/tmp/treesheets-ipc-\(hexPrefix).sock"
    }

    /// Populates `sockaddr_un` for `path`, returning `nil` if the path exceeds `sun_path`.
    nonisolated private static func makeUnixAddress(path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathUTF8 = Array(path.utf8CString)
        let maxSunLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathUTF8.count <= maxSunLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxSunLen) { dst in
                for (idx, ch) in pathUTF8.enumerated() {
                    dst[idx] = ch
                }
            }
        }
        return addr
    }

    /// Attempts to connect to an already-listening primary instance at `socketPath(for: userDataDirectory)`
    /// and forward either the requested `files` (one per line) or `"*"` (toggle window visibility).
    /// Returns `true` iff a live instance accepted the forwarded request (`upstream/src/tsapp.h:74-83`).
    nonisolated static func forwardToRunningInstanceIfNeeded(
        files: [URL],
        userDataDirectory: URL
    ) -> Bool {
        let endpoint = socketPath(for: userDataDirectory)
        guard var addr = makeUnixAddress(path: endpoint) else { return false }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRC == 0 else {
            return false
        }

        let payloadString: String
        if files.isEmpty {
            payloadString = "*\n"
        } else {
            payloadString = files.map { $0.standardizedFileURL.path }.joined(separator: "\n") + "\n"
        }
        let payload = Data(payloadString.utf8)

        let writeOK: Bool = payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.write(fd, base.advanced(by: sent), payload.count - sent)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard writeOK else { return false }

        _ = Darwin.shutdown(fd, SHUT_WR)

        // Wait briefly for the primary instance's `"OK\n"` acknowledgement (or clean close)
        // so the forwarding process does not exit before the server drains the payload.
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if Darwin.poll(&pfd, 1, 500) > 0 {
            var ack = [UInt8](repeating: 0, count: 16)
            _ = Darwin.read(fd, &ack, ack.count)
        }
        return true
    }

    /// Probes whether another live process is currently accepting connections on `endpoint`.
    /// Sends zero bytes so any live primary instance treats the probe as a harmless no-op.
    nonisolated private static func isLiveListener(at endpoint: String) -> Bool {
        guard var addr = makeUnixAddress(path: endpoint) else { return false }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return rc == 0
    }

    /// Starts listening on `<userDataDirectory>/treesheets-ipc.sock`.
    /// Gracefully unlinks stale sockets left behind by crashed prior processes.
    /// Returns `true` if listening started (or was already active).
    @discardableResult
    func startListening(
        onToggleShown: @escaping @MainActor () -> Void,
        onOpenFiles: @escaping @MainActor ([URL]) -> Void
    ) -> Bool {
        if listenFD >= 0 {
            return true
        }

        try? FileManager.default.createDirectory(at: userDataDirectory, withIntermediateDirectories: true)

        let endpoint = Self.socketPath(for: userDataDirectory)
        guard var addr = Self.makeUnixAddress(path: endpoint) else { return false }

        var st = stat()
        if lstat(endpoint, &st) == 0 {
            if Self.isLiveListener(at: endpoint) {
                return false
            }
            // Stale socket or leftover file from a crashed prior process: recover cleanly.
            _ = Darwin.unlink(endpoint)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            Darwin.close(fd)
            return false
        }

        _ = chmod(endpoint, mode_t(0o600))
        guard Darwin.listen(fd, SOMAXCONN) == 0 else {
            Darwin.close(fd)
            _ = Darwin.unlink(endpoint)
            return false
        }

        self.listenFD = fd
        self.boundSocketPath = endpoint

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ipcQueue)
        source.setEventHandler {
            while true {
                var clientAddr = sockaddr_un()
                var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.accept(fd, saPtr, &clientLen)
                    }
                }
                if clientFD < 0 { break }
                Self.handleAcceptedClient(
                    clientFD: clientFD,
                    onToggleShown: onToggleShown,
                    onOpenFiles: onOpenFiles
                )
            }
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.acceptSource = source
        source.resume()
        return true
    }

    nonisolated private static func handleAcceptedClient(
        clientFD: Int32,
        onToggleShown: @escaping @MainActor () -> Void,
        onOpenFiles: @escaping @MainActor ([URL]) -> Void
    ) {
        defer { Darwin.close(clientFD) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let maxBytes = 64 * 1024

        while buffer.count < maxBytes {
            var pfd = pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0)
            let prc = Darwin.poll(&pfd, 1, 500)
            if prc <= 0 {
                break
            }
            let n = Darwin.read(clientFD, &chunk, min(chunk.count, maxBytes - buffer.count))
            if n > 0 {
                buffer.append(chunk, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }

        // Zero-byte probe connection: ignore cleanly.
        guard !buffer.isEmpty else { return }

        let ack = Data("OK\n".utf8)
        _ = ack.withUnsafeBytes { rawBuf in
            rawBuf.baseAddress.map { Darwin.write(clientFD, $0, ack.count) }
        }

        guard let text = String(data: buffer, encoding: .utf8) else { return }
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }

        let filePaths = lines.filter { $0 != "*" }
        if filePaths.isEmpty {
            Task { @MainActor in
                onToggleShown()
            }
        } else {
            let urls = filePaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
            Task { @MainActor in
                onOpenFiles(urls)
            }
        }
    }

    func stop() {
        let sock = boundSocketPath
        boundSocketPath = nil

        if let src = acceptSource {
            acceptSource = nil
            src.cancel()
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
        }
        listenFD = -1

        if let sock {
            _ = Darwin.unlink(sock)
        }
    }
}
