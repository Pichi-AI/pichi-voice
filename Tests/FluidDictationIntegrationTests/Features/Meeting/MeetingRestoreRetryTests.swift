@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingRestoreRetryTests: XCTestCase {
    func testConcurrentRestoreJoinsBothSavesAndOnlyTheNextCallRetriesTheFailedResult() async throws {
        let first = self.retainedResult("Newer", startedAt: 10_000)
        let second = self.retainedResult("Older", startedAt: 5_000)
        let store = RestoreRetryStore([first, second])
        let coordinator = try self.coordinator(store)
        let original = await self.pauseAfterFailedSave(coordinator, store: store)

        // Both callers run on the main actor. The release cannot run until this call suspends.
        let release = Task { @MainActor in store.resumeSave() }
        await coordinator.ensureRestored()
        XCTAssertEqual(store.saved.map(\.id), [second.id], "The joining caller must wait for the second write")
        XCTAssertEqual(coordinator.state, .completed(first.id))
        await release.value
        await original.value
        XCTAssertEqual(store.scans, 1)
        XCTAssertEqual(store.attempts, [first.id, second.id])
        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(coordinator.latestCompletedSession?.profileOwnership, first.profileOwnership)

        await coordinator.ensureRestored()
        XCTAssertEqual(store.scans, 1)
        XCTAssertEqual(store.reads, [first.id])
        XCTAssertEqual(store.attempts, [first.id, second.id, first.id])
        XCTAssertEqual(store.saved.map(\.id), [second.id, first.id])
        XCTAssertEqual(store.saved.map(\.state), [.completed, .completed])
        await coordinator.ensureRestored()
        XCTAssertEqual(store.reads, [first.id], "A successful retry stays cached")
    }

    func testProfileTransitionWaitsForPendingOfferAndClearsTheOldProfile() async throws {
        let first = self.retainedResult("Result", startedAt: 10_000)
        var offer = PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.session("Offer", state: .interrupted, startedAt: Date(timeIntervalSince1970: 5_000))
        )
        offer.profileOwnership = first.profileOwnership
        let store = RestoreRetryStore([first, offer])
        let coordinator = try self.coordinator(store)
        let original = await self.pauseAfterFailedSave(coordinator, store: store)

        let release = Task { @MainActor in
            XCTAssertEqual(coordinator.latestCompletedSession?.id, first.id)
            XCTAssertNil(coordinator.activeSession)
            store.resumeSave()
        }
        do {
            try await coordinator.prepareForPrivateProfileTransition()
        } catch {
            XCTFail("A passive recovery offer must allow a profile change: \(error)")
        }
        XCTAssertEqual(store.saved.map(\.id), [offer.id])
        await release.value
        await original.value
        XCTAssertEqual(store.scans, 1)
        XCTAssertEqual(store.saved.first?.profileOwnership, first.profileOwnership)
        XCTAssertNil(coordinator.activeSession)
        XCTAssertNil(coordinator.latestCompletedSession)
        XCTAssertEqual(coordinator.state, .idle)
    }

    func testActiveOfferCannotConsumeTheRetryOfAnotherRestoredMeeting() async throws {
        let first = self.retainedResult("Retry", startedAt: 10_000)
        var offer = PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.session("Offer", state: .interrupted, startedAt: Date(timeIntervalSince1970: 5_000))
        )
        offer.profileOwnership = first.profileOwnership
        let store = RestoreRetryStore([first, offer])
        let coordinator = try self.coordinator(store)
        let original = await self.pauseAfterFailedSave(coordinator, store: store)
        store.resumeSave()
        await original.value
        XCTAssertEqual(coordinator.state, .interrupted(offer.id))
        await coordinator.ensureRestored()
        XCTAssertEqual(store.scans, 1, "An active recovery offer belongs to its reader")
        XCTAssertEqual(coordinator.activeSession?.id, offer.id)
        coordinator.setAsideUnseenFailure(offer.id)
        XCTAssertNil(coordinator.activeSession)
        await coordinator.ensureRestored()
        XCTAssertEqual(store.scans, 1)
        XCTAssertEqual(store.saved.filter { $0.id == first.id }.map(\.state), [.completed])
        XCTAssertNil(coordinator.activeSession)
        await coordinator.ensureRestored()
        XCTAssertEqual(store.reads, [first.id])
        await coordinator.shutdownForTermination()
    }

    func testRetrySkipsASessionReplacedByAnotherProfileOrAttempt() async throws {
        for changeOwner in [true, false] {
            let first = self.retainedResult("Retry", startedAt: 10_000)
            let other = self.retainedResult("Other", startedAt: 5_000)
            let store = RestoreRetryStore([first, other])
            let coordinator = try self.coordinator(store)
            let original = await self.pauseAfterFailedSave(coordinator, store: store)
            store.resumeSave()
            await original.value
            var replacement = first
            if changeOwner {
                replacement.profileOwnership = .init(profileID: "another", issuer: nil, subject: nil,
                    internalUserID: nil, organizationID: nil, workspaceID: nil)
            } else {
                replacement.processingAttempts = self.retainedResult("Replacement", startedAt: 10_000).processingAttempts
            }
            store.replace(replacement)

            await coordinator.ensureRestored()
            await coordinator.ensureRestored()
            XCTAssertEqual(store.attempts, [first.id, other.id])
            XCTAssertEqual(store.scans, 1)
            XCTAssertEqual(store.reads, [first.id])
            XCTAssertEqual(coordinator.latestCompletedSession?.profileOwnership, first.profileOwnership)
            await coordinator.shutdownForTermination()
        }
    }

    func testFailedRetryReadsOnlyThatRecordingAgainAndKeepsRecentNotes() async throws {
        let first = self.retainedResult("Retry", startedAt: 10_000)
        let other = self.retainedResult("Other", startedAt: 5_000)
        let store = RestoreRetryStore([first, other])
        let coordinator = try self.coordinator(store)
        let original = await self.pauseAfterFailedSave(coordinator, store: store)
        store.resumeSave()
        await original.value

        store.failNextRead = true
        await coordinator.ensureRestored()
        XCTAssertEqual(store.attempts, [first.id, other.id])
        var edited = first
        edited.notes = "Later edit"
        store.replace(edited)
        await coordinator.ensureRestored()
        await coordinator.ensureRestored()
        XCTAssertEqual(store.scans, 1)
        XCTAssertEqual(store.reads, [first.id, first.id])
        XCTAssertEqual(store.attempts, [first.id, other.id, first.id])
        XCTAssertEqual(store.saved.last?.state, .completed)
        XCTAssertEqual(store.saved.last?.notes, edited.notes)
        await coordinator.shutdownForTermination()
    }

    func testProfileRetryUsesOnlyCurrentManifestAndPreservesEdits() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let previous = PrivateProfileStorage.current
        defer {
            PrivateProfileStorage.select(previous)
            try? FileManager.default.removeItem(at: dir)
        }
        let profile = try PrivateProfileStorage.proposed(
            context: .init(
                identity: .init(issuer: "https://identity.invalid/recovery", subject: "test", internalUserID: "test"),
                organizationID: "organization", workspaceID: "workspace", generation: UUID()
            ), generation: UUID(), legacyRootDirectory: dir
        )
        PrivateProfileStorage.select(profile)
        let disk = MeetingSessionStore(rootDirectory: profile.directory("Meetings"))
        var session = self.retainedResult("Retry", startedAt: 10_000)
        session.profileOwnership = .init(profile: profile)
        for index in session.audioTracks.indices { session.audioTracks[index].chunks = [] }
        try await disk.create(session)
        let store = PrivateProfileMeetingStore()
        let value = try await store.loadTranscript(id: session.id)
        var stored = try XCTUnwrap(value)
        let original = MeetingRetainedResultRetry(stored)
        var impostor = stored
        impostor.profileOwnership = .guest
        try await store.retryRetainedResult(MeetingRetainedResultRetry(impostor))
        let ignored = try await disk.loadTranscript(id: session.id)
        XCTAssertEqual(ignored?.state, .processing)
        stored.notes = "Keep this edit"
        try await disk.save(stored)
        try await store.retryRetainedResult(original)
        let restored = try await disk.loadTranscript(id: session.id)
        XCTAssertEqual(restored?.state, .completed)
        XCTAssertEqual(restored?.notes, stored.notes)
        XCTAssertEqual(restored?.profileOwnership, session.profileOwnership)
        try await store.retryRetainedResult(original)
        let repeated = try await disk.loadTranscript(id: session.id)
        XCTAssertEqual(repeated, restored)
    }

    func testFailedInitialScanCanRetryAndKeepsTheRecoveredOffer() async throws {
        var offer = PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Offer", state: .interrupted))
        offer.profileOwnership = .guest
        let store = RestoreRetryStore([offer])
        store.failNextRead = true
        let coordinator = try self.coordinator(store)

        await coordinator.ensureRestored()
        XCTAssertEqual(store.scans, 1)
        XCTAssertTrue(store.attempts.isEmpty)
        XCTAssertEqual(coordinator.state, .idle)
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.state, .interrupted(offer.id))
        await coordinator.ensureRestored()
        XCTAssertEqual(store.scans, 2)
        XCTAssertEqual(store.attempts, [offer.id])
        XCTAssertEqual(coordinator.activeSession?.id, offer.id)
        XCTAssertEqual(coordinator.activeSession?.profileOwnership, offer.profileOwnership)
    }

    private func pauseAfterFailedSave(_ coordinator: MeetingSessionCoordinator, store: RestoreRetryStore) async -> Task<Void, Never> {
        let paused = self.expectation(description: "Second save after the first was refused")
        store.pauseSecondSave = paused
        let original = Task { await coordinator.ensureRestored() }
        await self.fulfillment(of: [paused], timeout: 3)
        XCTAssertEqual(store.scans, 1)
        XCTAssertTrue(store.saved.isEmpty)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(coordinator.activeSession)
        return original
    }

    private func coordinator(_ store: RestoreRetryStore) throws -> MeetingSessionCoordinator {
        MeetingSessionCoordinator(
            store: store,
            capture: PichiMeetingUIStubCapture(),
            processing: PichiMeetingUIStubProcessing(),
            audioArbiter: PichiMeetingUIStubArbiter(),
            settings: try PichiMeetingEnglishSpeechSettings.make(),
            calendarProvider: PichiMeetingUIFakeCalendar(access: .denied)
        )
    }

    private func retainedResult(_ title: String, startedAt: TimeInterval) -> MeetingSession {
        let base = PichiMeetingUIFixtures.session(title, state: .processing, startedAt: Date(timeIntervalSince1970: startedAt))
        var session = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.withFinalizedAudio(base))
        session.profileOwnership = .guest
        session.processingAttempts = [MeetingProcessingAttempt(
            id: UUID(),
            startedAt: session.startedAt,
            completedAt: session.endedAt,
            stage: .completed,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: nil,
            asrModel: nil,
            languageCode: "en",
            diarizationModel: nil,
            lastCompletedTrackID: nil,
            errorCode: nil
        )]
        return session
    }
}

