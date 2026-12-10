// SPDX-License-Identifier: GPL-3.0-only
//
//  RecognizeMeCommandIPC.swift
//  RecognizeMeShared
//
//  Authenticated local Unix Domain Socket control channel between `RecognizeMe.prefPane`
//  (hosted in Apple's System Settings legacyLoader XPC service) and `RecognizeMe.app`:
//    - Socket resides in a `0700` user directory with `0600` permissions.
//    - Every incoming connection is authenticated via kernel `LOCAL_PEERCRED` (same UID)
//      and `LOCAL_PEERTOKEN` (`audit_token_t` -> `SecCodeCopyGuestWithAttributes`), accepting
//      only Apple-signed System Settings host processes or `RecognizeMe.app` itself.
//    - Rejects unauthenticated local processes and sandboxed callers fail-closed.
//

import Darwin
import Foundation
import os
@preconcurrency import Security
import Synchronization

nonisolated struct RecognizeMeIPCEnvelope: Codable, Sendable {
    let command: String
    let extra: [String: String]
}

nonisolated enum RecognizeMeCommandSocket {
    /// Resolves the canonical cross-process Unix socket path (`< 104` bytes for `sockaddr_un.sun_path`).
    /// Avoids `temporaryDirectory` (`$TMPDIR`), which can differ between `RecognizeMe.app` and
    /// System Settings' `legacyLoader` XPC host.
    static func socketURL() -> URL {
        let preferred = RecognizeMeSharedPaths.applicationSupportDirectory
            .appendingPathComponent("agent.sock")
        if preferred.path.utf8.count < 100 {
            return preferred
        }
        let cachesShort = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/rm.sock")
        if cachesShort.path.utf8.count < 100 {
            return cachesShort
        }
        return URL(fileURLWithPath: "/tmp/rm-\(geteuid())", isDirectory: true)
            .appendingPathComponent("a.sock")
    }

    /// Confirms that the socket's parent directory is a real directory (not a symlink) owned by `geteuid()`.
    static func isTrustedSocketDirectory(_ dir: URL) -> Bool {
        var st = stat()
        guard lstat(dir.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == geteuid()
    }

    static func makeUnixAddress(path: String) -> (sockaddr_un, socklen_t)? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard !utf8.isEmpty, utf8.count < maxLen,
              let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) else {
            return nil
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                dst.initialize(repeating: 0, count: maxLen)
                for i in 0..<utf8.count {
                    dst[i] = utf8[i]
                }
            }
        }
        return (addr, socklen_t(pathOffset + utf8.count + 1))
    }

    static func configureTimeouts(fd: Int32, seconds: TimeInterval) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let clamped = max(0.2, seconds)
        let whole = Int(clamped)
        let micros = Int32((clamped - Double(whole)) * 1_000_000.0)
        var tv = timeval(tv_sec: whole, tv_usec: micros)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
}

// MARK: - Peer Code-Signature Verifier (Kernel Audit Token)

