import Foundation

/// `pichivoice mcp`: serves one agent over standard input and output until it closes them.
/// There is nothing to configure here: what may be read is decided only in the application.
func serveAgents(options: [String], bundleIdentifier: String, executable: URL) -> Int32 {
    guard options.isEmpty else {
        FileHandle.standardError.write(Data("`mcp` takes no options. Access is set in the application's settings > AI Agents.\n".utf8))
        return 2
    }
    let info = NSDictionary(contentsOf: executable.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Info.plist", isDirectory: false))
    let appName = info?["CFBundleDisplayName"] as? String ?? "Pichi Voice"
    let library = PichiAgentLibrary(
        appName: appName, meetingsRoot: FluidServeMeetings.defaultRoot(storageNamespace: bundleIdentifier),
        preference: { FluidServeMeetings.appPreference($0, bundleIdentifier: bundleIdentifier) }
    )
    PichiAgentServer(
        title: appName, version: info?["CFBundleShortVersionString"] as? String ?? "0",
        instructions: PichiAgentTools.instructions(appName: appName), tools: PichiAgentTools.catalogue(appName: appName),
        call: library.answer(tool:arguments:)
    ).runOnStandardStreams()
    return 0
}