@MainActor
private final class RestoreRetryStore: MeetingSessionStoring {
    private var recoverable: [MeetingSession]
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var scans = 0
    private(set) var reads: [MeetingSessionID] = []
    private(set) var attempts: [MeetingSessionID] = []
    private(set) var saved: [MeetingSession] = []
    var failNextRead = false
    var pauseSecondSave: XCTestExpectation?

    init(_ recoverable: [MeetingSession]) {
        self.recoverable = recoverable
    }

    @MainActor func loadRecoverable() async throws -> [MeetingSession] {
        self.scans += 1
        if self.failNextRead {
            self.failNextRead = false
            throw CocoaError(.fileReadUnknown)
        }
        return self.recoverable
    }

    @MainActor func save(_ session: MeetingSession) async throws {
        self.attempts.append(session.id)
        if let pauseSecondSave {
            if self.attempts.count == 1 { throw CocoaError(.fileWriteUnknown) }
            if self.attempts.count == 2 {
                await withCheckedContinuation {
                    self.continuation = $0
                    pauseSecondSave.fulfill()
                }
            }
        }
        self.saved.append(session)
        self.replace(session)
    }

    func replace(_ session: MeetingSession) {
        self.recoverable.removeAll { $0.id == session.id }
        if session.state != .completed, session.recoveryResolvedAt == nil { self.recoverable.append(session) }
    }

    func resumeSave() {
        self.pauseSecondSave = nil
        self.continuation?.resume()
        self.continuation = nil
    }

    func create(_ session: MeetingSession) async throws { throw CocoaError(.featureUnsupported) }
    @MainActor func load(id: MeetingSessionID) async throws -> MeetingSession? {
        self.reads.append(id)
        if self.failNextRead {
            self.failNextRead = false
            throw CocoaError(.fileReadUnknown)
        }
        return self.recoverable.first { $0.id == id }
    }
    func loadAll() async throws -> [MeetingSession] { throw CocoaError(.featureUnsupported) }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { throw CocoaError(.featureUnsupported) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { throw CocoaError(.featureUnsupported) }
    func delete(id: MeetingSessionID) async throws { throw CocoaError(.featureUnsupported) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { throw CocoaError(.featureUnsupported) }
}
