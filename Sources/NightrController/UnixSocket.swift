import Foundation
import NightrCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@_silgen_name("flock") func advisoryLock(_ fd: Int32, _ operation: Int32) -> Int32

private func systemError(_ operation: String) -> IPCError { .invalid("\(operation): \(String(cString: strerror(errno)))") }

/// A connected peer went away. This does not authorize offline writes or a
/// controller launch; a retryable command must discover the endpoint again.
struct ControllerDisconnectedError: Error, LocalizedError {
    var errorDescription: String? { "controller connection ended" }
}

private func disconnected(_ code: Int32) -> Bool {
    code == ECONNRESET || code == EPIPE || code == ENOTCONN
}

public final class RuntimeOwnership: @unchecked Sendable {
    public let directory: URL
    private var lockFD: Int32 = -1
    private let globalGuard: GlobalControllerGuard?
    public init(directory: URL, globalLockDirectory: URL? = NightrPaths.globalLocks) throws {
        self.directory = directory
        globalGuard = try globalLockDirectory.map { try GlobalControllerGuard(directory: $0) }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFDIR,
              (info.st_mode & 0o777) == 0o700 else { throw IPCError.invalid("runtime directory must be an owned private 0700 directory") }
        let path = directory.appendingPathComponent("controller.lock").path
        lockFD = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw systemError("open controller lock") }
        guard fstat(lockFD, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, (info.st_mode & 0o777) == 0o600 else { close(lockFD); lockFD = -1; throw IPCError.invalid("unsafe controller lock") }
        guard advisoryLock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno; close(lockFD); lockFD = -1
            if code == EWOULDBLOCK || code == EAGAIN { throw RuntimeOwnershipBusyError() }
            throw IPCError.invalid("cannot acquire controller ownership lock")
        }
    }
    deinit { if lockFD >= 0 { _ = advisoryLock(lockFD, LOCK_UN); close(lockFD) } }
}

private func address(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8) + [0]
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw IPCError.invalid("runtime socket path is too long") }
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
    return addr
}
private func makeSocket() -> Int32 {
#if canImport(Darwin)
    return socket(AF_UNIX, SOCK_STREAM, 0)
#else
    return socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
#endif
}
private struct PeerCredentials { var pid: Int32 = 0; var uid: UInt32 = 0; var gid: UInt32 = 0 }
@discardableResult private func verifyPeer(_ fd: Int32) throws -> ControllerPeer {
#if canImport(Darwin)
    var uid: uid_t = 0; var gid: gid_t = 0
    if getpeereid(fd, &uid, &gid) != 0 {
        if disconnected(errno) { throw ControllerDisconnectedError() }
        throw systemError("controller peer identity unavailable")
    }
    guard uid == getuid() else { throw IPCError.invalid("controller peer has a different user identity") }
    var pid: Int32 = 0; var length = socklen_t(MemoryLayout<Int32>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else {
        if disconnected(errno) { throw ControllerDisconnectedError() }
        throw IPCError.invalid("controller peer process unavailable")
    }
    return ControllerPeer(uid: uid, pid: pid)
#else
    var cred = PeerCredentials(); var length = socklen_t(MemoryLayout<PeerCredentials>.size)
    guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &length) == 0, cred.uid == getuid() else { throw IPCError.invalid("controller peer has a different user identity") }
    return ControllerPeer(uid: cred.uid, pid: cred.pid)
#endif
}
private enum SocketTimeout {
    static let frame = 2
    static let command = 5
    // Managed confirmation can include a fresh five-second helper RPC. Allow
    // time to commit and return the result within the updater's outer budget.
    static let managedStatusCommand = 8
    static let managedStatusReply = 11
    // Shutdown can drain an in-flight helper call, then release the lease.
    // Leave room for the reply within the updater's 30-second outer budget.
    static let prepareCommand = 20
    static let prepareReply = 24
}
private enum SocketProtocol {
    // Only the request envelope changes. The service and replies still use
    // version 1. An older socket rejects version 2 before dispatch.
    static let guardedRequest = 2
    static let incompatible = "incompatible controller protocol; update Nightr"
}
private extension ControllerRequest {
    var isManagedStatus: Bool { command == .status && confirmManagedResume == true }

