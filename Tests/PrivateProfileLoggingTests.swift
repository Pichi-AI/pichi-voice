import Foundation

@main struct PrivateProfileLoggingTests {
    static func main() async throws {
        let manager = FileManager.default
        let root = AppBrand.applicationSupportDirectory
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        var checks = 0
        func require(_ condition: @autoclosure () throws -> Bool, _ code: String) throws {
            checks += 1
            if try !condition() { throw NSError(domain: code, code: 1) }
        }
        func mode(_ url: URL) throws -> Int {
            ((try manager.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1
        }
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(guest)
        let logger = FileLogger.shared
        let oldURL = logger.currentLogFileURL()
        logger.appendSync(line: "synthetic-preserved-guest")
        let exceptionHandler = NSGetUncaughtExceptionHandler()
        try require(exceptionHandler != nil, "metadata-only-crash-handler-installed")
        exceptionHandler?(NSException(name: .genericException, reason: "synthetic-private-exception-details", userInfo: nil))
        let gate = DispatchSemaphore(value: 0)
        DebugLogger.shared.logLazy { gate.wait(); return "synthetic-admitted-guest" }
        PrivateProfileStorage.conceal(generation: UUID())
        DebugLogger.shared.info("synthetic-concealed-denied")
        gate.signal()
        await DebugLogger.shared.joinForProfileTransition()
        await logger.suspendForProfileTransition()
        let first = try String(contentsOf: oldURL, encoding: .utf8)
        try require(first.contains("synthetic-preserved-guest") && first.contains("synthetic-admitted-guest"), "guest-queue-joined")
        try require(!first.contains("synthetic-concealed-denied"), "concealed-admission-denied")
        try require(first.contains("details omitted") && !first.contains("synthetic-private-exception-details"), "crash-callback-never-emits-private-details")
        let context = AccountContext(identity: .init(issuer: "https://issuer.invalid", subject: "synthetic-a", internalUserID: "a"),
            organizationID: "org", workspaceID: "workspace", generation: UUID())
        let account = try PrivateProfileStorage.proposed(context: context, generation: UUID(), legacyRootDirectory: root)
        // An older build left a world-readable log directory, log and rotated copy behind.
        let accountLogs = account.directory("Logs")
        try manager.createDirectory(at: accountLogs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        for name in ["diagnostics.log", "diagnostics.log.1"] {
            let created = manager.createFile(
                atPath: accountLogs.appendingPathComponent(name).path,
                contents: Data("legacy\n".utf8),
                attributes: [.posixPermissions: 0o644]
            )
            try require(created, "legacy-log-fixture")
        }
        PrivateProfileStorage.select(account)
        await logger.activateProfile(account)
        try require(try mode(accountLogs) == 0o700, "existing-log-directory-is-private")
        try require(try mode(accountLogs.appendingPathComponent("diagnostics.log")) == 0o600, "existing-log-is-private")
        try require(try mode(accountLogs.appendingPathComponent("diagnostics.log.1")) == 0o600, "existing-rotated-log-is-private")
        logger.append(line: "synthetic-retired-profile-denied", profile: guest)
        logger.appendSync(line: "synthetic-account-only")
        let current = try String(contentsOf: logger.currentLogFileURL(), encoding: .utf8)
        try require(current.contains("synthetic-account-only"), "new-profile-log")
        try require(!current.contains("synthetic-preserved-guest") && !current.contains("synthetic-retired-profile-denied"), "no-guest-copy-or-retarget")
        // A log removed while the app runs is created again by the write path, not by the crash descriptor.
        try manager.removeItem(at: logger.currentLogFileURL())
        logger.appendSync(line: "synthetic-recreated")
        try require(try mode(logger.currentLogFileURL()) == 0o600, "recreated-log-is-private")
        try require(try String(contentsOf: oldURL, encoding: .utf8) == first, "legacy-guest-file-preserved")
        let retiringLog = logger.currentLogFileURL()
        // Two rotations remove the launch record from both files during a long call.
        let fullLog = String(repeating: "x", count: 1_048_576)
        for _ in 0..<2 {
            logger.appendSync(line: fullLog)
            logger.appendSync(line: "after-rotation")
        }
        let backup = retiringLog.appendingPathExtension("1")
        for file in [retiringLog, backup] {
            let rotated = try String(contentsOf: file, encoding: .utf8)
            let header = rotated.components(separatedBy: "\n")[0]
            try require(header.hasPrefix("[ROTATION] AppVersion=") && header.contains(" Build=") && header.contains(" SourceRevision="),
                        "both-rotated-files-identify-the-build")
            try require(!rotated.contains("[RUN]") && rotated.contains("after-rotation"), "rotation-is-not-a-relaunch")
            try require(try mode(file) == 0o600, "rotated-files-are-private")
        }
        try require(try mode(retiringLog.deletingLastPathComponent()) == 0o700, "log-directory-stays-private")
        let retirementGate = DispatchSemaphore(value: 0)
        DebugLogger.shared.logLazy { retirementGate.wait(); return "synthetic-fixture-teardown" }
        retirementGate.signal()
        await DebugLogger.shared.joinForProfileTransition()
        await logger.suspendForProfileTransition()
        try require(try String(contentsOf: retiringLog, encoding: .utf8).contains("synthetic-fixture-teardown"),
                    "fixture-teardown-diagnostics-joined-before-removal")
        PrivateProfileStorage.select(guest)
        await logger.activateProfile(guest)
        try manager.removeItem(at: account.rootDirectory)
        logger.append(line: "synthetic-late-retired-fixture", profile: account)
        await logger.suspendForProfileTransition()
        try require(!manager.fileExists(atPath: account.rootDirectory.path), "retired-log-cannot-recreate-removed-fixture")
        print("Private profile logging: \(checks) synthetic queue/admission/descriptor/profile-preservation checks passed")
    }
}
