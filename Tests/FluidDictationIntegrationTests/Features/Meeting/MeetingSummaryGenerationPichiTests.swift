@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi rules on top of the app-wide template summary job: encrypted meetings, private profile
/// changes, the meeting language, the resumed Summary tab, the workflow lock and checkpoint rules.
@MainActor
final class MeetingSummaryGenerationPichiTests: XCTestCase {
    func testEncryptedMeetingSummaryIsShownAfterRefreshAndNeverWritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PichiSummaryJob-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (remote, transport) = self.remoteService()
        defer { transport.invalidateAndCancel() }
        let store = MeetingSessionStore(rootDirectory: root)
        let generation = MeetingSummaryGeneration(store: store, remoteService: remote, activity: MeetingSummaryActivityCoordinator())
        let plain = self.session()
        var encrypted = plain
        encrypted.requiresEncryptedPersistence = true
        // The meeting folder exists, so a summary file could be written if the job tried.
        let directory = try await store.sessionDirectory(for: plain.id)

        generation.summarize(session: encrypted, kind: .executive, route: self.route(host: "gateway.example"), customPrompt: "")
        try await self.waitUntilIdle(generation)
        XCTAssertNil(generation.error)
        XCTAssertEqual(generation.savedRevision, 1)

        let controller = MeetingSummaryController(store: store, summaryGeneration: generation)
        await controller.refresh(session: encrypted, kind: .executive)
        XCTAssertEqual(controller.output, "Release agreed", "A refresh shows the job's in-memory summary")
        XCTAssertFalse(controller.outputIsOutdated)
        await controller.refresh(session: plain, kind: .executive)
        XCTAssertEqual(controller.output, "", "The meeting folder holds no summary")
        XCTAssertEqual(try self.summaryFiles(in: directory), [])

