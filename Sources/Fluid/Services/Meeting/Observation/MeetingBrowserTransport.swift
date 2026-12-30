import Darwin
import Foundation
import Security

/// Opt-in transport. There is no listener (or filesystem setup) without an installed native host.
@MainActor
final class MeetingBrowserTransport {
    private let server: MeetingSocketServer
    private var generation = 0

    init() {
        self.server = MeetingSocketServer(
            directory: NSHomeDirectory() + "/Library/Application Support/PichiMeetingBridge",
            registration: MeetingBrowserRegistration()
        )
    }

    init(directory: String, registration: MeetingBrowserRegistration? = nil,
         resolveBrowser: (@Sendable (pid_t, String) -> pid_t?)? = nil) {
        self.server = MeetingSocketServer(directory: directory, registration: registration, resolveBrowser: resolveBrowser)
    }

    func start(ifMissing: Bool = false, _ receive: @escaping @MainActor @Sendable (Int32, Data) -> Void) {
        if !ifMissing { self.generation &+= 1 }
        let generation = self.generation
        self.server.start(ifMissing: ifMissing) { [weak self] pid, data in
            guard self?.generation == generation else { return }
            receive(pid, data)
        }
    }

    func stop() {
        self.generation &+= 1
        self.server.stop()
    }

    deinit { self.server.stop() }
}

/// All mutable state belongs to queue. One bounded read per dispatch keeps stop() responsive.
private final nonisolated class MeetingSocketServer: @unchecked Sendable {
    // Events serve an interactive control. The native host has only 500 ms to
    // receive its acknowledgement, including time waiting for this queue.
    private let queue = DispatchQueue(label: "ai.pichi.voice.meetings.socket", qos: .userInitiated)
    private let directory: String
    private var registration: MeetingBrowserRegistration?
    private let resolveBrowser: @Sendable (pid_t, String) -> pid_t?
    private let slots = DispatchSemaphore(value: 8)
    private var source: DispatchSourceRead?
    private var lockFD: Int32 = -1
    private var bound = stat()
    private static let socketName = "events.sock"
    private static let helperName = "pichi-meeting-host"
    private var path: String { self.directory + "/" + Self.socketName }
    private var helper: String { self.directory + "/" + Self.helperName }

    init(directory: String, registration: MeetingBrowserRegistration?,
         resolveBrowser: (@Sendable (pid_t, String) -> pid_t?)? = nil) {
        self.directory = directory
        self.registration = registration
        self.resolveBrowser = resolveBrowser ?? { Self.chromeParent(of: $0, expected: $1) }
    }

    func start(ifMissing: Bool, _ receive: @escaping @MainActor @Sendable (Int32, Data) -> Void) {
        self.queue.async { [self] in
            if ifMissing, self.source != nil { return }
            self.closeListener()
            guard let fd = self.listenSocket() else { return }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.queue)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                guard let self, let (pid, data) = self.acceptOne(fd) else { return }
                Task { @MainActor [slots = self.slots] in
                    defer { slots.signal() }
                    receive(pid, data)
                }
            }
            self.source = source
            source.resume()
        }
    }

    func stop() {
        self.queue.async { self.closeListener() }
    }

    private func closeListener() {
        guard let source else { return }
        source.cancel()
        self.source = nil
        var current = stat()
        if lstat(self.path, &current) == 0, current.st_dev == self.bound.st_dev, current.st_ino == self.bound.st_ino {
            unlink(self.path)
        }
        close(self.lockFD)
        self.lockFD = -1
    }

    private func listenSocket() -> Int32? {
        var address = sockaddr_un()
        let bytes = Array(self.path.utf8) + [0]
        var info = stat()
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path),
              lstat(self.directory, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFDIR | 0o700,
              lstat(self.helper, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFREG | 0o700
        else { return nil }

        // Only one app instance owns this private directory. Recover stale sockets after a crash.
        let lock = open(self.directory, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        guard lock >= 0 else { return nil }
        defer { if self.lockFD != lock { close(lock) } }
        var locked = stat()
        guard fstat(lock, &locked) == 0, locked.st_uid == geteuid(), locked.st_mode == S_IFDIR | 0o700 else { return nil }
        if fstatat(lock, Self.socketName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK,
                  unlinkat(lock, Self.socketName, 0) == 0 else { return nil }
        } else if errno != ENOENT {
            return nil
        }
        // A crashed listener can leave a socket alongside a staged host pair.
        // Only run maintenance after clearing that entry under the listener's
        // lock. An unsupported or busy helper can still use this listener.
        if let registration = self.registration {
            self.registration = nil
            try? registration.updateIfNeeded(listenerLock: lock)
        }
        guard lstat(self.directory, &info) == 0, info.st_dev == locked.st_dev, info.st_ino == locked.st_ino,
              info.st_uid == geteuid(), info.st_mode == S_IFDIR | 0o700,
              fstatat(lock, Self.helperName, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_uid == geteuid(), info.st_mode == S_IFREG | 0o700 else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { if self.lockFD != lock { close(fd) } }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { return nil }
        guard chmod(self.path, 0o600) == 0, lstat(self.path, &self.bound) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              listen(fd, 8) == 0
        else {
            unlink(self.path)
            return nil
        }
        self.lockFD = lock
        return fd
    }

    private func acceptOne(_ listener: Int32) -> (Int32, Data)? {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var uid: uid_t = 0
        var gid: gid_t = 0
        var peer: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        var flag: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size)) == 0,
              getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0, peer > 1,
              let browser = self.resolveBrowser(peer, self.helper),
              let data = Self.readMessage(fd), self.slots.wait(timeout: .now()) == .success
        else { return nil }
        var ack: UInt8 = 1
        guard Darwin.write(fd, &ack, 1) == 1 else {
            self.slots.signal()
            return nil
        }
        return (browser, data)
    }

    private static func readMessage(_ fd: Int32) -> Data? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let deadline = DispatchTime.now().uptimeNanoseconds + 150_000_000
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2049)
        while data.count <= 2048 {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline, poll(&pfd, 1, Int32((deadline - now) / 1_000_000)) > 0 else { return nil }
            let count = Darwin.read(fd, &buffer, buffer.count)
            guard count > 0 else { return count == 0 && !data.isEmpty ? data : nil }
            data.append(buffer, count: count)
        }
        return nil
    }

    private static func chromeParent(of peer: pid_t, expected: String) -> pid_t? {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidpath(peer, &path, UInt32(path.count)) > 0, String(cString: path) == expected,
              proc_pidinfo(peer, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size,
              info.pbi_pid == UInt32(peer), info.pbi_uid == geteuid(),
              let pid = Int32(exactly: info.pbi_ppid), pid > 1 else { return nil }
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
        let rule = #"anchor apple generic and identifier "com.google.Chrome" and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess,
              let code, SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return pid
    }
}