private nonisolated enum RecognizeMeIPCPeerVerifier {
    private static let logger = Logger(subsystem: "ryo.RecognizeMe", category: "CommandIPC")

    /// Apple-signed System Settings / PreferencePanes host processes that load `RecognizeMe.prefPane`.
    nonisolated(unsafe) private static let appleSettingsHostRequirement: SecRequirement? = {
        let expr = """
        anchor apple and (
            identifier "com.apple.systempreferences.legacyLoader.arm64" or
            identifier "com.apple.systempreferences.legacyLoader.x86_64" or
            identifier "com.apple.systempreferences" or
            identifier "com.apple.systempreferences.LegacySettingsExtension"
        )
        """ as CFString
        var req: SecRequirement?
        guard SecRequirementCreateWithString(expr, [], &req) == errSecSuccess else {
            return nil
        }
        return req
    }()

    /// Designated requirement of the running `RecognizeMe.app` binary itself.
    nonisolated(unsafe) private static let selfDesignatedRequirement: SecRequirement? = {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else {
            return nil
        }
        var selfStaticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &selfStaticCode) == errSecSuccess, let selfStaticCode else {
            return nil
        }
        var req: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(selfStaticCode, [], &req) == errSecSuccess else {
            return nil
        }
        return req
    }()

    static func isAuthorizedPeer(clientFD: Int32) -> Bool {
        // 1. Verify kernel-reported effective UID matches current user.
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) == 0,
              cred.cr_uid == geteuid() else {
            logger.warning("Rejected IPC peer: UID mismatch or LOCAL_PEERCRED failed.")
            return false
        }

        // 2. Fetch kernel-authenticated audit token (immune to PID reuse races).
        var auditToken = audit_token_t()
        var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERTOKEN, &auditToken, &tokenLen) == 0,
              tokenLen == socklen_t(MemoryLayout<audit_token_t>.size) else {
            logger.warning("Rejected IPC peer: LOCAL_PEERTOKEN unavailable.")
            return false
        }

        let tokenData = withUnsafeBytes(of: &auditToken) { Data($0) }
        let attrs: [CFString: Any] = [kSecGuestAttributeAudit: tokenData]
        var peerCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &peerCode) == errSecSuccess,
              let peerCode else {
            logger.warning("Rejected IPC peer: SecCodeCopyGuestWithAttributes failed.")
            return false
        }

        // 3. Accept Apple-signed System Settings hosts or RecognizeMe itself.
        if let appleReq = appleSettingsHostRequirement,
           SecCodeCheckValidity(peerCode, [], appleReq) == errSecSuccess {
            return true
        }
        if let selfReq = selfDesignatedRequirement,
           SecCodeCheckValidity(peerCode, [], selfReq) == errSecSuccess {
            return true
        }

        logger.warning("Rejected unauthorized IPC peer (code signature did not match System Settings host or RecognizeMe).")
        return false
    }
}

// MARK: - Authenticated Command Server (Owned by `RecognizeMe.app`)

nonisolated enum RecognizeMeIPCServerReply: Sendable {
    case ok
    case busy
    case err

    var wireLine: String {
        switch self {
        case .ok: return "ok\n"
        case .busy: return "busy\n"
        case .err: return "err\n"
        }
    }
}