    var requiresGuardedReceiver: Bool {
        switch command {
        case .start, .beginForce: return true
        case .applySettings: return desktopSaveID != nil
        case .status: return isManagedStatus
        case .prepareUpdate: return onlyIfStopped == true
        default: return false
        }
    }
}
// Darwin rejects setsockopt after peer close, even with a complete reply
// waiting in the receive buffer. Poll against one deadline for the whole frame
// and let a nonblocking read drain any bytes delivered with a hangup.
private func waitForSocket(_ fd: Int32, events: Int16, deadline: DispatchTime) throws {
    while true {
        let now = DispatchTime.now()
        guard now < deadline else { throw IPCError.invalid("controller frame deadline exceeded") }
        let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        let result = poll(&descriptor, 1, Int32((remaining + 999_999) / 1_000_000))
        if result < 0 && errno == EINTR { continue }
        guard result >= 0 else { throw systemError("wait for controller socket") }
        guard result > 0 else { throw IPCError.invalid("controller frame deadline exceeded") }
        return
    }
}
private func receiveExactly(_ fd: Int32, count: Int, deadline: DispatchTime) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count); var offset = 0
    while offset < count {
        try waitForSocket(fd, events: Int16(POLLIN), deadline: deadline)
        let n = bytes.withUnsafeMutableBytes { buffer in
            recv(fd, buffer.baseAddress!.advanced(by: offset), count - offset, Int32(MSG_DONTWAIT))
        }
        if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
        if n == 0 || (n < 0 && disconnected(errno)) { throw ControllerDisconnectedError() }
        guard n > 0 else { throw systemError("receive controller frame") }
        offset += n
    }
    return Data(bytes)
}
private func receiveFrame<T: Decodable>(_ type: T.Type, from fd: Int32, timeout: Int = SocketTimeout.frame) throws -> T {
    let deadline = DispatchTime.now() + .seconds(timeout)
    let count = try FrameCodec.payloadLength(receiveExactly(fd, count: 4, deadline: deadline))
    return try JSONDecoder().decode(type, from: receiveExactly(fd, count: count, deadline: deadline))
}
private func sendAll(_ fd: Int32, data: Data) throws {
    let deadline = DispatchTime.now() + .seconds(SocketTimeout.frame)
    var offset = 0
    while offset < data.count {
        try waitForSocket(fd, events: Int16(POLLOUT), deadline: deadline)
        let n = data.withUnsafeBytes { buffer -> Int in
            // A client may have disconnected before accept, too late to set
            // SO_NOSIGPIPE on Darwin. Suppress the signal on each send.
            return send(fd, buffer.baseAddress!.advanced(by: offset), data.count - offset, Int32(MSG_DONTWAIT | MSG_NOSIGNAL))
        }
        if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
        if n == 0 || (n < 0 && disconnected(errno)) { throw ControllerDisconnectedError() }
        guard n > 0 else { throw systemError("send controller frame") }; offset += n
    }
}
public final class ControllerClient: Sendable {
    package static let guardedReceiverRequired = "Incompatible controller protocol. Quit the older Nightr instance and reopen the updated app."