        // Control: the same job for an unencrypted copy writes into this folder.
        generation.summarize(session: plain, kind: .executive, route: self.route(host: "gateway.example"), customPrompt: "")
        try await self.waitUntilIdle(generation)
        XCTAssertEqual(try self.summaryFiles(in: directory), ["manual-summary-executive.json"])
    }

    func testTheTemplateNamesTheNotesItSendsOnlyWhenThereAreNotes() {
        let transcriptOnly = AppLocalization.format("Transcript sent to %@ (%@) · Audio stays on your Mac", "Cloud", "cloud.example")
        let withNotes = AppLocalization.format("Transcript and notes sent to %@ (%@) · Audio stays on your Mac", "Cloud", "cloud.example")
        XCTAssertNotEqual(transcriptOnly, withNotes)
        XCTAssertEqual(MeetingSummaryView.destination(provider: "Cloud", host: "cloud.example", notes: "- budget"), withNotes)
        for empty in [nil, "", " \n"] {
            XCTAssertEqual(MeetingSummaryView.destination(provider: "Cloud", host: "cloud.example", notes: empty), transcriptOnly)
        }
    }

    func testTheSummaryWithSourcesSaysThatItLeavesTheNotesOut() {
        let source = "Your notes are not used here: every conclusion must point to the transcript. Templates and custom prompts read them too."
        XCTAssertEqual(PichiMeetingSummaryView.notesNotice("- budget"), AppLocalization.text(source))
        XCTAssertNotEqual(AppLocalization.text(source, language: .russian, bundle: .main), source)
        for empty in [nil, "", " \n"] { XCTAssertNil(PichiMeetingSummaryView.notesNotice(empty)) }
    }

    func testProfileChangeCancelsTheRunningJobAndForgetsEncryptedSummaries() async throws {
        let (remote, transport) = self.remoteService()
        defer { transport.invalidateAndCancel() }
        let activity = MeetingSummaryActivityCoordinator()
        let generation = self.generation(remote, activity: activity)
        let session = self.session(encrypted: true)
        generation.summarize(session: session, kind: .executive, route: self.route(host: "gateway.example"), customPrompt: "")
        try await self.waitUntilIdle(generation)
        XCTAssertNotNil(generation.memoryOnlySummary(sessionID: session.id, kind: .executive))
        try await generation.prepareForPrivateProfileTransition()
        XCTAssertNil(generation.memoryOnlySummary(sessionID: session.id, kind: .executive), "The next profile never sees this summary")

        let started = self.expectation(description: "The provider request is in flight")
        started.assertForOverFulfill = false
        HeldSummaryURLProtocol.started = started
        defer { HeldSummaryURLProtocol.started = nil }
        generation.summarize(session: session, kind: .executive, route: self.route(host: HeldSummaryURLProtocol.host), customPrompt: "")
        XCTAssertTrue(generation.isRunning)
        XCTAssertNotNil(activity.selectionLock)
        await self.fulfillment(of: [started], timeout: 5)
        try await generation.prepareForPrivateProfileTransition()
        XCTAssertFalse(generation.isRunning, "The profile change waits for the cancelled job to end")
        XCTAssertNil(generation.request)
        XCTAssertNil(generation.error, "Cancellation is not shown as a failure")
        XCTAssertNil(activity.selectionLock, "The model choice unlocks once the job has ended")
        XCTAssertEqual(generation.savedRevision, 1, "The cancelled job saved nothing")
    }

    func testClosedProfileAdmissionStartsNoJob() {
        let previous = PrivateProfileStorage.current
        let previousAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(previous)
            if !previousAdmitted { PrivateProfileStorage.closeAdmission() }
        }
        let (remote, transport) = self.remoteService()
        defer { transport.invalidateAndCancel() }
        let activity = MeetingSummaryActivityCoordinator()
        let generation = self.generation(remote, activity: activity)
        PrivateProfileStorage.closeAdmission()
        generation.summarize(session: self.session(encrypted: true), kind: .executive, route: self.route(host: "gateway.example"), customPrompt: "")
        XCTAssertFalse(generation.isRunning)
        XCTAssertNil(generation.request)
        XCTAssertNil(activity.selectionLock, "A refused job takes no model selection lease")
    }

    func testMeetingLanguageReachesTheProviderRequest() async throws {
        let (remote, transport) = self.remoteService()
        defer { transport.invalidateAndCancel() }
        let generation = self.generation(remote, activity: MeetingSummaryActivityCoordinator())
        for code in ["ru", "fr"] {
            let session = self.session(languageCode: code, encrypted: true)
            // This test double host answers with the request body it received.
            generation.summarize(session: session, kind: .executive, route: self.route(host: "language-request.example"), customPrompt: "")
            try await self.waitUntilIdle(generation)
            let echo = try XCTUnwrap(generation.memoryOnlySummary(sessionID: session.id, kind: .executive)?.text, code)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(echo.utf8)) as? [String: Any], code)
            let system = try XCTUnwrap((request["messages"] as? [[String: Any]])?.first?["content"] as? String, code)
            let language = try XCTUnwrap(MeetingSummaryInput.transcriptLanguageName(code), code)
            XCTAssertTrue(system.contains("Required output language: \(language)."), code)
        }
    }

    /// The init seeding and the canvas's initial tab call these rules; the SwiftUI wiring itself is not unit-reachable.
    func testResumedMeetingOpensSummaryWhileALiveGroundedSummaryWins() {
        let resumed = self.session()
        let grounded = self.session()
        XCTAssertEqual(MeetingTranscriptionView.summarySessionSelection(active: nil, selectedID: resumed.id,
            history: [grounded, resumed], resumed: nil)?.id, resumed.id, "Resuming selects the job's meeting")
        XCTAssertEqual(MeetingResultCanvas.visibleDocumentSection(selected: .summary, sessionID: resumed.id,
            activeSummarySessionID: nil), .summary, "Resuming opens the Summary tab")
        XCTAssertEqual(MeetingTranscriptionView.summarySessionSelection(active: grounded, selectedID: resumed.id,
            history: [grounded, resumed], resumed: nil)?.id, grounded.id, "A running grounded summary keeps its meeting on screen")
        XCTAssertEqual(MeetingResultCanvas.visibleDocumentSection(selected: .transcript, sessionID: grounded.id,
            activeSummarySessionID: grounded.id), .summary)
    }

    func testTemplateJobLocksTheWorkflowOnlyForItsOwnMeeting() {
        let meeting = UUID()
        XCTAssertTrue(MeetingSummaryWorkflowView.templatesBusy(controllerBusy: false, runningSessionID: meeting, sessionID: meeting))
        XCTAssertFalse(MeetingSummaryWorkflowView.templatesBusy(controllerBusy: false, runningSessionID: UUID(), sessionID: meeting))
        XCTAssertFalse(MeetingSummaryWorkflowView.templatesBusy(controllerBusy: false, runningSessionID: nil, sessionID: nil))
        XCTAssertTrue(MeetingSummaryWorkflowView.templatesBusy(controllerBusy: true, runningSessionID: nil, sessionID: meeting))
    }

    func testCaseMatchingSurvivesTheDigestOnlyCheckpointRestore() throws {
        let exact = SettingsStore.CustomDictionaryEntry(id: UUID(), triggers: ["AM"], replacement: "am", caseSensitive: true)
        let saved = MeetingFinalProcessingConfiguration(customDictionaryRewritingEnabled: true, customDictionaryEntries: [exact])
        let header = try JSONDecoder().decode(MeetingFinalProcessingConfiguration.self, from: JSONEncoder().encode(saved))
        XCTAssertTrue(header.customDictionaryEntries.isEmpty, "The checkpoint header keeps only the rules' digest")
        XCTAssertEqual(header.identityFingerprint, saved.identityFingerprint)
        XCTAssertEqual(try header.restoringDictionary([exact]), saved)
        var broad = exact
        broad.caseSensitive = false
        XCTAssertThrowsError(try header.restoringDictionary([broad])) {
            XCTAssertEqual($0 as? MeetingRetainedProcessingCheckpoint.Failure, .changedConfiguration,
                           "A rule whose case matching changed cannot resume the attempt")
        }
    }

    // MARK: - Helpers

    /// The held host never answers; every other host goes to the provider test double.
    /// main 0.5.3 logs and reports failed summaries; on-device summaries run in the parent's app-wide job.
    func testFailedOnDeviceSummaryLogsItsRouteAndReportsTheError() async throws {
        var lines: [String] = []
        var reports: [String] = []
        let generation = MeetingSummaryGeneration(
            logger: { lines.append($0) }, errorReporter: { reports.append(MeetingSessionFailure.diagnosticCode(for: $0)) })
        var session = self.session()
        // Without speech the job fails before any model loads.
        session.transcriptSegments = []
        session.audioTracks = []
        let model = PrivateAIRegisteredModel(
            displayName: "Fixture", detail: "", isEnabled: true, parameterCount: "", recommendedMemoryGB: nil,
            artifact: PrivateAIModelArtifact(identifier: "fixture-summary-model", filename: "fixture-summary-model"))
        generation.summarizeOnDevice(session: session, kind: .executive, model: model, customPrompt: "", thinking: false)
        XCTAssertTrue(generation.isRunning)
        try await self.waitUntilIdle(generation)
        let code = "\((MeetingPostProcessingError.invalidOutput as NSError).domain).invalidOutput"
        let described = AnalyticsModelDescriptor(provider: MeetingSummaryOnDevice.providerID, model: model.id)
        XCTAssertEqual(lines, ["Meeting summary outcome=failed kind=manual route=on_device provider=\(described.provider) "
            + "model=\(described.model) session=\(session.id) errorCode=\(code)"])
        XCTAssertEqual(reports, [code])
        XCTAssertEqual(generation.error, MeetingPostProcessingError.invalidOutput.localizedDescription)
    }

    private func remoteService() -> (MeetingSummaryRemoteService, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldSummaryURLProtocol.self, MeetingSummaryURLProtocol.self]
        let transport = URLSession(configuration: configuration)
        return (MeetingSummaryRemoteService(session: transport), transport)
    }

    /// Encrypted and refused jobs never use the store, so its folder is never created.
    private func generation(_ remote: MeetingSummaryRemoteService, activity: MeetingSummaryActivityCoordinator) -> MeetingSummaryGeneration {
        let unused = FileManager.default.temporaryDirectory.appendingPathComponent("PichiSummaryJob-unused-\(UUID().uuidString)", isDirectory: true)
        return MeetingSummaryGeneration(store: MeetingSessionStore(rootDirectory: unused), remoteService: remote, activity: activity)
    }

    private func route(host: String) -> MeetingSummaryRoute {
        MeetingSummaryRoute(
            providerID: "fixture",
            providerName: "Fixture",
            modelID: "summary-model",
            baseURL: "https://\(host)/v1",
            apiKey: "fixture-key-never-persist",
            reasoning: .init(parameterName: "enable_thinking", parameterValue: "false"),
            supportsTemperature: false
        )
    }

    private func waitUntilIdle(_ generation: MeetingSummaryGeneration) async throws {
        for _ in 0..<500 {
            if !generation.isRunning { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("The summary job did not end within five seconds")
    }

    private func summaryFiles(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("manual-summary-") }.sorted()
    }

    private func session(languageCode: String = "ru", encrypted: Bool = false) -> MeetingSession {
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "fixture", displayName: "Mic")
        var session = MeetingSession(configuration: .init(mode: .inRoom, title: "Synthetic meeting", languageCode: languageCode, microphone: microphone),
                                     timebase: .init(startedHostTime: 1, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                                     firstPresentationTime: .init(value: 0, timescale: 1000)))
        let trackID = UUID()
        session.audioTracks = [.init(id: trackID, kind: .microphone, sourceIdentifier: "fixture", sourceDisplayName: "Mic",
                                     format: nil, timebase: session.timebase, health: .waiting, chunks: [])]
        session.transcriptSegments = [.init(id: UUID(), start: .init(value: 0, timescale: 1000), end: .init(value: 1000, timescale: 1000),
                                            sourceTrackID: trackID, speakerID: nil, text: "Обсудили отчёт.", revision: 0,
                                            status: .final, overlap: .none, completeness: .complete)]
        if encrypted { session.requiresEncryptedPersistence = true }
        return session
    }
}

/// Never answers, so a summary job stays in flight until its request is cancelled.
private final class HeldSummaryURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated static let host = "held-summary.example"
    nonisolated(unsafe) static var started: XCTestExpectation?

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == Self.host
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.started?.fulfill()
    }

    override func stopLoading() {}
}
