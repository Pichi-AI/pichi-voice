import CryptoKit
import Foundation

/// Takes away the `pichimeet` skill that the plugin replaces, so an agent does not see the meetings twice.
/// Only a file exactly as some version of the app wrote it goes; one that a person changed stays where it is.
nonisolated enum AgentPluginLegacySkill {
    /// SHA-256 of every text the app ever installed, with its three variable parts replaced. See `fingerprint`.
    static let knownTexts: Set<String> = [
        "d9756a01813e86bcb76529c332cc49431b2ad65072881de248795eb0a1c553de", // 0.2.3
        "6f23105f6767a44b6c520dbbb0e9284a9f7b4c6854691032c3fd6b9abe1ce7a8", // 0.3.0 to 0.5.2
        "316be767023a97538c7f0478f9d8fd5e3c8a8e837a0b6e0e49da11b644e93074", // 0.5.3
        "79997c43f47f02cfecf2b95b3a10ff607698bec1c362dafbd938fa0c14ccaca2", // 0.7.0
        "de537f54bbd0f0c071573a210e1a6fc404632e62b2c621ab031044fa58d0dfdf", // after 0.7.0, names Settings > AI Agents
    ]

    /// Whether the agent still has the skill as the app wrote it, so it reads the meetings without the plugin.
    static func isUntouched(for agent: FluidServeSkillInstaller.Agent, home: URL) -> Bool {
        let ours = self.ours(for: agent, home: home)
        return !ours.isEmpty && ours.allSatisfy { self.isKnown($0.text) }
    }

    private static func isKnown(_ text: String) -> Bool { self.knownTexts.contains(self.fingerprint(text) ?? "") }

    private static func ours(for agent: FluidServeSkillInstaller.Agent, home: URL) -> [(file: URL, text: String)] {
        [FluidServeSkill.name, FluidServeSkill.legacyName].compactMap { name in
            let file = FluidServeSkillInstaller.skillFile(for: agent, home: home, name: name)
            guard let text = try? String(contentsOf: file, encoding: .utf8),
                  FluidServeSkill.isOurs(text, ownerBundleIdentifier: AppBrand.bundleIdentifier) else { return nil }
            return (file, text)
        }
    }

    /// Returns the file that stays because a person changed it, or because it could not be removed.
    static func retire(for agent: FluidServeSkillInstaller.Agent, home: URL) -> String? {
        let ours = self.ours(for: agent, home: home)
        if let edited = ours.first(where: { !self.isKnown($0.text) }) { return edited.file.path }
        guard let first = ours.first else { return nil }
        do { try FluidServeSkillInstaller.remove(for: agent, home: home) } catch { return first.file.path }
        return nil
    }

    /// The text without the tool's path, the app that wrote it and that app's name, which differ between Macs.
    static func fingerprint(_ text: String) -> String? {
        let lines = text.components(separatedBy: "\n")
        guard let call = lines.first(where: { $0.hasPrefix("'") && $0.hasSuffix("' meet list") }),
              let heading = lines.first(where: { $0.hasPrefix("# ") && $0.hasSuffix(" meetings") }) else { return nil }
        let name = String(heading.dropFirst(2).dropLast(" meetings".count))
        guard !name.isEmpty else { return nil }
        let plain = text.replacingOccurrences(of: call.dropLast(" meet list".count), with: "'TOOL'")
            .replacingOccurrences(of: FluidServeSkill.marker(ownerBundleIdentifier: AppBrand.bundleIdentifier), with: FluidServeSkill.marker(ownerBundleIdentifier: "OWNER"))
            .replacingOccurrences(of: name, with: "APP")
        return SHA256.hash(data: Data(plain.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
