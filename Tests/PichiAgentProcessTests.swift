import Darwin
import Foundation

/// The real `pichivoice mcp` inside an invented application: what an agent gets when it starts the helper
/// itself, chooses its arguments and environment, or leaves in the middle of a message.
@main struct PichiAgentProcessTests {
    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        let manager = FileManager.default
        guard let physical = realpath(manager.temporaryDirectory.path, nil) else { throw CocoaError(.fileReadUnknown) }
        defer { free(physical) }
        let base = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("pichi-agent-process-" + UUID().uuidString)
        let name = "ai.pichi.agent-process-fixture." + UUID().uuidString.lowercased()
        let support = FluidServeMeetings.defaultRoot(storageNamespace: name).deletingLastPathComponent()
        precondition(support.lastPathComponent == name && !manager.fileExists(atPath: support.path), "The invented library must be new")
        let contents = base.appendingPathComponent("Fixture.app/Contents")
        let tool = contents.appendingPathComponent("Helpers/pichivoice")
        for folder in [tool.deletingLastPathComponent(), support.appendingPathComponent("Meetings"), support.appendingPathComponent("Profiles")] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? manager.removeItem(at: base); try? manager.removeItem(at: support) }
        try manager.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: tool)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": name, "CFBundleDisplayName": "Fixture Voice",
                                                              "CFBundleShortVersionString": "9.8.7"], format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        guard let defaults = UserDefaults(suiteName: name) else { throw CocoaError(.featureUnsupported) }
        defer { defaults.removePersistentDomain(forName: name); CFPreferencesAppSynchronize(name as CFString) }
        func set(_ value: Any?, _ key: String) { defaults.set(value, forKey: key); CFPreferencesAppSynchronize(name as CFString) }

        var checks = 0
        func check(_ value: Bool, _ message: String) {
            precondition(value, message)
            checks += 1
        }
        /// Everything the helper answers to `input` before it ends by itself.
        func run(_ arguments: [String] = ["mcp"], environment: [String: String] = [:], input: String) throws -> (code: Int32, output: String) {
            let process = Process(), stdin = Pipe(), output = base.appendingPathComponent("output-" + UUID().uuidString)
            try Data().write(to: output)
            process.executableURL = tool
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
            process.standardInput = stdin
            process.standardOutput = try FileHandle(forWritingTo: output)
            process.standardError = FileHandle.nullDevice
            try process.run()
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
            return (self.wait(process), try String(contentsOf: output, encoding: .utf8))
        }
        func call(_ tool: String, _ arguments: String = "{}") -> String {
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(arguments)}}"# + "\n"
        }
        let read = call("get_record", #"{"id":"latest"}"#), secret = "полив теплицы"
        set(try JSONSerialization.data(withJSONObject: [["id": UUID().uuidString, "timestamp": 800_000_000, "fileName": "лекция.m4a",
                                                         "duration": 60, "text": "Обсудим " + secret]]), PichiAgentTranscription.preferenceKey)

        let hello = try run(input: #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"# + "\n")
        check(hello.code == 0 && hello.output.contains("Fixture Voice") && hello.output.contains("9.8.7"), "The helper introduces its own application")

        let keys = PichiAgentRecordKind.allCases.map(PichiAgentAccess.key(for:))
        for value in ["YES", "<true/>", "1"] {
            let options = keys.flatMap { ["-" + $0, value] }
            let started = try run(["mcp"] + options, input: read)
            check(started.code == 2 && started.output.isEmpty, "The server does not start with a consent in its arguments")
            let before = try run(options + ["mcp"], input: read)
            check(before.code != 0 && !before.output.contains(secret), "A consent before the command opens nothing")
            let environment = try run(environment: Dictionary(uniqueKeysWithValues: keys.map { ($0, value) }), input: read)
            check(environment.output.contains(#""isError":true"#) && !environment.output.contains(secret), "The environment opens nothing")
        }
        for kind in PichiAgentRecordKind.allCases {
            set(true, PichiAgentAccess.key(for: kind))
            let answer = try run(input: read)
            check(answer.code == 0 && answer.output.contains(secret) == (kind == .transcription), "A stored consent opens its own kind: \(kind)")
            set(nil, PichiAgentAccess.key(for: kind))
        }

        set(true, PichiAgentAccess.transcriptionsKey)
        let marker = support.appendingPathComponent("Profiles/active-profile-v1.json")
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "profileID": "account", "isReadable": true, "generation": "1"]).write(to: marker)
        // Not in the temporary folder: that one is behind a link, which the helper refuses for its own reason.
        let elsewhere = support.appendingPathComponent("Empty home")
        try manager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        for environment in [[:], ["CFFIXED_USER_HOME": elsewhere.path], ["HOME": elsewhere.path]] {
            let closed = try run(environment: environment, input: read)
            check(closed.output.contains("private profile") && !closed.output.contains(secret),
                  "An open account profile closes everything, wherever the environment points: \(environment.keys)")
        }
        try manager.removeItem(at: marker)

        let half = try run(input: read + #"{"jsonrpc":"2.0","id":2,"meth"#)
        check(half.code == 0 && half.output.contains(secret), "Input that ends inside a message ends the helper")

        // The agent dies: nobody reads the answers any more, while its end of the input stays open.
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = tool
        process.arguments = ["mcp"]
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        try stdout.fileHandleForReading.close()
        try stdout.fileHandleForWriting.close()
        try stdin.fileHandleForWriting.write(contentsOf: Data(read.utf8))
        check(self.wait(process) == 0 && process.terminationReason == .exit, "A closed output ends the helper instead of leaving it behind")
        print("Agent server process: \(checks) consent, profile and broken exchange checks passed")
    }

    private static func wait(_ process: Process) -> Int32 {
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        precondition(!process.isRunning, "The helper did not end by itself")
        return process.terminationStatus
    }
}
