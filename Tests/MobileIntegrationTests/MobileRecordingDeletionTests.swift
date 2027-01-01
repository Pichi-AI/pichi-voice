import Combine
import Foundation
import XCTest
@testable import PichiVoiceMobile

@MainActor
final class MobileRecordingDeletionTests: XCTestCase {
    func testDeleteCommitsOnlySelectedRecordingAndItsFiles() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        let selected = try await fixture.save("Selected")
        let survivor = try await fixture.save("Survivor")
        let directory = try await fixture.store.sessionDirectory(for: selected.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("session.json").path))
        try await MobileMeetingDeletionActions.delete(selected, coordinator: fixture.coordinator, canDelete: { true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let cold = MeetingSessionStore(rootDirectory: fixture.root)
        let remaining = try await cold.loadHistory()
        XCTAssertEqual(remaining.map(\.id), [survivor.id])
    }

    func testAudioDeletionReachesAnOlderRecordingWithoutReloadingOrReplacingAnotherProfile() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        let (original, _) = try await fixture.storedAudio(daysAgo: 8)
        let other = try await fixture.save("Other")
        let history = MeetingHistorySnapshot(load: { [original, other] in [original, other] })
        await history.refresh()
        var commits = 0
        let observation = fixture.coordinator.audioDeletionSaved.sink { saved in
            commits += 1
            XCTAssertTrue(history.applyAudioDeletion(saved))
        }
        defer { observation.cancel() }
        do {
            try await fixture.coordinator.deleteAudio(sessionID: original.id, expectedOwnership: foreignOwnership)
            XCTFail("A different owner cannot delete the sound")
        } catch { XCTAssertEqual(commits, 0) }
        XCTAssertFalse(history.applyAudioDeletion(original))
        XCTAssertNotEqual(fixture.coordinator.currentSession?.id, original.id)
        let deleted = try await fixture.coordinator.deleteAudio(sessionID: original.id, expectedOwnership: .guest)
        let shown = try XCTUnwrap(history.sessions.first(where: { $0.id == original.id }))
        XCTAssertNotNil(shown.retention.audioDeletedAt)
        XCTAssertFalse(shown.hasFinalizedAudio)
        XCTAssertEqual(shown.transcriptSegments, original.transcriptSegments)
        XCTAssertEqual(history.sessions.first(where: { $0.id == other.id }), other)
        try await fixture.coordinator.deleteAudio(sessionID: original.id, expectedOwnership: .guest)
        XCTAssertEqual(commits, 1)

        var foreign = deleted
        foreign.profileOwnership = foreignOwnership
        XCTAssertFalse(history.applyAudioDeletion(foreign))
        XCTAssertEqual(history.sessions.first(where: { $0.id == original.id }), shown)
        let unloaded = MeetingHistorySnapshot(load: { [] })
        XCTAssertFalse(unloaded.applyAudioDeletion(deleted))
        XCTAssertTrue(unloaded.sessions.isEmpty)
    }

    func testCommittedDeletionStopsOnlyItsExportBeforeTheFirstHistoryReadReturns() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        let (recording, _) = try await fixture.storedAudio(daysAgo: 1)
        let store = fixture.store
        let reading = self.expectation(description: "The first catalog is blocked")
        let release = AsyncStream.makeStream(of: Void.self)
        defer { release.continuation.finish() }
        let history = MeetingHistorySnapshot(load: {
            let rows = try await store.loadHistoryList()
            if rows.first?.retention.audioDeletedAt == nil {
                reading.fulfill()
                for await _ in release.stream { break }
            }
            return rows
        })
        let refresh = Task { await history.refresh() }
        await self.fulfillment(of: [reading], timeout: 10)
        let publications = fixture.publications()
        let export = MobileAudioExport(signAfter: .zero)
        let encoder = AsyncStream.makeStream(of: Void.self)
        let started = self.expectation(description: "Encoding has started")
        let ended = self.expectation(description: "Encoding has finished")
        var published = false
        export.start(recording.id, owner: .guest, in: publications, report: { _ in XCTFail("Cancelled") }) { admission in
            started.fulfill()
            for await _ in encoder.stream { break }
            published = publications.canPublish(admission)
            ended.fulfill()
        }
        defer { encoder.continuation.finish() }
        await self.fulfillment(of: [started], timeout: 10)
        export.cancel(ifExporting: recording.id, owner: foreignOwnership)
        XCTAssertEqual(export.sessionID, recording.id, "A different owner has a recording with the same id")
        let observation = fixture.coordinator.audioDeletionSaved.sink { saved in
            export.cancel(ifExporting: saved.id, owner: saved.profileOwnership ?? .guest)
            XCTAssertFalse(history.applyAudioDeletion(saved))
            XCTAssertTrue(history.sessions.isEmpty)
        }
        defer { observation.cancel() }
        try await fixture.coordinator.deleteAudio(sessionID: recording.id, expectedOwnership: .guest)
        XCTAssertNil(export.sessionID)
        XCTAssertFalse(export.showsSign)
        release.continuation.finish()
        encoder.continuation.finish()
        await refresh.value
        await self.fulfillment(of: [ended], timeout: 10)
        await publications.cancelAndJoin()
        XCTAssertFalse(published)
        XCTAssertNotNil(history.sessions.first?.retention.audioDeletedAt)
    }

    func testRetiredAdmissionLeavesRecordingAndHistoryUntouched() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        let selected = try await fixture.save("Retained")
        do {
            try await MobileMeetingDeletionActions.delete(selected, coordinator: fixture.coordinator, canDelete: { false })
            XCTFail("A retired UI action must not delete")
        } catch is CancellationError {}
        let remaining = try await fixture.store.loadHistory()
        XCTAssertEqual(remaining.map(\.id), [selected.id])
    }

    func testConcealedRecordingCannotBeDeletedByHistoryAction() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        var selected = try await fixture.save("Retained")
        selected.requiresEncryptedPersistence = true
        selected.profileOwnership = foreignOwnership
        XCTAssertTrue(selected.isLocalContentConcealed)
        do {
            try await MobileMeetingDeletionActions.delete(selected, coordinator: fixture.coordinator, canDelete: { true })
            XCTFail("A concealed row must not delete")
        } catch is CancellationError {}
        let remaining = try await fixture.store.loadHistory()
        XCTAssertEqual(remaining.map(\.id), [selected.id])
    }

    func testOwnershipFailurePreservesRecording() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        var selected = try await fixture.save("Retained")
        selected.profileOwnership = foreignOwnership
        do {
            try await MobileMeetingDeletionActions.delete(selected, coordinator: fixture.coordinator, canDelete: { true })
            XCTFail("Stale row ownership must fail")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        let remaining = try await fixture.store.loadHistory()
        XCTAssertEqual(remaining.map(\.id), [selected.id])
    }

    func testCancelledActionPreservesRecording() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        let selected = try await fixture.save("Retained")
        let task = Task { @MainActor in
            try await MobileMeetingDeletionActions.delete(selected, coordinator: fixture.coordinator, canDelete: { true })
        }
        task.cancel()
        do { try await task.value; XCTFail("Cancelled deletion must not commit") }
        catch is CancellationError {}
        let remaining = try await fixture.store.loadHistory()
        XCTAssertEqual(remaining.map(\.id), [selected.id])
    }

    func testOnlyConfirmedRetentionChangeExpiresOlderAudioWithSavingOff() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        let older = try await fixture.storedAudio(daysAgo: 10)
        let recent = try await fixture.storedAudio(daysAgo: 1)
        fixture.settings.meetingSaveAudio = false
        fixture.settings.meetingAudioRetentionPolicy = .days30
        var selection = MobileAudioRetentionSelection()
        let publications = fixture.publications()
        selection.select(.days7, settings: fixture.settings, publications: publications)
        let dismissed = try XCTUnwrap(selection.pending)
        XCTAssertTrue(selection.isPresented)
        XCTAssertEqual(fixture.settings.meetingAudioRetentionPolicy, .days30)
        await fixture.coordinator.sweepExpiredAudio()
        XCTAssertTrue(FileManager.default.fileExists(atPath: older.url.path))

        selection.cancel()
        selection.confirm(dismissed, settings: fixture.settings, publications: publications)
        XCTAssertFalse(selection.isPresented)
        XCTAssertEqual(fixture.settings.meetingAudioRetentionPolicy, .days30)
        selection.select(.days7, settings: fixture.settings, publications: publications)
        let confirmed = try XCTUnwrap(selection.pending)
        selection.confirm(dismissed, settings: fixture.settings, publications: publications)
        XCTAssertEqual(selection.pending?.id, confirmed.id)
        XCTAssertEqual(fixture.settings.meetingAudioRetentionPolicy, .days30)
        selection.confirm(confirmed, settings: fixture.settings, publications: publications)
        XCTAssertFalse(selection.isPresented)
        XCTAssertEqual(fixture.settings.meetingAudioRetentionPolicy, .days7)
        XCTAssertFalse(fixture.settings.meetingSaveAudio)

        // This is the sweep MobileMeetingRoot schedules on the committed policy change.
        await fixture.coordinator.sweepExpiredAudio()
        let reopened = MeetingSessionStore(rootDirectory: fixture.root)
        let expired = try await reopened.load(id: older.session.id)
        let kept = try await reopened.load(id: recent.session.id)
        XCTAssertNotNil(expired?.retention.audioDeletedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: older.url.path))
        XCTAssertEqual(expired?.transcriptSegments, older.session.transcriptSegments)
        XCTAssertTrue(kept?.hasFinalizedAudio == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.url.path))
    }

    func testRetentionRejectsRetiredProfileOrChangedSourceAndAllowsExtensions() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.close() }
        var selection = MobileAudioRetentionSelection()
        let publications = fixture.publications()
        let settings = fixture.settings
        settings.meetingAudioRetentionPolicy = .days7
        selection.select(.days30, settings: settings, publications: publications)
        XCTAssertNil(selection.pending)
        XCTAssertEqual(settings.meetingAudioRetentionPolicy, .days30)

        selection.select(.afterTranscription, settings: settings, publications: publications)
        let stale = try XCTUnwrap(selection.pending)
        settings.meetingAudioRetentionPolicy = .never
        selection.confirm(stale, settings: settings, publications: publications)
        XCTAssertEqual(settings.meetingAudioRetentionPolicy, .never)
        XCTAssertNil(selection.pending)

        selection.select(.days7, settings: settings, publications: publications)
        let previousProfile = try XCTUnwrap(selection.pending)
        publications.cancel()
        publications.resume()
        selection.confirm(previousProfile, settings: settings, publications: publications)
        XCTAssertEqual(settings.meetingAudioRetentionPolicy, .never)
        XCTAssertNil(selection.pending)

        selection.select(.days30, settings: settings, publications: publications)
        let retired = try XCTUnwrap(selection.pending)
        fixture.profileRevision = UUID()
        selection.confirm(retired, settings: settings, publications: publications)
        XCTAssertFalse(selection.isPresented)
        XCTAssertEqual(settings.meetingAudioRetentionPolicy, .never)
        publications.cancel()
        selection.select(.days7, settings: settings, publications: publications)
        XCTAssertNil(selection.pending)
        XCTAssertEqual(settings.meetingAudioRetentionPolicy, .never)
    }

    private var foreignOwnership: MeetingProfileOwnership {
        .init(profileID: "other-account", issuer: "https://identity.invalid", subject: "other",
              internalUserID: "other", organizationID: "org", workspaceID: "workspace")
    }

    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "RecordingDeletion.\(UUID().uuidString)"
        let defaults: UserDefaults
        let settings: SettingsStore
        var profileRevision = UUID()
        let store: MeetingSessionStore
        let services: AppServices
        var coordinator: MeetingSessionCoordinator { services.meetingSessionCoordinator }

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            settings = SettingsStore(defaults: defaults)
            settings.meetingAudioRetentionPolicy = .never
            store = MeetingSessionStore(rootDirectory: root)
            // close() shuts these services down, and their termination is final. An owned residency keeps
            // it from closing model admission of the process-wide coordinator for every later test.
            services = AppServices(store: store, settings: settings,
                                   meetingModelResidency: MeetingModelResidencyCoordinator())
        }

        func publications() -> MobilePrivatePublicationTasks {
            let profile = PrivateProfileSnapshot(
                id: "synthetic",
                context: nil,
                generation: UUID(),
                rootDirectory: root,
                legacyRootDirectory: root,
                isReadable: true
            )
            return MobilePrivatePublicationTasks(capture: {
                .init(profile: profile, projectionRevision: self.profileRevision)
            }, validate: { $0.profile == profile && $0.projectionRevision == self.profileRevision })
        }

        func storedAudio(daysAgo: Int) async throws -> (session: MeetingSession, url: URL) {
            let configuration = MeetingCaptureConfiguration(
                mode: .inRoom,
                title: "Synthetic retention",
                microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"),
                audioStorageMode: .retainedFiles,
                piiRedactionEnabled: false
            )
            var session = MeetingSession(
                configuration: configuration,
                startedAt: Date().addingTimeInterval(-Double(daysAgo) * 86_400),
                timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
            )
            session.state = .completed
            session.profileOwnership = .guest
            session.endedAt = session.startedAt.addingTimeInterval(1)
            let chunk = MeetingAudioChunk(
                id: UUID(),
                sequence: 0,
                relativeFilePath: "tracks/microphone/chunk_0.caf",
                presentationStart: .init(value: 0, timescale: 1),
                presentationEnd: .init(value: 1, timescale: 1),
                discontinuities: [],
                sha256: "abc123",
                byteCount: 128,
                finalizationState: .finalized
            )
            let track = MeetingAudioTrack(
                id: UUID(),
                kind: .microphone,
                sourceIdentifier: "synthetic",
                sourceDisplayName: "Synthetic",
                format: nil,
                timebase: session.timebase,
                health: .waiting,
                chunks: [chunk]
            )
            session.audioTracks = [track]
            session.transcriptSegments = [.init(
                id: UUID(),
                start: chunk.presentationStart,
                end: chunk.presentationEnd,
                sourceTrackID: track.id,
                speakerID: nil,
                text: "Test",
                originalText: "Test",
                revision: 1,
                status: .final,
                overlap: .none,
                completeness: .complete
            )]
            try await store.create(session)
            let directory = try await store.sessionDirectory(for: session.id)
            let url = chunk.fileURL(relativeTo: directory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: 128).write(to: url)
            return (session, url)
        }

        func save(_ title: String) async throws -> MeetingSession {
            let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: title,
                microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"), audioStorageMode: .memoryOnly)
            var session = MeetingSession(configuration: configuration, timebase: .init(startedHostTime: 0,
                machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
            session.state = .completed
            session.profileOwnership = .guest
            session.endedAt = session.startedAt.addingTimeInterval(30)
            session.audioTracks = [.init(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic",
                sourceDisplayName: "Synthetic", format: nil, timebase: session.timebase, health: .waiting, chunks: [])]
            try await store.create(session)
            return session
        }

        func close() async {
            await services.shutdownForTermination()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