    public let runtimeDirectory: URL
    public init(runtimeDirectory: URL = NightrPaths.runtime) { self.runtimeDirectory = runtimeDirectory }
    /// The menu can be attached to a different process. Stop and Quit then
    /// leaves an Off controller behind, still holding the shared machine lock.
    /// Its own actor must check Off at dispatch, not an earlier status reader.
    package func retireStoppedOwnerForSetup() throws {
        var prepare = ControllerRequest(command: .prepareUpdate)
        prepare.onlyIfStopped = true
        let reply: ControllerResponse
        do { reply = try request(prepare) }
        catch is ControllerUnavailableError { return }
        if let error = reply.error { throw IPCError.invalid(error) }
        guard let status = reply.status, !status.state.desiredEnabled, !status.holding,
              !status.state.uncleanShutdown, !status.state.requiresPowerRestoration else {
            throw IPCError.invalid("Could not confirm a clean Stop. Check Nightr before retrying setup.")
        }
    }
    public func startIntent() throws -> ControllerStartIntent {
        guard try hasPrivateRuntime() else { return ControllerStartIntent(lastStop: nil) }
        return try StateJournal.startIntent(directory: runtimeDirectory)
    }
    private func hasPrivateRuntime() throws -> Bool {
        var info = stat()
        if lstat(runtimeDirectory.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw IPCError.invalid("private controller runtime is unavailable or unsafe")
        }
        guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFDIR,
              (info.st_mode & 0o777) == 0o700 else { throw IPCError.invalid("private controller runtime is unavailable or unsafe") }
        return true
    }
    public func request(_ request: ControllerRequest) throws -> ControllerResponse {
        guard try hasPrivateRuntime() else {
            throw ControllerUnavailableError(message: "private controller runtime is unavailable or unsafe")
        }
        var info = stat()
        let path = runtimeDirectory.appendingPathComponent("controller.sock").path
        if lstat(path, &info) != 0 {
            if errno == ENOENT { throw ControllerUnavailableError(message: "private controller socket is unavailable or unsafe") }
            throw IPCError.invalid("private controller socket is unavailable or unsafe")
        }
        guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFSOCK,
              (info.st_mode & 0o777) == 0o600 else { throw IPCError.invalid("private controller socket is unavailable or unsafe") }
        let fd = makeSocket(); guard fd >= 0 else { throw systemError("socket") }; defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var timeout = timeval(tv_sec: SocketTimeout.frame, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw systemError("set controller connect timeout")
        }
        var addr = try address(path)
        let result = withUnsafePointer(to: &addr) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if result != 0 {
            if errno == ECONNREFUSED || errno == ENOENT { throw ControllerUnavailableError(message: systemError("connect controller").localizedDescription) }
            throw systemError("connect controller")
        }
        try verifyPeer(fd)
        var wireRequest = request
        let guarded = request.requiresGuardedReceiver
        if guarded && request.version == ControllerRequest.version {
            wireRequest.version = SocketProtocol.guardedRequest
        }
        let frame = try FrameCodec.encode(wireRequest)
        do {
            try sendAll(fd, data: frame)
            var response = try Self.readResponse(from: fd, command: request.command, managedStatus: request.isManagedStatus)
            // 0.1.5 returns a definitive version 1 rejection. Keep it distinct
            // from a lost Start reply or an unavailable controller.
            if guarded, response.status == nil, response.error == SocketProtocol.incompatible {
                response.error = Self.guardedReceiverRequired
            }
            return response
        } catch {
            // After sending starts, a lost/invalid reply cannot prove Start failed.
            if request.command == .start { throw ControllerStartUncertainError(message: error.localizedDescription) }
            throw error
        }
    }
    static func readResponse(from fd: Int32, command: ControllerCommand, managedStatus: Bool = false) throws -> ControllerResponse {
        let timeout: Int
        switch command {
        case .prepareUpdate: timeout = SocketTimeout.prepareReply
        case .status where managedStatus: timeout = SocketTimeout.managedStatusReply
        default: timeout = SocketTimeout.frame
        }
        let response = try receiveFrame(ControllerResponse.self, from: fd, timeout: timeout)
        guard response.version == ControllerRequest.version else { throw IPCError.invalid(SocketProtocol.incompatible) }
        if command == .status, response.error == nil, let state = response.status?.state {
            try StateJournal.validate(state)
        }
        return response
    }
}

