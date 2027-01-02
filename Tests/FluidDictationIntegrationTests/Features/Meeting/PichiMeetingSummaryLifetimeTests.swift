@testable import FluidVoice_Debug
import Foundation
import XCTest

final class PichiMeetingSummaryLifetimeTests: XCTestCase {
    @MainActor
    func testSessionLookupReattachesLiveViewsAndReleasesIdleDocuments() {
        let services = AppServices.shared
        let id = UUID()
        var first: PichiMeetingSummaryController? = services.meetingSummaryController(for: id)
        weak var released = first
        XCTAssertTrue(first === services.meetingSummaryController(for: id))
        XCTAssertFalse(first === services.meetingSummaryController(for: UUID()))
        // Visiting another meeting must not create a duplicate for a still-open view.
        XCTAssertTrue(first === services.meetingSummaryController(for: id))
        first = nil
        XCTAssertNil(released, "Idle visited meetings must not accumulate their documents in AppServices")
    }

    @MainActor
    func testAppOwnsAdmittedJobAcrossNavigationUntilJoinedCancellation() async throws {
        let session = self.session()
        let services = AppServices.shared
        var controller: PichiMeetingSummaryController? = services.meetingSummaryController(for: session.id)
        weak var retained = controller
        controller?.summarize(session: session, configuration: self.configuration())
        XCTAssertTrue(controller?.generating == true)
        controller = nil
        XCTAssertNotNil(retained, "The admitted job must survive destruction of its view")
        for _ in 0..<20 { _ = services.meetingSummaryController(for: UUID()) }
        XCTAssertTrue(retained === services.meetingSummaryController(for: session.id))
        // Reproduce navigation rebuilding the outer Meet view: its history selection
        // and document tab are gone, while global selection admission stays locked.
        XCTAssertNotNil(MeetingSummaryActivityCoordinator.shared.selectionLock)
        let activeSnapshot = services.activeMeetingSummarySession
        let restored = MeetingTranscriptionView.summarySessionSelection(active: activeSnapshot,
            selectedID: session.id, history: [], resumed: nil)
        XCTAssertEqual(restored, session, "The active snapshot must render even before history loads or for an unsaved session")
        XCTAssertEqual(MeetingResultCanvas.visibleDocumentSection(selected: .transcript, sessionID: session.id,
            activeSummarySessionID: activeSnapshot?.id), .summary, "The meeting opens on its running summary, next to Cancel")
        let unrelated = self.session()
        XCTAssertEqual(MeetingTranscriptionView.summarySessionSelection(active: activeSnapshot,
            selectedID: unrelated.id, history: [unrelated], resumed: nil)?.id, unrelated.id,
            "Another meeting can be read while the summary is written")
        XCTAssertNil(MeetingTranscriptionView.summarySessionSelection(active: activeSnapshot,
            selectedID: nil, history: [session], resumed: nil), "The list of meetings stays reachable")
        XCTAssertEqual(MeetingResultCanvas.visibleDocumentSection(selected: .transcript, sessionID: unrelated.id,
            activeSummarySessionID: activeSnapshot?.id), .transcript)
        retained?.cancel()
        XCTAssertNotNil(MeetingSummaryActivityCoordinator.shared.selectionLock,
                        "Cancel requests cancellation; it must not prematurely release admission")
        for _ in 0..<100 {
            if retained == nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(retained, "The app releases its strong reference after the task drains")
        XCTAssertNil(MeetingSummaryActivityCoordinator.shared.selectionLock)
        XCTAssertFalse(MeetingSummaryActivityCoordinator.shared.isSummarizing)
        XCTAssertNil(services.activeMeetingSummarySession)
        XCTAssertEqual(MeetingTranscriptionView.summarySessionSelection(active: nil, selectedID: session.id,
            history: [], resumed: activeSnapshot), session, "A restored unsaved meeting must not disappear when its job settles")
        XCTAssertNil(MeetingTranscriptionView.summarySessionSelection(active: nil, selectedID: unrelated.id,
            history: [], resumed: activeSnapshot), "A retained snapshot must never appear under another meeting's selection")
    }

    @MainActor
    func testFailureOfABackgroundSummaryIsShownOnReturningToTheMeeting() async throws {
        let session = self.session()
        let services = AppServices.shared
        // Nothing listens on the discard port, so the attempt fails without a model.
        let configuration = PichiMeetingSummaryConfiguration(providerID: "fixture", modelID: "fixture-model",
            baseURL: "http://127.0.0.1:9/v1", apiKey: "", language: "ru")
        var controller: PichiMeetingSummaryController? = services.meetingSummaryController(for: session.id)
        weak var retained = controller
        controller?.summarize(session: session, configuration: configuration)
        // The person opens another page before the attempt fails.
        controller = nil
        for _ in 0..<1000 where retained?.generating == true {
            try await Task.sleep(for: .milliseconds(10))
        }

        controller = services.meetingSummaryController(for: session.id)
        let message = try XCTUnwrap(controller?.error, "The failure vanished with the page")
        await controller?.refresh(session: session, configuration: configuration)
        XCTAssertEqual(controller?.error, message, "Opening the page must not clear the failure")
        await controller?.refresh(session: session, configuration: self.configuration(model: "another-model"))
        XCTAssertNil(controller?.error, "The failure belongs to the model that failed")
        controller = nil
        _ = services.meetingSummaryController(for: UUID())
        XCTAssertNil(retained, "A cleared failure must not keep the controller alive")
    }

    @MainActor
    func testRefreshAndSettingsChangesCannotRetargetAnActiveAttempt() async throws {
        let session = self.session()
        let config = self.configuration()
        let entered = expectation(description: "Inference entered")
        let settled = expectation(description: "Inference drained and resources restored")
        let drain = InferenceDrain()
        let controller = PichiMeetingSummaryController(sessionID: session.id, generator: .init { _ in
            entered.fulfill()
            await drain.wait()
            throw LLMError.invalidResponse
        })
        controller.generationStateChanged = { controller in
            if !controller.generating {
                XCTAssertFalse(MeetingSummaryActivityCoordinator.shared.isSummarizing)
                XCTAssertNil(MeetingSummaryActivityCoordinator.shared.selectionLock)
                settled.fulfill()
            }
        }
        controller.summarize(session: session, configuration: config)
        await fulfillment(of: [entered], timeout: 5)
        var changedSource = session
        changedSource.transcriptSegments[0].text = "Изменённая расшифровка."
        await controller.refresh(session: changedSource, configuration: self.configuration(model: "different-model"))
        await controller.refresh(session: nil, configuration: nil)
        XCTAssertTrue(controller.generating)
        XCTAssertEqual(controller.presentedConfiguration?.cacheIdentity, config.cacheIdentity)
        XCTAssertEqual(controller.sourceSession, session)
        XCTAssertTrue(MeetingSummaryActivityCoordinator.shared.isSummarizing)
        // A second meeting cannot admit inference while background work owns resources.
        let other = self.session()
        let second = PichiMeetingSummaryController(sessionID: other.id)
        second.summarize(session: other, configuration: config)
        XCTAssertFalse(second.generating)
        controller.cancel()
        XCTAssertTrue(controller.generating)
        XCTAssertNotNil(MeetingSummaryActivityCoordinator.shared.selectionLock)
        XCTAssertTrue(MeetingSummaryActivityCoordinator.shared.isSummarizing)
        drain.release()
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertFalse(controller.generating)
        XCTAssertNil(controller.document)
        XCTAssertNil(controller.error)
    }

    @MainActor
    func testCancellationStillSurfacesJoinedCleanupFailure() async throws {
        let session = self.session()
        let entered = expectation(description: "Inference entered")
        let releaseEntered = expectation(description: "Release entered after inference drained")
        let settled = expectation(description: "Cleanup failure visible after resources restored")
        let inference = InferenceDrain()
        let cleanup = InferenceDrain()
        let underlying = URLError(.cannotConnectToHost)
        let generator = PichiMeetingSummaryGenerator(complete: { _ in
            entered.fulfill()
            await inference.wait()
            throw CancellationError()
        }, prepare: { configuration in
            .init(configuration: configuration, release: {
                releaseEntered.fulfill()
                await cleanup.wait()
                throw underlying
            })
        })
        let controller = PichiMeetingSummaryController(sessionID: session.id, generator: generator)
        controller.generationStateChanged = { controller in
            if !controller.generating {
                XCTAssertFalse(MeetingSummaryActivityCoordinator.shared.isSummarizing)
                XCTAssertNil(MeetingSummaryActivityCoordinator.shared.selectionLock)
                settled.fulfill()
            }
        }
        controller.summarize(session: session, configuration: self.configuration())
        await fulfillment(of: [entered], timeout: 5)
        controller.cancel()
        // Give the cancelled timer a chance to finish while inference stays held.
        // Its CancellationError must not mask the later release failure.
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(controller.generating)
        inference.release()
        await fulfillment(of: [releaseEntered], timeout: 5)
        XCTAssertTrue(controller.generating)
        XCTAssertTrue(MeetingSummaryActivityCoordinator.shared.isSummarizing)
        XCTAssertNotNil(MeetingSummaryActivityCoordinator.shared.selectionLock)
        cleanup.release()
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertNil(controller.document)
        XCTAssertEqual(controller.error, PichiMeetingSummaryCleanupError(underlying: underlying).localizedDescription)
    }

    @MainActor
    func testCompletedBackgroundSummaryDisclosesTheNextDestinationWithoutChangingDocumentProvenance() async throws {
        let session = self.session()
        let local = self.configuration()
        let remote = PichiMeetingSummaryConfiguration(providerID: "remote-fixture", modelID: "remote-model",
            baseURL: "https://summary.example.invalid/v1", apiKey: "synthetic-key", language: "en")
        let segment = try XCTUnwrap(session.transcriptSegments.first)
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили отчёт.",
            evidence: [.init(segmentID: segment.id, quote: segment.text)])], decisions: [], actions: [], openQuestions: [])
        let response = String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
        let entered = expectation(description: "Local generation entered")
        let settled = expectation(description: "Local document published and saved")
        let drain = InferenceDrain()
        let controller = PichiMeetingSummaryController(sessionID: session.id, generator: .init { configuration in
            try await drain.wait(configuration: configuration) { entered.fulfill() }
            return response
        })
        var saved: [(UUID, String)] = []
        controller.summarySaved = { saved.append(($0, $1)) }
        controller.generationStateChanged = { controller in
            if !controller.generating { settled.fulfill() }
        }
        try await MeetingSessionStore.shared.create(session)
        controller.summarize(session: session, configuration: local)
        await fulfillment(of: [entered], timeout: 5)
        // Settings changed elsewhere while navigation detached this view. Refresh
        // must preserve the active attempt, but cannot hide the next destination.
        await controller.refresh(session: session, configuration: remote)
        XCTAssertEqual(controller.requestConfiguration(current: remote)?.cacheIdentity, local.cacheIdentity)
        XCTAssertEqual(controller.requestConfiguration(current: nil)?.cacheIdentity, local.cacheIdentity)
        XCTAssertEqual(drain.stages, ["map"], "The first inference stays admitted with its original destination")
        drain.release()
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertEqual(saved.map { $0.0 }, [session.id])
        XCTAssertEqual(saved.map { $0.1 }, ["ru"])
        XCTAssertFalse(controller.generating)
        XCTAssertNil(controller.error)
        XCTAssertEqual(controller.document, document)
        XCTAssertEqual(controller.requestConfiguration(current: remote)?.cacheIdentity, remote.cacheIdentity)
        XCTAssertFalse(controller.requestConfiguration(current: remote)?.usesLoopbackEndpoint ?? true)
        XCTAssertNil(controller.requestConfiguration(current: nil), "Old document metadata must not enable an unconfigured request")
        XCTAssertEqual(controller.documentConfiguration?.cacheIdentity, local.cacheIdentity)
        XCTAssertEqual(controller.documentConfiguration?.language, "ru", "Copy uses the saved document's language")
        XCTAssertEqual(controller.documentSourceSession, session)
        XCTAssertEqual(drain.stages, ["map", "support-review"], "One admitted generation completes both real stages without retargeting or restarting")
        XCTAssertEqual(drain.requests.map(\.model), [local.modelID, local.modelID])
        XCTAssertEqual(drain.requests.map(\.baseURL), [local.baseURL, local.baseURL])
        XCTAssertEqual(drain.requests.map(\.apiKey), [local.apiKey, local.apiKey], "Changed remote credentials must not enter the admitted local attempt")
        try await MeetingSessionStore.shared.delete(id: session.id)
    }

    @MainActor
    func testBoundControllerCannotDisplayOrGenerateAnotherMeeting() async {
        let session = self.session()
        let controller = PichiMeetingSummaryController(sessionID: session.id)
        let other = self.session()
        await controller.refresh(session: other, configuration: self.configuration())
        XCTAssertNil(controller.sourceSession)
        XCTAssertNil(controller.document)
        controller.summarize(session: other, configuration: self.configuration())
        XCTAssertFalse(controller.generating)
        XCTAssertNil(MeetingSummaryActivityCoordinator.shared.selectionLock)
    }

    /// A summary of a long meeting takes minutes, also when a model on this Mac writes it.
    @MainActor
    func testSummariesLeaveDictationAndSpeechModelsAvailable() async throws {
        let remote = PichiMeetingSummaryConfiguration(providerID: "remote-fixture", modelID: "remote-model",
            baseURL: "https://summary.example.invalid/v1", apiKey: "synthetic-key", language: "ru")
        for configuration in [remote, self.configuration()] {
            let seen = try await self.admissionDuringInference(configuration: configuration)
            XCTAssertNil(seen.activity, "\(configuration.baseURL): a summary takes no audio lease")
            XCTAssertFalse(seen.exclusiveResidency, "\(configuration.baseURL): speech models stay loaded")
            XCTAssertTrue(seen.dictationAdmitted, "\(configuration.baseURL): dictation starts while the summary is written")
            XCTAssertTrue(seen.otherSummaryBusy, "\(configuration.baseURL): two summaries still do not overlap")
        }
    }

    /// The cleanup of a dictation by the same server would wait behind a part of the summary.
    @MainActor
    func testOnlyTheServerThatWritesASummaryIsBusy() async throws {
        let activity = MeetingSummaryActivityCoordinator(isMeetingActive: { false })
        try await activity.withSummary(onServer: "http://127.0.0.1:11434/v1") {
            XCTAssertTrue(activity.isSummarizing(onServer: "http://localhost:11434/v1"))
            XCTAssertFalse(activity.isSummarizing(onServer: "http://localhost:1234/v1"), "Another local server answers")
            XCTAssertFalse(activity.isSummarizing(onServer: "https://summary.example.invalid:11434/v1"))
        }
        XCTAssertFalse(activity.isSummarizing(onServer: "http://127.0.0.1:11434/v1"))
    }

    /// An encrypted meeting writes no summary file. Leaving the Summary section must not lose the result.
    @MainActor
    func testTheSummaryOfAnEncryptedMeetingOutlivesItsPage() async throws {
        var session = self.session()
        session.requiresEncryptedPersistence = true
        let segment = try XCTUnwrap(session.transcriptSegments.first)
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили отчёт.",
            evidence: [.init(segmentID: segment.id, quote: segment.text)])], decisions: [], actions: [], openQuestions: [])
        let response = String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
        let configuration = self.configuration()
        let settled = expectation(description: "The summary is written")
        do {
            let page = AppServices.shared.meetingSummaryController(for: session.id, generator: .init { _ in response })
            let done = page.$generating.dropFirst().filter { !$0 }.first().sink { _ in settled.fulfill() }
            page.summarize(session: session, configuration: configuration)
            await fulfillment(of: [settled], timeout: 5)
            done.cancel()
        }
        // The page is gone; the reader comes back later.
        let reopened = AppServices.shared.meetingSummaryController(for: session.id)
        await reopened.refresh(session: session, configuration: configuration)
        XCTAssertEqual(reopened.document, document)
        var corrected = session
        corrected.transcriptSegments[0].text = "Другой текст."
        await reopened.refresh(session: corrected, configuration: configuration)
        XCTAssertNil(reopened.document, "A summary of other words is not shown")
    }

    private struct AdmissionObservation {
        var activity: ASRExclusiveActivity?
        var exclusiveResidency = false
        var dictationAdmitted = false
        var otherSummaryBusy = false
    }

    /// Observes what one summary attempt holds while its inference is suspended,
    /// then cancels it and waits until every admission is released again.
    @MainActor
    private func admissionDuringInference(configuration: PichiMeetingSummaryConfiguration) async throws -> AdmissionObservation {
        let session = self.session()
        let asr = AppServices.shared.asr
        let entered = expectation(description: "Inference entered")
        let settled = expectation(description: "Attempt drained")
        let drain = InferenceDrain()
        let controller = PichiMeetingSummaryController(sessionID: session.id, generator: .init { _ in
            entered.fulfill()
            await drain.wait()
            throw CancellationError()
        })
        controller.generationStateChanged = { if !$0.generating { settled.fulfill() } }
        controller.summarize(session: session, configuration: configuration)
        await fulfillment(of: [entered], timeout: 5)
        var observation = AdmissionObservation(activity: asr.activeExclusiveActivity,
                                               exclusiveResidency: MeetingModelResidencyCoordinator.shared.isExclusive)
        if let dictation = try? asr.acquireExclusiveActivity(.dictation) {
            observation.dictationAdmitted = true
            asr.releaseExclusiveActivity(dictation)
        }
        do {
            try await MeetingSummaryActivityCoordinator.shared.withRemoteSummary { XCTFail("A second summary entered") }
        } catch MeetingModelResidencyError.busy {
            observation.otherSummaryBusy = true
        }
        controller.cancel()
        drain.release()
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertNil(asr.activeExclusiveActivity)
        XCTAssertFalse(MeetingSummaryActivityCoordinator.shared.isSummarizing)
        XCTAssertNil(MeetingSummaryActivityCoordinator.shared.selectionLock)
        XCTAssertNil(controller.error)
        return observation
    }

    @MainActor
    func testFailedSummaryLogsRouteModelAndErrorCodesWithoutErrorText() async throws {
        let session = self.session()
        let remote = PichiMeetingSummaryConfiguration(providerID: "openrouter", modelID: "gpt-4.1",
            baseURL: "https://summary.example.invalid/v1", apiKey: "synthetic-key", language: "ru")
        let llmDomain = (LLMError.invalidURL as NSError).domain
        let prefix = "Meeting summary outcome=failed kind=pichi"
        var reports: [String] = []
        let report: @MainActor (Error) -> Void = { reports.append(MeetingSessionFailure.diagnosticCode(for: $0)) }

        let http = await self.summaryFailureLines(
            session: session,
            configuration: remote,
            generator: .init { _ in throw LLMError.httpError(404, "Private server body") },
            reportError: report
        )
        XCTAssertEqual(http, ["\(prefix) route=remote provider=openrouter model=gpt-4.1 session=\(session.id) errorCode=\(llmDomain).httpError httpStatus=404"])

        let network = await self.summaryFailureLines(session: session, configuration: self.configuration(model: "client-project-model"),
            generator: .init { _ in throw LLMError.networkError(URLError(.cannotConnectToHost)) })
        let networkLine = try XCTUnwrap(network.first)
        XCTAssertEqual(network.count, 1)
        XCTAssertTrue(networkLine.hasPrefix("\(prefix) route=local provider="), networkLine)
        XCTAssertTrue(networkLine.hasSuffix(" model=custom_model session=\(session.id) errorCode=\(llmDomain).networkError "
            + "underlyingCode=\(NSURLErrorDomain).\(URLError.cannotConnectToHost.rawValue)"), networkLine)

        let cleanupCode = MeetingSessionFailure.diagnosticCode(for: PichiMeetingSummaryCleanupError(underlying: LLMError.invalidURL))
        let cleanup = await self.summaryFailureLines(session: session, configuration: remote,
            generator: .init(complete: { _ in throw LLMError.invalidResponse }, prepare: { configuration in
                .init(configuration: configuration, release: { throw LLMError.httpError(500, "Private cleanup body") })
            }))
        XCTAssertEqual(cleanup, ["\(prefix) route=remote provider=openrouter model=gpt-4.1 session=\(session.id) "
            + "errorCode=\(cleanupCode) httpStatus=500 underlyingCode=\(llmDomain).httpError"])

        let cancelled = await self.summaryFailureLines(
            session: session,
            configuration: remote,
            generator: .init { _ in throw CancellationError() },
            reportError: report
        )
        XCTAssertEqual(cancelled, [], "A cancelled summary is not a failure")
        XCTAssertEqual(reports, ["\(llmDomain).httpError"])

        let segment = try XCTUnwrap(session.transcriptSegments.first)
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили отчёт.",
            evidence: [.init(segmentID: segment.id, quote: segment.text)])], decisions: [], actions: [], openQuestions: [])
        let response = String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
        var unsavedReports: [AnalyticsErrorCode?] = []
        let unsaved = await self.summaryFailureLines(
            session: session,
            configuration: self.configuration(),
            generator: .init { _ in response },
            reportError: { unsavedReports.append(AnalyticsErrorCode($0)) }
        )
        let unsavedLine = try XCTUnwrap(unsaved.first)
        XCTAssertEqual(unsaved.count, 1)
        XCTAssertTrue(unsavedLine.hasPrefix("\(prefix) route=local provider="), unsavedLine)
        XCTAssertTrue(unsavedLine.hasSuffix(" model=custom_model session=\(session.id) errorCode=noSavedDirectory"), unsavedLine)
        XCTAssertEqual(unsavedReports, [AnalyticsErrorCode(domain: "PichiMeetingSummaryFailure", code: "noSavedDirectory")])
    }

    @MainActor
    private func summaryFailureLines(session: MeetingSession, configuration: PichiMeetingSummaryConfiguration,
                                     generator: PichiMeetingSummaryGenerator,
                                     reportError: @escaping @MainActor (Error) -> Void = { _ in }) async -> [String] {
        var lines: [String] = []
        let settled = expectation(description: "Summary settled")
        let controller = PichiMeetingSummaryController(
            sessionID: session.id, generator: generator, logger: { lines.append($0) }, errorReporter: reportError)
        controller.generationStateChanged = { if !$0.generating { settled.fulfill() } }
        controller.summarize(session: session, configuration: configuration)
        await fulfillment(of: [settled], timeout: 5)
        return lines
    }

    private func configuration(model: String = "fixture-model") -> PichiMeetingSummaryConfiguration {
        .init(providerID: "fixture", modelID: model, baseURL: "http://127.0.0.1:11434/v1", apiKey: "", language: "ru")
    }

    private func session() -> MeetingSession {
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "fixture", displayName: "Mic")
        var session = MeetingSession(configuration: .init(mode: .inRoom, title: "Synthetic meeting", languageCode: "ru", microphone: microphone),
                                     timebase: .init(startedHostTime: 1, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                                     firstPresentationTime: .init(value: 0, timescale: 1000)))
        let trackID = UUID()
        session.audioTracks = [.init(id: trackID, kind: .microphone, sourceIdentifier: "fixture", sourceDisplayName: "Mic",
                                     format: nil, timebase: session.timebase, health: .waiting, chunks: [])]
        session.transcriptSegments = [.init(id: UUID(), start: .init(value: 0, timescale: 1000), end: .init(value: 1000, timescale: 1000),
                                            sourceTrackID: trackID, speakerID: nil, text: "Обсудили отчёт.", revision: 0,
                                            status: .final, overlap: .none, completeness: .complete)]
        return session
    }

    @MainActor
    private final class InferenceDrain {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var stages: [String] = []
        private(set) var requests: [LLMClient.Config] = []
        func wait(configuration: LLMClient.Config, onFirstEnter: @Sendable () -> Void) async throws {
            guard let input = configuration.messages.last?["content"] as? String,
                  let fields = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any]
            else { throw LLMError.invalidResponse }
            self.stages.append(fields["candidate"] == nil ? "map" : "support-review")
            self.requests.append(configuration)
            if self.stages.count == 1 { onFirstEnter() }
            await self.wait()
        }
        func wait() async {
            if self.released { return }
            await withCheckedContinuation { self.continuation = $0 }
        }
        func release() {
            self.released = true
            self.continuation?.resume()
            self.continuation = nil
        }
    }
}
