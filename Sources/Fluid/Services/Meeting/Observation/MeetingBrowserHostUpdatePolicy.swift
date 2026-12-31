#if os(macOS)
import Darwin
import Foundation
import Security

/// Only signed helpers that participate in the executable lock can be rotated.
/// Standalone developer builds and earlier hosts have no such contract.
nonisolated enum MeetingBrowserHostUpdatePolicy {
    static func allows(_ installed: URL, _ candidate: URL) -> Bool {
        let identifier = MeetingBrowserRegistration.identifier
        guard AppBrand.distribution.updatesEnabled,
              let team = AppBrand.distribution.expectedSigningTeam,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              let appID = Bundle.main.bundleIdentifier, appID + ".meetings" == identifier,
              Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications" else { return false }
        let certificate = UpdateBundleValidator.SigningPolicy.developerID(allowedTeamIDs: [team]).certificateRequirement
        let rule = "anchor apple generic and \(certificate) and certificate leaf[subject.OU] = \"\(team)\""
        var hostRequirement: SecRequirement?
        var appRequirement: SecRequirement?
        var app: SecCode?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString("\(rule) and identifier \"\(identifier)\"" as CFString, [], &hostRequirement) == errSecSuccess,
              let hostRequirement,
              SecRequirementCreateWithString("\(rule) and identifier \"\(appID)\"" as CFString, [], &appRequirement) == errSecSuccess,
              let appRequirement,
              SecCodeCopySelf([], &app) == errSecSuccess, let app,
              SecCodeCheckValidity(app, [], appRequirement) == errSecSuccess,
              SecCodeCopyStaticCode(app, [], &code) == errSecSuccess, let code,
              let architectures = CFBundleCopyExecutableArchitecturesForURL(candidate as CFURL) as? [Int32]
        else { return false }
        #if arch(arm64)
        guard architectures.contains(CPU_TYPE_ARM64) else { return false }
        #elseif arch(x86_64)
        guard architectures.contains(CPU_TYPE_X86_64) else { return false }
        #else
        return false
        #endif
        return self.compatible(
            old: self.host(installed, requirement: hostRequirement),
            new: self.host(candidate, requirement: hostRequirement),
            app: self.metadata(code, application: true),
            system: ProcessInfo.processInfo.operatingSystemVersion
        )
    }

    private static func host(_ url: URL, requirement: SecRequirement) -> [String: Any] {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSSingleThreaded)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return [:] }
        return self.metadata(code)
    }

    private static func metadata(_ code: SecStaticCode, application: Bool = false) -> [String: Any] {
        var attributes: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &attributes) == errSecSuccess,
              let info = attributes as? [String: Any],
              let flags = info[kSecCodeInfoFlags as String] as? NSNumber, flags.uint32Value & 0x10000 != 0,
              info[kSecCodeInfoTimestamp as String] is Date,
              let plist = info[kSecCodeInfoPList as String] as? [String: Any] else { return [:] }
        if let value = info[kSecCodeInfoEntitlementsDict as String] {
            guard let entitlements = value as? [String: Any],
                  entitlements["com.apple.security.app-sandbox"] == nil,
                  entitlements["com.apple.security.get-task-allow"] == nil else { return [:] }
        } else if application { return [:] }
        return plist
    }

    static func compatible(old: [String: Any], new: [String: Any], app: [String: Any], system: OperatingSystemVersion) -> Bool {
        func version(_ value: Any?) -> (Int, Int, Int)? {
            guard let value = value as? String, value.utf8.count <= 32 else { return nil }
            let parts = value.components(separatedBy: ".")
            let numbers = parts.compactMap(Int.init)
            guard (2...3).contains(parts.count), numbers.allSatisfy({ $0 >= 0 }),
                  numbers.map(String.init) == parts else { return nil }
            return (numbers[0], numbers[1], numbers.count == 3 ? numbers[2] : 0)
        }
        func build(_ plist: [String: Any]) -> UInt64? {
            guard plist["PichiMeetingHostUpdateProtocol"] as? String == "shared-executable-lock-v1",
                  plist["CFBundleIdentifier"] as? String == MeetingBrowserRegistration.identifier,
                  plist["CFBundleExecutable"] as? String == "pichi-meeting-host",
                  let raw = plist["CFBundleVersion"] as? String, raw.utf8.count <= 20,
                  let number = UInt64(raw), number > 0, String(number) == raw else { return nil }
            return number
        }
        guard let before = build(old), let after = build(new), after > before,
              app["CFBundleVersion"] as? String == String(after),
              let oldVersion = version(old["CFBundleShortVersionString"]),
              let nextVersion = version(new["CFBundleShortVersionString"]),
              let appVersion = version(app["CFBundleShortVersionString"]), appVersion == nextVersion,
              nextVersion >= oldVersion,
              let minimum = version(new["LSMinimumSystemVersion"]) else { return false }
        return (system.majorVersion, system.minorVersion, system.patchVersion) >= minimum
    }
}
#endif