final class ControllerSocket: @unchecked Sendable {
    private let path: String
    private var listener: DispatchSourceRead?
    private let stateLock = NSLock()
    private let slots = DispatchSemaphore(value: 4)
    private let replies = DispatchGroup()
    init(directory: URL, handler: @escaping @Sendable (ControllerRequest, ControllerPeer) async -> ControllerResponse) throws {
        path = directory.appendingPathComponent("controller.sock").path
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFSOCK else { throw IPCError.invalid("refusing unsafe stale controller socket") }
            guard unlink(path) == 0 else { throw systemError("remove stale controller socket") }
        } else if errno != ENOENT { throw systemError("inspect controller socket") }
        var addr = try address(path)
        let listenFD = makeSocket(); guard listenFD >= 0 else { throw systemError("socket") }
        _ = fcntl(listenFD, F_SETFD, FD_CLOEXEC)
        guard fcntl(listenFD, F_SETFL, O_NONBLOCK) == 0 else { close(listenFD); throw systemError("configure controller listener") }
        let result = withUnsafePointer(to: &addr) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard result == 0 else { close(listenFD); throw systemError("bind controller socket") }
        guard chmod(path, 0o600) == 0, listen(listenFD, 4) == 0 else { close(listenFD); unlink(path); throw systemError("listen controller socket") }
        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: .global(qos: .utility))
        source.setCancelHandler { close(listenFD) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            while let fd = self.acceptPeer(listenFD) {
                DispatchQueue.global(qos: .utility).async { self.serve(fd, handler: handler) }
            }
        }
        listener = source
        source.resume()
    }
    private func acceptPeer(_ listenerFD: Int32) -> Int32? {
        // Register the reply atomically with accept, before knowing which
        // command the frame contains. No new registrations after stop().
        stateLock.lock(); defer { stateLock.unlock() }
        guard listener != nil else { return nil }
        let fd = accept(listenerFD, nil, nil)
        guard fd >= 0 else { return nil }
        guard slots.wait(timeout: .now()) == .success else { close(fd); return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        replies.enter()
        return fd
    }
    private func serve(_ fd: Int32, handler: @escaping @Sendable (ControllerRequest, ControllerPeer) async -> ControllerResponse) {
        defer { close(fd); slots.signal(); replies.leave() }
        do {
            let peer = try verifyPeer(fd)
            var request = try receiveFrame(ControllerRequest.self, from: fd)
            guard request.version == ControllerRequest.version ||
                  (request.version == SocketProtocol.guardedRequest && request.requiresGuardedReceiver) else {
                try sendAll(fd, data: FrameCodec.encode(ControllerResponse(error: SocketProtocol.incompatible))); return
            }
            request.version = ControllerRequest.version
            let completion = DispatchSemaphore(value: 0)
            let box = ResponseBox()
            Task { [request] in box.value = await handler(request, peer); completion.signal() }
            let timeout: Int
            switch request.command {
            case .prepareUpdate: timeout = SocketTimeout.prepareCommand
            case .status where request.isManagedStatus: timeout = SocketTimeout.managedStatusCommand
            default: timeout = SocketTimeout.command
            }
            guard completion.wait(timeout: .now() + .seconds(timeout)) == .success, let response = box.value else { return }
            try sendAll(fd, data: FrameCodec.encode(response))
        } catch { /* Malformed and unauthenticated peers receive no details. */ }
    }
    var hasPendingReplies: Bool { replies.wait(timeout: .now()) != .success }
    func waitForReplies() async {
        guard hasPendingReplies else { return }
        await withCheckedContinuation { continuation in
            replies.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
    }
    func stop() {
        stateLock.lock(); defer { stateLock.unlock() }
        if let listener {
            listener.cancel()
            self.listener = nil
            unlink(path)
        }
    }
    deinit { stop() }
}
private final class ResponseBox: @unchecked Sendable { var value: ControllerResponse? }
