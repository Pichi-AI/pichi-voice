import Darwin
import Foundation

/// `pichivoice mcp`: serves one agent over standard input and output until it closes them.
/// There is nothing to configure here: what may be read is decided only in the application.
func serveAgents(options: [String], bundleIdentifier: String, executable: URL) -> Int32 {
    guard options.isEmpty else {
        FileHandle.standardError.write(Data("`mcp` takes no options. Access is set in the application's settings > AI Agents.\n".utf8))
        return 2
    }
    guard let meetingsRoot = accountMeetingsRoot(storageNamespace: bundleIdentifier) else {
        FileHandle.standardError.write(Data("The home folder of this account is not known.\n".utf8))
        return 2
    }
    let info = NSDictionary(contentsOf: executable.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Info.plist", isDirectory: false))
    let appName = info?["CFBundleDisplayName"] as? String ?? "Pichi Voice"
    let preference: (String) -> Any? = { FluidServeMeetings.appPreference($0, bundleIdentifier: bundleIdentifier) }
    let bridge = PichiAgentAppBridge(preference: preference, appName: appName)
    let library = PichiAgentLibrary(
        appName: appName, meetingsRoot: meetingsRoot,
        preference: preference,
        transcribe: bridge.transcribe(path:),
        liveCall: bridge.liveMeeting(session:since:)
    )
    PichiAgentServer(
        title: appName, version: info?["CFBundleShortVersionString"] as? String ?? "0",
        instructions: PichiAgentTools.instructions(appName: appName), tools: PichiAgentTools.catalogue(appName: appName),
        call: library.answer(tool:arguments:)
    ).runOnStandardStreams()
    return 0
}

/// The folder of `FluidServeMeetings.defaultRoot`, from the account record instead of `FileManager`, which follows
/// `CFFIXED_USER_HOME`. The settings do not follow it, so an agent that sets it would be shown the file
/// transcriptions kept there while the mark of an open account profile is looked for in another folder.
private func accountMeetingsRoot(storageNamespace: String) -> URL? {
    guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
    return URL(fileURLWithPath: String(cString: home), isDirectory: true)
        .appendingPathComponent("Library/Application Support/\(storageNamespace)/Meetings", isDirectory: true)
}
