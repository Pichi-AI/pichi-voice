@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingRecordingSourcePromptLoggingTests: XCTestCase {
    private var originalFeature: Any?

    override func setUp() {
        super.setUp()
        self.originalFeature = SettingsStore.shared.defaults.object(forKey: SettingsStore.Keys.fluidMeetEnabled)
        SettingsStore.shared.defaults.set(false, forKey: SettingsStore.Keys.fluidMeetEnabled)
    }

    override func tearDown() {
        if let originalFeature = self.originalFeature {
            SettingsStore.shared.defaults.set(originalFeature, forKey: SettingsStore.Keys.fluidMeetEnabled)
        } else {
            SettingsStore.shared.defaults.removeObject(forKey: SettingsStore.Keys.fluidMeetEnabled)
        }
        super.tearDown()
    }

    func testRefusedPromptStartIsLoggedWithCodeOnly() async {
        var defaults = MeetingRecordingDefaults.unconfigured
        defaults.mode = .onlineCall
        defaults.applicationAudioScope = .selectedApplication
        let application = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", processID: 42, displayName: "Private call window")
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "mic", coreAudioUID: "mic", displayName: "Private microphone")
        let snapshot = MeetingRecordingSourceSnapshot(
            defaults: defaults,
            applications: [application],
            microphones: MeetingMicrophoneCatalogSnapshot(identities: [microphone], defaultCoreAudioUID: "mic"),
            selectedApplication: application,
            selectedMicrophoneID: "mic"
        )
        var lines: [String] = []
        var reports: [Error] = []

        do {
            try await MeetingRecordingSourcePromptController.startSnapshot(
                snapshot,
                log: { lines.append($0) },
                report: { reports.append($0) }
            )
            XCTFail("A disabled meeting feature must refuse the start")
        } catch {
            XCTAssertEqual(error as? MeetingCoordinatorError, .featureDisabled)
        }

        let code = MeetingSessionFailure.diagnosticCode(for: MeetingCoordinatorError.featureDisabled)
        XCTAssertEqual(lines, [
            "Meeting start_configuration outcome=failed source=prompt mode=onlineCall scope=selectedApplication errorCode=\(code)",
        ])
        XCTAssertFalse(lines.contains { $0.contains("Private") })
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first as? MeetingCoordinatorError, .featureDisabled)
    }
}
