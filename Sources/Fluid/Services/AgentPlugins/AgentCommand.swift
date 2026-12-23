import Darwin
import Foundation

/// Runs an AI agent's own command-line program, such as `claude plugin install`, and returns what it said.
/// The program gets no terminal, only the given input, a time limit, and is stopped when the task is cancelled.
nonisolated enum AgentCommand {
    struct Result: Sendable {
        let status: Int32
        let output: Data
        let errors: Data

        /// The last thing the program said, short enough for one line of the page.
        var message: String {
            for data in [self.errors, self.output] {
                let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if let last = lines.last { return String(last.prefix(300)) }
            }
            return ""
        }
    }

    enum Failure: Error, Equatable {
        case couldNotStart(String)
        case timedOut
    }

    /// More than any agent prints for one command. What comes after it is not read.
    static let maximumOutput = 8 * 1024 * 1024

    static func run(_ executable: URL, _ arguments: [String], environment: [String: String], input: Data? = nil, timeout: TimeInterval = 60) async throws -> Result {
        try Task.checkCancellation()
        let running = Running()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Swift.Result { try running.run(executable, arguments, environment: environment, input: input, timeout: timeout) })
                }
            }
        } onCancel: {
            running.stop()
        }
    }

    /// Output goes to files, not pipes: a helper that the program leaves behind can hold a pipe open for hours.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private let process = Process()
        private var started = false
        private var stopped = false

        func run(_ executable: URL, _ arguments: [String], environment: [String: String], input: Data?, timeout: TimeInterval) throws -> Result {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-command-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let files = ["output", "errors"].map { folder.appendingPathComponent($0) }
            for file in files { FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
            let handles = try files.map { try FileHandle(forWritingTo: $0) }
            defer { handles.forEach { try? $0.close() } }

            var source = FileHandle.nullDevice
            if let input {
                let file = folder.appendingPathComponent("input")
                try input.write(to: file)
                source = try FileHandle(forReadingFrom: file)
            }

            let finished = DispatchSemaphore(value: 0)
            self.process.executableURL = executable
            self.process.arguments = arguments
            self.process.environment = environment
            // Not a project folder, so an agent reads only the person's own settings.
            self.process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
            self.process.standardInput = source
            self.process.standardOutput = handles[0]
            self.process.standardError = handles[1]
            self.process.terminationHandler = { _ in finished.signal() }
            try self.start()

            let inTime = finished.wait(timeout: .now() + timeout) == .success
            if !inTime {
                self.process.terminate()
                if finished.wait(timeout: .now() + 2) != .success { kill(self.process.processIdentifier, SIGKILL) }
            }
            self.process.waitUntilExit()
            if self.lock.withLock({ self.stopped }) { throw CancellationError() }
            guard inTime else { throw Failure.timedOut }
            let contents = try files.map { file in
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                return try handle.read(upToCount: AgentCommand.maximumOutput) ?? Data()
            }
            return Result(status: self.process.terminationStatus, output: contents[0], errors: contents[1])
        }

        private func start() throws {
            try self.lock.withLock {
                if self.stopped { throw CancellationError() }
                do { try self.process.run() } catch { throw Failure.couldNotStart(error.localizedDescription) }
                self.started = true
            }
        }

        func stop() {
            self.lock.withLock {
                self.stopped = true
                guard self.started, self.process.isRunning else { return }
                self.process.terminate()
                let process = self.process
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }
}
