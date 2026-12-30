// Standalone Chrome Native Messaging host. Build with swiftc host.swift -o pichi-meeting-host.
import Darwin
import Foundation
import Security

private let directory = NSHomeDirectory() + "/Library/Application Support/PichiMeetingBridge"
private let hostName = "ai.pichi.voice.meetings"
private let maxPayload = 2048

func permits(_ origin: String, manifest: Data, path: String) -> Bool {
    guard origin.utf8.count == 52, origin.hasPrefix("chrome-extension://"), origin.hasSuffix("/"),
          origin.utf8.dropFirst(19).dropLast().allSatisfy({ (97...112).contains($0) }),
          let data = try? JSONSerialization.jsonObject(with: manifest) as? [String: Any],
          data["name"] as? String == hostName, data["type"] as? String == "stdio",
          data["path"] as? String == path, data["allowed_origins"] as? [String] == [origin]
    else { return false }
    return true
}

private func launchedByChrome(_ pid: pid_t) -> Bool {
    let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
    let rule = #"anchor apple generic and identifier "com.google.Chrome" and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
    var code: SecCode?
    var requirement: SecRequirement?
    guard pid > 1,
          SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess,
          SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
          let code, let requirement else { return false }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
}

private func validLaunch(_ parent: pid_t) -> Bool {
    let path = directory + "/pichi-meeting-host"
    let manifest = NSHomeDirectory() + "/Library/Application Support/Google/Chrome/NativeMessagingHosts/" + hostName + ".json"
    var info = stat()
    guard CommandLine.arguments.count >= 2, Bundle.main.executablePath == path,
          lstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFDIR | 0o700,
          launchedByChrome(parent),
          lstat(manifest, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
          info.st_mode & 0o022 == 0, info.st_size <= 16_384,
          let data = try? Data(contentsOf: URL(fileURLWithPath: manifest))
    else { return false }
    return permits(CommandLine.arguments[1], manifest: data, path: path)
}

private func readExactly(_ count: Int) -> Data? {
    var result = Data(count: count)
    let complete = result.withUnsafeMutableBytes { bytes in
        guard let base = bytes.baseAddress else { return false }
        var offset = 0
        while offset < count {
            let n = Darwin.read(STDIN_FILENO, base + offset, count - offset)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return false }
            offset += n
        }
        return true
    }
    return complete ? result : nil
}

private func writeExactly(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return false }
        var offset = 0
        while offset < bytes.count {
            let n = Darwin.write(fd, base + offset, bytes.count - offset)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return false }
            offset += n
        }
        return true
    }
}

private func reply(_ ok: Bool) -> Bool {
    let body = Data((ok ? #"{"ok":true}"# : #"{"ok":false}"#).utf8)
    return writeExactly(STDOUT_FILENO, Data([UInt8(body.count), 0, 0, 0]) + body)
}

/// Each connection carries a single message, delimited by EOF. No identity fields travel on the wire.
func forward(_ data: Data, to path: String) -> Bool {
    var info = stat()
    var address = sockaddr_un()
    let bytes = Array(path.utf8) + [0]
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path),
          lstat(path, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFSOCK | 0o600
    else { return false }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
    for option in [SO_SNDTIMEO, SO_RCVTIMEO] {
        guard setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { return false }
    }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    var uid: uid_t = 0
    var gid: gid_t = 0
    var ack: UInt8 = 0
    return connected == 0 && getpeereid(fd, &uid, &gid) == 0 && uid == geteuid() &&
        writeExactly(fd, data) && shutdown(fd, SHUT_WR) == 0 &&
        Darwin.read(fd, &ack, 1) == 1 && ack == 1
}

func serve(_ deliver: (Data) -> Bool) {
    signal(SIGPIPE, SIG_IGN)
    while let header = readExactly(4) {
        let size = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard (1...maxPayload).contains(size), let body = readExactly(size) else {
            _ = reply(false)
            return
        }
        let ok = autoreleasepool {
            (try? JSONSerialization.jsonObject(with: body)) is [String: Any] && deliver(body)
        }
        if !reply(ok) { return }
    }
}

// The app may rotate its own verified registration before opening the socket.
// Hold a shared lock on the executable until this host stops reading Chrome.
// The directory lock belongs to the listener, so normal sessions can coexist.
func retainExecutable(at path: String) -> Int32? {
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_SHLOCK | O_NONBLOCK)
    guard descriptor >= 0 else { return nil }
    var metadata = stat()
    var current = stat()
    var executable = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fstat(descriptor, &metadata) == 0, metadata.st_mode == S_IFREG | 0o700,
          metadata.st_uid == geteuid(), metadata.st_nlink == 1,
          proc_pidpath(getpid(), &executable, UInt32(executable.count)) > 0, String(cString: executable) == path,
          lstat(path, &current) == 0, current.st_dev == metadata.st_dev, current.st_ino == metadata.st_ino
    else { close(descriptor); return nil }
    return descriptor
}

#if !HOST_TEST
let parent = getppid()
guard validLaunch(parent),
      let executable = retainExecutable(at: directory + "/pichi-meeting-host") else { exit(EXIT_FAILURE) }
serve { getppid() == parent && forward($0, to: directory + "/events.sock") }
close(executable)
#endif
