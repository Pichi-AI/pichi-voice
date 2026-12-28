#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import Security

/// Per-user registration only. Chrome owns installation of the extension and
/// the user confirms it in the store. Run these synchronous operations off the main actor.
nonisolated struct MeetingBrowserRegistration: Sendable {
    enum Status: Equatable, Sendable {
        case absent, ready, otherInstallation, unavailable
    }

    static let extensionID = "meljhadhpchgnbnclhchopgnilnimncc"
    static let storeURL: URL = {
        guard let url = URL(string: "https://chromewebstore.google.com/detail/pichi-voice/" + extensionID) else {
            preconditionFailure("Invalid Chrome Web Store URL")
        }
        return url
    }()

    private typealias Directory = FluidServeFileBoundary.Directory
    private typealias Rejection = FluidServeFileBoundary.Rejection
    private typealias Identity = FluidServeFileBoundary.Identity
    private static let identifier = "ai.pichi.voice.meetings"
    private static let folder = "PichiMeetingBridge"
    private static let binary = "pichi-meeting-host"
    private static let receipt = "installed.sha256"
    private static let manifest = identifier + ".json"
    private static let maximumSize = 16 * 1024 * 1024

    private let support: URL
    private let bundleURL: URL
    private let trusted: @Sendable (URL) -> Bool

    init() {
        self.init(
            support: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support"),
            bundleURL: Bundle.main.bundleURL
        )
    }

    init(support: URL, bundleURL: URL, trusted: @escaping @Sendable (URL) -> Bool = { Self.matchesDistribution($0) }) {
        self.support = support
        self.bundleURL = bundleURL
        self.trusted = trusted
    }

    /// The registration belongs to this signed distribution, not the current appearance or active profile.
    private static func matchesDistribution(_ url: URL) -> Bool {
        guard let team = AppBrand.distribution.expectedSigningTeam,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else { return false }
        let certificate = UpdateBundleValidator.SigningPolicy.installedApp(allowedTeamIDs: [team]).certificateRequirement
        let rule = "anchor apple generic and \(certificate) and certificate leaf[subject.OU] = \"\(team)\""
        var app: SecCode?
        var appRequirement: SecRequirement?
        var host: SecStaticCode?
        var hostRequirement: SecRequirement?
        let hostRule = "\(rule) and identifier \"\(self.identifier)\""
        guard SecCodeCopySelf([], &app) == errSecSuccess, let app,
              SecRequirementCreateWithString(rule as CFString, [], &appRequirement) == errSecSuccess, let appRequirement,
              SecCodeCheckValidity(app, [], appRequirement) == errSecSuccess,
              SecStaticCodeCreateWithPath(url as CFURL, [], &host) == errSecSuccess, let host,
              SecRequirementCreateWithString(hostRule as CFString, [], &hostRequirement) == errSecSuccess, let hostRequirement
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSSingleThreaded)
        return SecStaticCodeCheckValidity(host, flags, hostRequirement) == errSecSuccess
    }

    private var bridge: URL { self.support.appendingPathComponent(Self.folder) }

    // Match tools/meeting-browser/install.py byte for byte, including Python's
    // ASCII JSON escaping, so the same ownership receipt works for uninstall.
    private func configuration() throws -> Data {
        guard self.bridge.appendingPathComponent("events.sock").path.utf8.count < 104 else { throw Rejection.tooLarge }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let encoded = try encoder.encode(self.bridge.appendingPathComponent(Self.binary).path)
        guard let string = String(data: encoded, encoding: .utf8) else { throw Rejection.unsafe }
        let path = string.utf16.map { unit in
            unit < 127 ? String(UnicodeScalar(UInt8(unit))) : String(format: "\\u%04x", unit)
        }.joined()
        let json = """
        {
          "name": "\(Self.identifier)",
          "type": "stdio",
          "description": "Pichi Voice meeting observations",
          "path": \(path),
          "allowed_origins": [
            "chrome-extension://\(Self.extensionID)/"
          ]
        }
        """
        return Data((json + "\n").utf8)
    }

    private static func digest(_ bytes: Data, _ configuration: Data) -> Data {
        var hash = SHA256()
        hash.update(data: bytes)
        hash.update(data: configuration)
        return Data(hash.finalize().map { String(format: "%02x", $0) }.joined().utf8)
    }

    private static func directory(_ parent: Directory, _ path: [String], create: Bool = false) throws -> Directory {
        var current = parent
        for name in path {
            current = try current.child(name, create: create)
            var info = stat()
            guard fstat(current.descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
                  name != self.folder || info.st_mode == S_IFDIR | 0o700 else { throw Rejection.unsafe }
        }
        return current
    }

    private static let chromePath = ["Google", "Chrome", "NativeMessagingHosts"]

    private static func installedFile(_ name: String, in directory: Directory, mode: mode_t, limit: Int) throws -> Data? {
        var info = stat()
        if fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Rejection.unsafe
        }
        guard info.st_mode == S_IFREG | mode, info.st_uid == geteuid(), info.st_nlink == 1,
              let file = try directory.read(name, maximumBytes: limit), file.identity == Identity(info)
        else { throw Rejection.unsafe }
        return file.data
    }

    private func bundledHost() throws -> Data {
        let helpers = try Directory.open(self.bundleURL).child("Contents").child("Helpers")
        let url = self.bundleURL.appendingPathComponent("Contents/Helpers").appendingPathComponent(Self.binary)
        var info = stat()
        guard fstatat(helpers.descriptor, Self.binary, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o100 != 0,
              let file = try helpers.read(Self.binary, maximumBytes: Self.maximumSize), !file.data.isEmpty,
              self.trusted(url), helpers.matches(Self.binary, identity: file.identity) else { throw Rejection.unsafe }
        return file.data
    }

    private func existing(_ root: Directory, _ configuration: Data) throws -> Status {
        let manifest: Data?
        do {
            let chrome = try Self.directory(root, Self.chromePath)
            manifest = try Self.installedFile(Self.manifest, in: chrome, mode: 0o600, limit: 16_384)
        } catch Rejection.missing { manifest = nil }
        if let manifest, manifest != configuration { return .otherInstallation }
        let bridge: Directory
        do { bridge = try Self.directory(root, [Self.folder]) } catch Rejection.missing {
            return manifest == nil ? .absent : .otherInstallation
        }
        if manifest == nil { return try bridge.names(maximumEntries: 8).isEmpty ? .absent : .otherInstallation }
        guard let bytes = try Self.installedFile(Self.binary, in: bridge, mode: 0o700, limit: Self.maximumSize),
              !bytes.isEmpty,
              try Self.installedFile(Self.receipt, in: bridge, mode: 0o600, limit: 64) == Self.digest(bytes, configuration),
              self.trusted(self.bridge.appendingPathComponent(Self.binary)) else { return .otherInstallation }
        return .ready
    }

    func status() -> Status {
        guard let configuration = try? self.configuration(), let root = try? Directory.open(self.support) else { return .unavailable }
        guard let status = try? self.existing(root, configuration) else { return .otherInstallation }
        if status == .absent, (try? self.bundledHost()) == nil { return .unavailable }
        return status
    }

    func install() throws {
        try Task.checkCancellation()
        let configuration = try self.configuration()
        let root = try Directory.open(self.support)
        switch try self.existing(root, configuration) {
        case .ready: return
        case .absent: break
        case .otherInstallation, .unavailable: throw Rejection.unsafe
        }
        let bytes = try self.bundledHost()
        try Task.checkCancellation()
        let bridge = try Self.directory(root, [Self.folder], create: true)
        // The meeting listener uses this same directory as its lock. Never
        // swap an active helper or wait on a running meeting.
        guard flock(bridge.descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Rejection.changed }
        defer { flock(bridge.descriptor, LOCK_UN) }
        guard try bridge.names(maximumEntries: 8).isEmpty else { throw Rejection.changed }
        let chrome = try Self.directory(root, Self.chromePath, create: true)
        let hostID = try Self.create(bytes, name: Self.binary, in: bridge, mode: 0o700)
        do {
            guard self.trusted(self.bridge.appendingPathComponent(Self.binary)),
                  bridge.matches(Self.binary, identity: hostID) else { throw Rejection.unsafe }
            let receipt = Self.digest(bytes, configuration)
            let receiptID = try Self.create(receipt, name: Self.receipt, in: bridge, mode: 0o600)
            do {
                try Task.checkCancellation()
                guard try Self.directory(Directory.open(self.support), [Self.folder]).identity == bridge.identity,
                      try Self.directory(root, Self.chromePath).identity == chrome.identity,
                      bridge.matches(Self.binary, identity: hostID), bridge.matches(Self.receipt, identity: receiptID)
                else { throw Rejection.changed }
                // Chrome discovers the registration only when both files have been verified.
                _ = try Self.create(configuration, name: Self.manifest, in: chrome, mode: 0o600)
            } catch {
                if bridge.matches(Self.receipt, identity: receiptID) { unlinkat(bridge.descriptor, Self.receipt, 0) }
                throw error
            }
        } catch {
            if bridge.matches(Self.binary, identity: hostID) { unlinkat(bridge.descriptor, Self.binary, 0) }
            throw error
        }
    }

    /// Directory.publish is for text documents. Here the executable needs its
    /// final mode before publication and a file identity for bounded rollback.
    private static func create(_ data: Data, name: String, in folder: Directory, mode: mode_t) throws -> Identity {
        let temporary = ".pichi-" + UUID().uuidString
        let fd = openat(folder.descriptor, temporary, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Rejection.io }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw Rejection.io }
        let identity = Identity(metadata)
        defer {
            if folder.matches(temporary, identity: identity) { unlinkat(folder.descriptor, temporary, 0) }
        }
        try file.write(contentsOf: data)
        guard fchmod(fd, mode) == 0, fsync(fd) == 0,
              folder.matches(temporary, identity: identity),
              renameatx_np(folder.descriptor, temporary, folder.descriptor, name, UInt32(RENAME_EXCL)) == 0
        else { throw Rejection.changed }
        return identity
    }
}
#endif