nonisolated final class RecognizeMeCommandServer: Sendable {
    typealias CommandHandler = @Sendable (RecognizeMeIPCEnvelope) async -> Bool
    typealias CommandReplyHandler = @Sendable (RecognizeMeIPCEnvelope) async -> RecognizeMeIPCServerReply

    private struct ServerState: @unchecked Sendable {
        var acceptSource: DispatchSourceRead?
        var handler: CommandReplyHandler?
    }

    private static let logger = Logger(subsystem: "ryo.RecognizeMe", category: "CommandIPC")
    private static let maxPayloadBytes = 4096

    private let socketURL: URL
    private let acceptQueue = DispatchQueue(label: "ryo.RecognizeMe.ipc.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "ryo.RecognizeMe.ipc.client", qos: .userInitiated)
    private let state = Mutex<ServerState>(ServerState())

    init(socketURL: URL = RecognizeMeCommandSocket.socketURL()) {
        self.socketURL = socketURL
    }

    deinit {
        stop()
    }

    @discardableResult
    func start(handler: @escaping CommandHandler) -> Bool {
        startWithReply { envelope in
            await handler(envelope) ? .ok : .err
        }
    }

    @discardableResult
    func startWithReply(handler: @escaping CommandReplyHandler) -> Bool {
        stop()

        let dir = socketURL.deletingLastPathComponent()
        do {
            try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: dir)
        } catch {
            Self.logger.error("Failed to prepare IPC socket directory: \(error.localizedDescription, privacy: .public)")
            return false
        }
        guard RecognizeMeCommandSocket.isTrustedSocketDirectory(dir) else {
            Self.logger.error("Refusing to bind IPC socket inside untrusted directory: \(dir.path, privacy: .public)")
            return false
        }

        guard let (addr, addrLen) = RecognizeMeCommandSocket.makeUnixAddress(path: socketURL.path) else {
            Self.logger.error("IPC socket path exceeds sun_path limit.")
            return false
        }

        _ = unlink(socketURL.path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            Self.logger.error("socket(AF_UNIX) failed: errno=\(errno)")
            return false
        }

        var flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        flags = fcntl(fd, F_GETFD, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
        }

        var mutableAddr = addr
        let bindResult = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, addrLen)
            }
        }
        guard bindResult == 0 else {
            Self.logger.error("bind(\(self.socketURL.path, privacy: .public)) failed: errno=\(errno)")
            close(fd)
            return false
        }

        _ = chmod(socketURL.path, 0o600)

        var boundStat = stat()
        let hasBoundIdentity = (lstat(socketURL.path, &boundStat) == 0)
        let boundDev = boundStat.st_dev
        let boundIno = boundStat.st_ino

        guard listen(fd, 8) == 0 else {
            Self.logger.error("listen() failed: errno=\(errno)")
            close(fd)
            if hasBoundIdentity {
                var currentStat = stat()
                if lstat(socketURL.path, &currentStat) == 0,
                   currentStat.st_dev == boundDev,
                   currentStat.st_ino == boundIno {
                    _ = unlink(socketURL.path)
                }
            }
            return false
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.drainIncomingConnections(serverFD: fd)
        }
        let pathToUnlink = socketURL.path
        source.setCancelHandler {
            close(fd)
            // Only unlink if the socket file on disk still matches the exact inode we bound,
            // so a terminating older instance never deletes a newer instance's live socket.
            guard hasBoundIdentity else { return }
            var currentStat = stat()
            if lstat(pathToUnlink, &currentStat) == 0,
               currentStat.st_dev == boundDev,
               currentStat.st_ino == boundIno {
                _ = unlink(pathToUnlink)
            }
        }

        state.withLock { s in
            s.handler = handler
            s.acceptSource = source
        }
        source.resume()
        return true
    }

    func stop() {
        state.withLock { s in
            let sourceToCancel = s.acceptSource
            s.acceptSource = nil
            s.handler = nil
            sourceToCancel?.cancel()
        }
    }

    private func drainIncomingConnections(serverFD: Int32) {
        while true {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(serverFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    break
                }
                break
            }

            // Clear inherited O_NONBLOCK on accepted socket so bounded blocking read/write works cleanly.
            let cFlags = fcntl(clientFD, F_GETFL, 0)
            if cFlags >= 0 {
                _ = fcntl(clientFD, F_SETFL, cFlags & ~O_NONBLOCK)
            }
            let fdFlags = fcntl(clientFD, F_GETFD, 0)
            if fdFlags >= 0 {
                _ = fcntl(clientFD, F_SETFD, fdFlags | FD_CLOEXEC)
            }
            RecognizeMeCommandSocket.configureTimeouts(fd: clientFD, seconds: 2.0)

            let activeHandler = state.withLock { $0.handler }
            let replyQueue = clientQueue
            clientQueue.async {
                Self.handleClient(clientFD: clientFD, replyQueue: replyQueue, handler: activeHandler)
            }
        }
    }

    private static func handleClient(
        clientFD: Int32,
        replyQueue: DispatchQueue,
        handler: CommandReplyHandler?
    ) {
        guard RecognizeMeIPCPeerVerifier.isAuthorizedPeer(clientFD: clientFD) else {
            Self.writeReply("denied\n", to: clientFD)
            close(clientFD)
            return
        }

        guard let payload = Self.readBoundedLine(from: clientFD, maxBytes: maxPayloadBytes),
              let envelope = try? JSONDecoder().decode(RecognizeMeIPCEnvelope.self, from: payload),
              let handler else {
            Self.writeReply("err\n", to: clientFD)
            close(clientFD)
            return
        }

        Task.detached(priority: .userInitiated) {
            let reply = await handler(envelope)
            replyQueue.async {
                Self.writeReply(reply.wireLine, to: clientFD)
                close(clientFD)
            }
        }
    }

    private static func readBoundedLine(from fd: Int32, maxBytes: Int) -> Data? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 512)
        while data.count < maxBytes {
            let remaining = min(buf.count, maxBytes - data.count)
            let n = read(fd, &buf, remaining)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 {
                return nil
            }
            data.append(contentsOf: buf[0..<n])
            if let nlIndex = data.firstIndex(of: 0x0A) {
                return Data(data[..<nlIndex])
            }
        }
        return nil
    }

    private static func writeReply(_ text: String, to fd: Int32) {
        let bytes = Array(text.utf8)
        bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var written = 0
            while written < buf.count {
                let n = write(fd, base.advanced(by: written), buf.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if n == 0 { return }
                written += n
            }
        }
    }
}

// MARK: - Authenticated Command Client (Used by `RecognizeMe.prefPane`)

