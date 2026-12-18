@testable import FluidVoice_Debug
import AppKit
import Foundation
import XCTest

@MainActor
final class MeetingDetectionPromptReportingTests: XCTestCase {
    func testPromptButtonsReportOneAnalyticsOutcomeEach() async throws {
        let prompt = self.isolatedPrompt()
        var reports: [AnalyticsMeetingPrompt] = []
        var dismissed: [UUID] = []
        prompt.reportPrompt = { reports.append($0) }
        prompt.onDismiss = { dismissed.append($0) }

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

    func testSuggestionClosedWithoutStartReportsWhy() throws {
        let prompt = self.isolatedPrompt()
        var reports: [AnalyticsMeetingPrompt] = []
        var setups: [UUID] = []
        prompt.reportPrompt = { reports.append($0) }
        prompt.onSetup = { setups.append($0) }

        let ended = self.zoomRequest()
        prompt.present(ended)
        XCTAssertEqual(prompt.request?.episodeID, ended.episodeID, "The prompt must be visible")
        prompt.invalidateEpisode(ended.episodeID)
        XCTAssertNil(prompt.request)
        XCTAssertEqual(reports.map(\.outcome), [.callEnded])

        reports.removeAll()
        let replaced = self.zoomRequest(), next = self.zoomRequest()
        prompt.present(replaced)
        prompt.present(next)
        XCTAssertEqual(prompt.request?.episodeID, next.episodeID, "The newer call replaces the suggestion")
        prompt.dismissForSourceSelection()
        XCTAssertNil(prompt.request)
        XCTAssertEqual(reports.map(\.outcome), [.replaced, .replaced], "A newer call and the source picker both replace a suggestion")

        reports.removeAll()
        var setupRequest = self.zoomRequest()
        setupRequest.cta = .setup
        prompt.present(setupRequest)
        prompt.startTapped()
        XCTAssertNil(prompt.request)
        XCTAssertEqual(setups, [setupRequest.episodeID])
        XCTAssertEqual(reports, [AnalyticsMeetingPrompt(meetingApp: "zoom", detection: .app, kind: .setup, outcome: .setup)])

        reports.removeAll()
        let silenced = self.zoomRequest()
        prompt.present(silenced)
        prompt.dontShowAgainTapped()
        XCTAssertNil(prompt.request)
        XCTAssertFalse(SettingsStore.shared.meetingAutoDetectEnabled)
        XCTAssertEqual(reports.map(\.outcome), [.dontShowAgain])
    }

    private func isolatedPrompt() -> MeetingDetectionPromptController {
        let prompt = MeetingDetectionPromptController.shared
        let defaults = SettingsStore.shared.defaults
        let keys = [SettingsStore.Keys.fluidMeetEnabled, SettingsStore.Keys.meetingAutoDetectEnabled]
        let originals = keys.map { defaults.object(forKey: $0) }
        let previousReport = prompt.reportPrompt
        let previousStart = prompt.onStart
        let previousDismiss = prompt.onDismiss
        let previousTimeout = prompt.onTimeout
        let previousSetup = prompt.onSetup
        self.addTeardownBlock { @MainActor in
            prompt.cancelForFeatureDisable()
            prompt.reportPrompt = previousReport
            prompt.onStart = previousStart
            prompt.onDismiss = previousDismiss
            prompt.onTimeout = previousTimeout
            prompt.onSetup = previousSetup
            for (key, original) in zip(keys, originals) { defaults.set(original, forKey: key) }
        }
        defaults.set(true, forKey: SettingsStore.Keys.fluidMeetEnabled)
        prompt.onTimeout = { _ in }
        prompt.onSetup = { _ in }
        return prompt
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
