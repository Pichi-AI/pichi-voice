@testable import FluidVoice_Debug
import AppKit
import Foundation
import XCTest

@MainActor
final class MeetingDetectionPromptReportingTests: XCTestCase {
    func testPromptButtonsReportOneAnalyticsOutcomeEach() async throws {
        let prompt = MeetingDetectionPromptController.shared
        let defaults = SettingsStore.shared.defaults
        let original = defaults.object(forKey: SettingsStore.Keys.fluidMeetEnabled)
        let previousReport = prompt.reportPrompt
        let previousStart = prompt.onStart
        let previousDismiss = prompt.onDismiss
        let previousTimeout = prompt.onTimeout
        defer {
            prompt.reportPrompt = previousReport
            prompt.onStart = previousStart
            prompt.onDismiss = previousDismiss
            prompt.onTimeout = previousTimeout
            defaults.set(original, forKey: SettingsStore.Keys.fluidMeetEnabled)
        }
        defaults.set(true, forKey: SettingsStore.Keys.fluidMeetEnabled)
        var reports: [AnalyticsMeetingPrompt] = []
        var dismissed: [UUID] = []
        prompt.reportPrompt = { reports.append($0) }
        prompt.onDismiss = { dismissed.append($0) }
        prompt.onTimeout = { _ in }

        let first = self.zoomRequest()
        prompt.present(first)
        XCTAssertEqual(prompt.request?.episodeID, first.episodeID, "The prompt must be visible")
        prompt.dismissTapped()
        XCTAssertEqual(reports, [AnalyticsMeetingPrompt(meetingApp: "zoom", detection: .app, kind: .record, outcome: .dismissed)])
        XCTAssertEqual(dismissed, [first.episodeID])

        reports.removeAll()
        let failing = self.zoomRequest()
        prompt.onStart = { _ in throw MeetingCaptureError.microphoneUnavailable }
        prompt.present(failing)
        prompt.startTapped()
        await self.waitForStart(of: prompt)
        XCTAssertEqual(prompt.request?.episodeID, failing.episodeID, "A failed start keeps the prompt open")
        XCTAssertNotNil(prompt.startErrorMessage)
        XCTAssertEqual(reports, [])
        prompt.dismissTapped()
        XCTAssertEqual(reports.map(\.outcome), [.startFailed])

        reports.removeAll()
        let started = self.zoomRequest()
        prompt.onStart = { _ in }
        prompt.present(started)
        prompt.startTapped()
        await self.waitForStart(of: prompt)
        XCTAssertNil(prompt.request)
        XCTAssertEqual(reports.map(\.outcome), [.started])

        reports.removeAll()
        let cancelled = self.zoomRequest()
        prompt.present(cancelled)
        XCTAssertEqual(prompt.request?.episodeID, cancelled.episodeID, "The prompt must be visible")
        prompt.cancelForFeatureDisable()
        XCTAssertNil(prompt.request)
        XCTAssertEqual(reports.map(\.outcome), [.cancelled])
        prompt.dismissTapped()
        XCTAssertEqual(reports.map(\.outcome), [.cancelled], "A closed suggestion is reported once")
    }

    private func zoomRequest() -> MeetingAutoDetector.PromptRequest {
        MeetingAutoDetector.PromptRequest(
            episodeID: UUID(),
            bundleIdentifier: NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "us.zoom.xos",
            pid: 42,
            tier: .nativeTier1,
            communicationModuleID: "zoom"
        )
    }

    private func waitForStart(of prompt: MeetingDetectionPromptController) async {
        var turns = 0
        while prompt.isStarting, turns < 1_000 {
            turns += 1
            await Task.yield()
        }
        XCTAssertFalse(prompt.isStarting)
    }
}