nonisolated enum RecognizeMeIPCResult: Equatable, Sendable {
    case ok
    case busy
    case connectionFailed
    case serverError
    case denied

    var isSuccess: Bool {
        self == .ok
    }

    var isRetryableConnectionFailure: Bool {
        self == .connectionFailed
    }
}

nonisolated enum RecognizeMeCommandClient {
    /// Sends a command synchronously over the local authenticated Unix socket and distinguishes
    /// transient transport/connection failures from explicit server `busy` / `err` / `denied` replies.
    @discardableResult
    static func sendSyncDetailed(
        command: String,
        extra: [String: String] = [:],
        timeoutSeconds: TimeInterval = 2.0,
        socketURL: URL = RecognizeMeCommandSocket.socketURL()
    ) -> RecognizeMeIPCResult {
        guard RecognizeMeCommandSocket.isTrustedSocketDirectory(socketURL.deletingLastPathComponent()),
              let (addr, addrLen) = RecognizeMeCommandSocket.makeUnixAddress(path: socketURL.path) else {
            return .connectionFailed
        }
        let envelope = RecognizeMeIPCEnvelope(command: command, extra: extra)
        guard var payload = try? JSONEncoder().encode(envelope) else {
            return .connectionFailed
        }
        payload.append(0x0A) // '\n'

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .connectionFailed }
        defer { close(fd) }

        let fdFlags = fcntl(fd, F_GETFD, 0)
        if fdFlags >= 0 {
            _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
        }
        RecognizeMeCommandSocket.configureTimeouts(fd: fd, seconds: timeoutSeconds)

        var mutableAddr = addr
        let connected = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, addrLen)
            }
        }
        guard connected == 0 else { return .connectionFailed }

        let wroteAll: Bool = payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var totalSent = 0
            while totalSent < rawBuf.count {
                let n = write(fd, base.advanced(by: totalSent), rawBuf.count - totalSent)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                totalSent += n
            }
            return true
        }
        guard wroteAll else { return .connectionFailed }

        var replyData = Data()
        var chunk = [UInt8](repeating: 0, count: 16)
        while replyData.count < 16 {
            let n = read(fd, &chunk, 16 - replyData.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            replyData.append(contentsOf: chunk[0..<n])
            if replyData.contains(0x0A) { break }
        }
        guard !replyData.isEmpty else { return .connectionFailed }
        let lineBytes = replyData.firstIndex(of: 0x0A).map { replyData[..<$0] } ?? replyData[...]
        switch String(decoding: lineBytes, as: UTF8.self) {
        case "ok":
            return .ok
        case "busy":
            return .busy
        case "denied":
            return .denied
        default:
            return .serverError
        }
    }

    /// Sends a command synchronously over the local authenticated Unix socket and waits for the server's reply.
    @discardableResult
    static func sendSync(
        command: String,
        extra: [String: String] = [:],
        timeoutSeconds: TimeInterval = 2.0,
        socketURL: URL = RecognizeMeCommandSocket.socketURL()
    ) -> Bool {
        sendSyncDetailed(
            command: command,
            extra: extra,
            timeoutSeconds: timeoutSeconds,
            socketURL: socketURL
        ).isSuccess
    }

    static func sendAsync(
        command: String,
        extra: [String: String] = [:],
        timeoutSeconds: TimeInterval = 2.0
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = sendSync(command: command, extra: extra, timeoutSeconds: timeoutSeconds)
        }
    }

    @discardableResult
    static func sendAndWaitDetailed(
        command: String,
        extra: [String: String] = [:],
        timeoutSeconds: TimeInterval = 2.5,
        socketURL: URL = RecognizeMeCommandSocket.socketURL()
    ) async -> RecognizeMeIPCResult {
        await Task.detached(priority: .userInitiated) {
            sendSyncDetailed(
                command: command,
                extra: extra,
                timeoutSeconds: timeoutSeconds,
                socketURL: socketURL
            )
        }.value
    }

    @discardableResult
    static func sendAndWait(
        command: String,
        extra: [String: String] = [:],
        timeoutSeconds: TimeInterval = 2.5
    ) async -> Bool {
        await sendAndWaitDetailed(
            command: command,
            extra: extra,
            timeoutSeconds: timeoutSeconds
        ).isSuccess
    }
}
