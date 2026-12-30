#if os(macOS)
import Foundation
import XCTest

final class MeetingBrowserHostBundleTests: XCTestCase {
    private func bundledHost() throws -> URL {
        let host = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/pichi-meeting-host")
        let values = try host.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isExecutableKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, values.isExecutable == true else {
            throw CocoaError(.executableNotLoadable)
        }
        return host
    }

    func testAppEmbedsTheStandaloneMacHostWithItsOwnIdentifier() throws {
        let host = try self.bundledHost()
        let info = try XCTUnwrap(CFBundleCopyInfoDictionaryForURL(host as CFURL) as? [String: Any])
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "ai.pichi.voice.meetings")
        XCTAssertEqual(info["CFBundleExecutable"] as? String, host.lastPathComponent)
        XCTAssertEqual(info["PichiMeetingHostUpdateProtocol"] as? String, "shared-executable-lock-v1")
        XCTAssertFalse((info["LSMinimumSystemVersion"] as? String ?? "").isEmpty)
        for field in ["CFBundleVersion", "CFBundleShortVersionString"] {
            let current = try XCTUnwrap(Bundle.main.infoDictionary?[field] as? String)
            XCTAssertFalse(current.isEmpty)
            XCTAssertFalse(current.contains("$("))
            XCTAssertEqual(info[field] as? String, current, field)
        }
    }

    func testBundledHostRefusesDirectLaunchEvenWithASyntacticallyValidOrigin() throws {
        // Exercise the real product before installation. It must reject this
        // caller before looking for a Chrome profile, manifest or live socket.
        let host = Process()
        host.executableURL = try self.bundledHost()
        host.arguments = ["chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/"]
        host.environment = [:]
        host.standardInput = FileHandle.nullDevice
        let output = Pipe()
        host.standardOutput = output
        let finished = self.expectation(description: "The unregistered host exits")
        host.terminationHandler = { _ in finished.fulfill() }
        try host.run()
        self.wait(for: [finished], timeout: 5)
        if host.isRunning {
            host.terminate()
            host.waitUntilExit()
            return XCTFail("The host waited for Native Messaging input after an invalid launch")
        }
        XCTAssertEqual(host.terminationReason, .exit)
        XCTAssertEqual(host.terminationStatus, EXIT_FAILURE)
        XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }
}
#endif
