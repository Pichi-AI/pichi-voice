import ApplicationServices
import AVFoundation
import Darwin
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Run alone in an isolated regression host. Observe the production detector's
/// decision, without presenting a panel, starting a recording or opening audio.
@MainActor
final class MeetingInputLiveAcceptanceTests: XCTestCase {
    private enum Failure: Error { case configuration, output }

    private final class Gate: DetectionActivityGate {
        let isIdle = true
        func preflightPasses() -> Bool { false }
        func preflightState() -> DetectionPreflightState { .needsSetup(.microphone) }
    }

    private struct Run {
        let folder: URL
        let seconds: Int
        let expected: ClosedRange<Int>
        let app: String?

        init(_ env: [String: String]) throws {
            guard let path = env["TEST_MEETING_INPUT_OUTPUT"], path.hasPrefix("/"),
                  let duration = Int(env["TEST_MEETING_INPUT_SECONDS"] ?? "90"), (5...300).contains(duration),
                  let low = Int(env["TEST_MEETING_INPUT_MIN"] ?? "0"),
                  let high = Int(env["TEST_MEETING_INPUT_MAX"] ?? "1000"), (0...1000).contains(low), (low...1000).contains(high)
            else { throw Failure.configuration }
            let app = env["TEST_MEETING_INPUT_APP"]
            if let app, !["zoom", "chrome", "safari", "other"].contains(app) { throw Failure.configuration }
            self.folder = URL(fileURLWithPath: path, isDirectory: true)
            self.seconds = duration
            self.expected = low...high
            self.app = app
        }

        func openReport() throws -> FileHandle {
            let path = self.folder.path
            guard self.folder.resolvingSymlinksInPath().standardizedFileURL.path == path,
                  !FileManager.default.fileExists(atPath: self.stopPath)
            else { throw Failure.output }
            let directory = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw Failure.output }
            defer { close(directory) }
            var info = stat()
            guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw Failure.output }
            let fd = openat(directory, "events.jsonl", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.output }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        var stopPath: String { self.folder.appendingPathComponent("stop").path }
    }

    private static func app(_ bundle: String) -> String {
        switch bundle {
        case "us.zoom.xos": "zoom"
        case "com.google.Chrome": "chrome"
        case "com.apple.Safari": "safari"
        default: "other"
        }
    }

    func testLiveDetectorPromptEvents() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["TEST_MEETING_INPUT_LIVE"] == "1" else {
            throw XCTSkip("Opt-in live call detection, requires a private output directory and a controlled session.")
        }
        let run = try Run(env)
        let report = try run.openReport()
        defer { try? report.close() }
        let service = MeetingCallObservationService()
        let detector = MeetingAutoDetector(
            workspaceEvents: WorkspaceEventsMonitor(),
            micActivity: CoreAudioMicActivitySignal(),
            audioProcessActivity: CoreAudioProcessActivityProvider(),
            windowSnapshotProvider: CGWindowSnapshotProvider(),
            browserTabReader: MeetingModuleBrowserTabReader(),
            activityGate: Gate(),
            clock: SystemClock(),
            isNativeDetectionEnabled: { true },
            isBrowserDetectionEnabled: { true },
            rejectionLogger: { _ in }
        )
        var count = 0
        var failed = false
        var unexpected = false
        let start = DiagnosticProcessCPUTime.capture()
        func emit(_ event: String, app: String? = nil) {
            let uptime = clock_gettime_nsec_np(CLOCK_MONOTONIC)
            var row: [String: Any] = ["event": event, "uptimeNS": uptime, "prompts": count]
            if let app { row["app"] = app }
            if event == "ready" {
                row["ax"] = AXIsProcessTrusted()
                row["screen"] = CGPreflightScreenCaptureAccess()
                row["mic"] = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                row["gate"] = "setup-only"
            }
            if let start, let cpu = DiagnosticProcessCPUTime.capture()?.milliseconds(since: start) {
                row["hostCPUms"] = cpu
            }
            var usage = rusage()
            if getrusage(RUSAGE_SELF, &usage) == 0 { row["hostPeakRSSBytes"] = usage.ru_maxrss }
            do {
                var data = try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
                data.append(10)
                try report.write(contentsOf: data)
            } catch { failed = true }
        }
        detector.onPromptRequested = { request in
            count += 1
            let app = Self.app(request.bundleIdentifier)
            if let target = run.app, app != target { unexpected = true }
            emit("prompt", app: app)
        }
        detector.onEpisodeInvalidated = { _ in emit("withdrawn") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(run.seconds))
        service.attachDetection(detector)
        emit("ready")
        while ContinuousClock.now < deadline, !Task.isCancelled, !failed,
              count <= run.expected.upperBound, !unexpected,
              !FileManager.default.fileExists(atPath: run.stopPath) {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { break }
        }
        await service.shutdown()
        detector.onPromptRequested = nil
        detector.onEpisodeInvalidated = nil
        emit(Task.isCancelled ? "cancelled" : "stopped")
        try Task.checkCancellation()
        XCTAssertFalse(service.hasDetectionDriver)
        XCTAssertFalse(failed, "Could not persist the live observation")
        XCTAssertFalse(unexpected, "A different app generated a prompt")
        XCTAssertTrue(run.expected.contains(count), "Observed \(count) prompts, expected \(run.expected)")
    }

    func testObservationBoundsAndRedaction() throws {
        let key = "TEST_MEETING_INPUT_OUTPUT"
        XCTAssertThrowsError(try Run([:]))
        XCTAssertThrowsError(try Run([key: "relative"]))
        for invalid in ["0", "4", "301", "bad"] {
            XCTAssertThrowsError(try Run([key: "/private/tmp", "TEST_MEETING_INPUT_SECONDS": invalid]))
        }
        XCTAssertThrowsError(try Run([key: "/private/tmp", "TEST_MEETING_INPUT_MIN": "2", "TEST_MEETING_INPUT_MAX": "1"]))
        XCTAssertThrowsError(try Run([key: "/private/tmp", "TEST_MEETING_INPUT_APP": "private.app"]))
        let quiet = try Run([key: "/private/tmp", "TEST_MEETING_INPUT_MAX": "0"])
        XCTAssertEqual(quiet.expected, 0...0)
        XCTAssertEqual(Self.app("com.google.Chrome"), "chrome")
        XCTAssertEqual(Self.app("us.zoom.xos"), "zoom")
        XCTAssertEqual(Self.app("com.apple.Safari"), "safari")
        XCTAssertEqual(Self.app("private.app"), "other")
    }

    func testReportIsFreshAndPrivate() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try Run(["TEST_MEETING_INPUT_OUTPUT": folder.path])
        let stop = folder.appendingPathComponent("stop")
        try Data().write(to: stop)
        XCTAssertThrowsError(try run.openReport())
        try FileManager.default.removeItem(at: stop)
        let report = try run.openReport()
        try report.write(contentsOf: Data("fixture".utf8))
        try report.close()
        XCTAssertThrowsError(try run.openReport())
        let url = folder.appendingPathComponent("events.jsonl")
        XCTAssertEqual(try Data(contentsOf: url), Data("fixture".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }
}
