@testable import FluidVoice_Debug
import AppKit
import Foundation
import SwiftUI
import XCTest

/// Capture-time free drafts and the switch between draft and paid delivery. The real
/// publication facade, legacy account session, encrypted outbox and recording store run
/// here; the server, the keys and the local deletion owner are synthetic. No Keychain,
/// socket or model is involved. The desktop login test hosts the real panel offscreen.
@MainActor
final class PichiFreeDraftPublicationXCTests: XCTestCase {
    private var originalProfile: PrivateProfileSnapshot?
    private var root: URL?

    override func setUp() async throws {
        try await super.setUp()
        originalProfile = PrivateProfileStorage.current
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PichiFreeDraft-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        self.root = root
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
    }

    override func tearDown() async throws {
        if let originalProfile { PrivateProfileStorage.select(originalProfile) }
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    func testDesktopCredentialsAreRequiredAndConsumedOnceWithoutTrimmingThePassword() {
        var fields = DesktopAccountSignInFields()
        XCTAssertNil(fields.take())
        fields.email = "  draft@synthetic.example  "
        XCTAssertFalse(fields.canSubmit)
        fields.password = " synthetic-only "
        XCTAssertTrue(fields.canSubmit)
        let submission = fields.take()
        XCTAssertEqual(submission?.email, "draft@synthetic.example")
        XCTAssertTrue(submission?.password == " synthetic-only ")
        XCTAssertTrue(fields.email.isEmpty && fields.password.isEmpty)
        XCTAssertNil(fields.take())
        fields.email = "  "
        fields.password = "synthetic-only"
        XCTAssertFalse(fields.canSubmit)
    }

    func testDesktopAccountPanelSignsIntoConfiguredWorkspaceWithoutAutomaticDelivery() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try DraftFixture(savesDraftsOnly: true)
        try await fixture.service.install()
        let page = DesktopAccountView(
            account: fixture.account,
            publication: fixture.service,
            signOut: { await fixture.account.logout() },
            profiles: fixture.profiles
        )
        let host = PichiMeetingUIHost(page.padding(20), size: NSSize(width: 610, height: 750))
        defer { host.close() }
        let title = AppLocalization.text("account.action.signIn")
        let visible = await host.settle(atMost: 5) {
            AccessibilityTree.texts(under: host.view).contains(fixture.configuration.apiBaseURL.absoluteString)
        }
        XCTAssertTrue(visible)
        let email = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable && !($0 is NSSecureTextField) })
        let password = try XCTUnwrap(host.descendants(NSSecureTextField.self).first)
        try host.type("draft@synthetic.example", into: email)
        try host.type("synthetic-only", into: password)
        let enabled = await host.settle(atMost: 5) {
            AccessibilityTree.elements(labelled: title, under: host.view).first.flatMap(AccessibilityTree.isEnabled) == true
        }
        XCTAssertTrue(enabled)
        await host.press(title)
        let ready = await host.settle(atMost: 5) { fixture.account.context?.workspaceID == "9" && fixture.account.isSignInAvailable }
        XCTAssertTrue(ready)
        XCTAssertEqual(fixture.account.state, .signedIn)
        XCTAssertFalse(fixture.service.snapshot.cloudSyncEnabled)
        let requests = await fixture.transport.requestPaths
        XCTAssertTrue(requests.isEmpty)
        await fixture.shutdown()
    }

    /// A drafts-only build saves each admitted recording through the free route alone, and no
    /// later command on that draft can reach a paid report, assessment or billing route.
    func testCaptureTimeDraftUsesOnlyTheFreeRoute() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: true)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        let prepared = try await fixture.service.prepareAutomaticCapture()
        XCTAssertTrue(prepared, "Enabled delivery admits encrypted capture")

        let retained = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(retained.id)?.receipt?.analysisState == .draft }
        let accepted = try XCTUnwrap(fixture.record(retained.id))
        XCTAssertEqual(accepted.mobileDraft, true)
        XCTAssertEqual(accepted.automaticAccountContext, true)
        XCTAssertEqual(accepted.state, .accepted)
        XCTAssertNil(accepted.managerSpeakerHint, "A draft never infers the represented employee")
        XCTAssertNil(accepted.receipt?.billingState, "A draft receipt has no billing binding")
        XCTAssertEqual(accepted.receipt?.importID, retained.id.uuidString.lowercased())
        XCTAssertEqual(accepted.receipt?.recordingID, "201")
        let local = try await fixture.meetings.loadTranscript(id: retained.id)
        XCTAssertNotNil(local, "Draft acceptance respects the retention setting")
        let receipt = try XCTUnwrap(accepted.receipt)
        let status = try await fixture.service.status(for: retained.id)
        XCTAssertEqual(status, .accepted(receipt))

        // Repeating a command on a saved draft neither posts it again nor opens a paid route.
        try await fixture.service.send(retained.id)
        try await fixture.service.retry(retained.id)
        await assertNotAdmitted { try await fixture.service.reconcile(retained.id) }
        await assertNotAdmitted { _ = try await fixture.service.assessmentOptions(for: retained.id) }
        await assertNotAdmitted {
            try await fixture.service.resolveAssessment(retained.id, participantID: UUID(), criteriaIDs: ["31"])
        }
        let afterCommands = await fixture.transport.requestPaths
        XCTAssertEqual(afterCommands, [DraftFixtureTransport.draftPath], "Only one free draft request was sent")

        // With local removal on, an accepted draft is removed through the existing deletion owner.
        try await fixture.service.setDeleteLocalAfterAcceptance(true)
        let removed = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(removed.id)?.sourcePurged == true }
        let purged = try XCTUnwrap(fixture.record(removed.id))
        XCTAssertEqual(purged.receipt?.analysisState, .draft)
        XCTAssertNil(purged.transcriptBytes, "A settled draft keeps no transcript")
        let removedLocal = try await fixture.meetings.loadTranscript(id: removed.id)
        XCTAssertNil(removedLocal, "Local removal follows draft acceptance")

        // A user pause keeps local removal available without sending anything.
        await fixture.service.pause()
        try await fixture.service.activateCurrentProfile()
        XCTAssertEqual(fixture.service.snapshot.availability, .paused)
        let paths = await fixture.transport.requestPaths
        XCTAssertEqual(paths, [DraftFixtureTransport.draftPath, DraftFixtureTransport.draftPath])
        await fixture.shutdown()
    }

    func testDeletedRecordingIsNotSentWhenTheServerReturns() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: true)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        await fixture.transport.setOffline(true)
        let deleted = try await fixture.createSource(), kept = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(deleted.id)?.transcriptBytes != nil && fixture.record(kept.id)?.transcriptBytes != nil }

        try await fixture.meetings.delete(id: deleted.id)
        try await fixture.eventually { try fixture.record(deleted.id) == nil }
        XCTAssertNil(fixture.service.snapshot.items[deleted.id])

        await fixture.transport.setOffline(false)
        await fixture.service.notifyServerAvailabilityChanged()
        try await fixture.eventually { try fixture.record(kept.id)?.receipt != nil }
        let sent = await fixture.transport.receivedSources
        XCTAssertEqual(sent, [kept.id.uuidString.lowercased()], "Only the recording that still exists was sent")
        await fixture.shutdown()
    }

    /// A crash right after the files were removed leaves the frozen text in the queue.
    func testQueuedTextWithoutItsRecordingIsWithdrawnBeforeTheNextDelivery() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: true)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        await fixture.transport.setOffline(true)
        let lost = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(lost.id)?.state == .retryScheduled }
        let folder = try await fixture.meetings.existingSessionDirectory(for: lost.id)
        try FileManager.default.removeItem(at: XCTUnwrap(folder))

        await fixture.transport.setOffline(false)
        await fixture.service.notifyServerAvailabilityChanged()
        try await fixture.eventually { try fixture.record(lost.id) == nil }
        let sent = await fixture.transport.receivedSources
        XCTAssertTrue(sent.isEmpty)
        await fixture.shutdown()
    }

    func testDeletionStopsARequestThatIsWaitingForTheServer() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: true)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        await fixture.transport.setHolding(true)
        let source = try await fixture.createSource()
        try await fixture.eventually { await fixture.transport.isHoldingRequest }
        try await fixture.meetings.delete(id: source.id)
        try await fixture.eventually { try fixture.record(source.id) == nil }
        await fixture.transport.setHolding(false)
        let sent = await fixture.transport.receivedSources
        XCTAssertTrue(sent.isEmpty)
        // The queue goes on with the next recording.
        let next = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(next.id)?.receipt != nil }
        await fixture.shutdown()
    }

    func testDeletingASentRecordingKeepsItsReceiptAndNotItsText() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: true)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        let source = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(source.id)?.receipt != nil }
        let receipt = try XCTUnwrap(fixture.record(source.id)?.receipt)
        try await fixture.meetings.delete(id: source.id)
        try await fixture.eventually { try fixture.record(source.id)?.sourcePurged == true }
        let left = try XCTUnwrap(fixture.record(source.id))
        XCTAssertNil(left.transcriptBytes)
        XCTAssertEqual(left.receipt, receipt)
        XCTAssertEqual(fixture.service.snapshot.items[source.id], .accepted(receipt))
        await fixture.shutdown()
    }

    /// The files are removed first. When the list of recordings cannot be written after that, the deletion
    /// reports an error, and the text has to go all the same.
    func testTheTextGoesWithTheFilesWhenTheListCannotBeWritten() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: true)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        let source = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(source.id)?.receipt != nil }
        let existing = try await fixture.meetings.existingSessionDirectory(for: source.id)
        let folder = try XCTUnwrap(existing)
        let index = folder.deletingLastPathComponent().appendingPathComponent("index.json")
        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index.appendingPathComponent("in the way"), withIntermediateDirectories: true)

        do { try await fixture.meetings.delete(id: source.id); XCTFail("The list could not be written") } catch {}

        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try await fixture.eventually { try fixture.record(source.id)?.sourcePurged == true }
        XCTAssertNil(try fixture.record(source.id)?.transcriptBytes)
        await fixture.shutdown()
    }

    /// The deletion waits for the request that reads the receipt, and the app closes before that request ends.
    func testShutdownFinishesTheDeletionThatWaitsForAReceiptRequest() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: false)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        let source = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(source.id)?.receipt != nil }
        await fixture.transport.setHolding(true)
        // The receipt is on disk a moment before the delivery lets go of the recording. Until then the answer is "busy".
        let reading = Task {
            for _ in 0..<500 {
                do { return try await fixture.service.reconcile(source.id) } catch AccountError.busy {
                    try? await Task.sleep(for: .milliseconds(20))
                } catch { return }
            }
        }
        try await fixture.eventually { await fixture.transport.isHoldingRequest }
        try await fixture.meetings.delete(id: source.id)
        XCTAssertNotNil(try fixture.record(source.id)?.transcriptBytes, "The text goes only after the request")

        await fixture.service.shutdown()
        _ = await reading.value
        let left = try XCTUnwrap(fixture.record(source.id))
        XCTAssertNil(left.transcriptBytes)
        XCTAssertNotNil(left.receipt)
        await fixture.account.shutdown()
    }

    /// Paid deliveries that were waiting when the drafts-only build started keep their source
    /// and operation, but they are retired: they never reach the server and leave the queue.
    func testUpgradeToDraftsRetiresWaitingPaidDeliveryWithoutReplay() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: false)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        await fixture.transport.setOffline(true)
        let source = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(source.id)?.state == .retryScheduled }
        let waiting = try XCTUnwrap(fixture.record(source.id))
        XCTAssertNil(waiting.mobileDraft)
        XCTAssertNotNil(waiting.transcriptBytes)

        await fixture.service.shutdown()
        await fixture.transport.setOffline(false)
        try await fixture.restartService(savesDraftsOnly: true)
        try await fixture.eventually { try fixture.record(source.id)?.state == .retired }
        let retired = try XCTUnwrap(fixture.record(source.id))
        XCTAssertEqual(retired.operationID, waiting.operationID, "The immutable operation is kept, not replaced")
        XCTAssertEqual(retired.transcriptBytes, waiting.transcriptBytes, "The protected source is kept locally")
        XCTAssertNil(retired.nextAttemptAt)
        XCTAssertNil(retired.receipt)
        let status = try await fixture.service.status(for: source.id)
        XCTAssertEqual(status, .paused(.previousDelivery))

        try await fixture.service.send(source.id)
        do {
            try await fixture.service.retry(source.id)
            XCTFail("An explicit retry must not replay a retired paid operation")
        } catch {
            XCTAssertEqual(error as? PichiPublicationOutboxFailure, .invalidTransition)
        }
        let afterUpgrade = try XCTUnwrap(fixture.record(source.id))
        XCTAssertEqual(afterUpgrade.state, .retired, "Explicit commands leave the retired record as it was")
        let paths = await fixture.transport.onlineRequestPaths
        XCTAssertTrue(paths.isEmpty, "Nothing reached the server after the upgrade: \(paths)")

        let profile = PrivateProfileStorage.current
        let cipher = try fixture.cipher()
        await fixture.service.shutdown()
        let store = PichiPublicationOutboxStore(profile: profile, destination: .legacy(fixture.configuration), cipher: cipher)
        let pending = try await store.pendingRecords()
        XCTAssertTrue(pending.isEmpty, "Retired deliveries no longer occupy draft queue capacity")
        let reopened = try await store.record(id: source.id)
        XCTAssertEqual(reopened?.state, .retired, "A retired record survives a restart")
        await fixture.account.shutdown()
    }

    /// A paid delivery accepted before the upgrade may still wait for its local removal. With cloud
    /// saving off nothing retires it, and the drafts-only build must keep its recording. The same
    /// profile in a paid build finishes that removal, so the wait was real.
    func testUpgradeToDraftsKeepsARecordingWhosePaidRemovalWasPendingWhileSavingIsOff() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: false)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(true)
        fixture.removals.isBusy = true
        let source = try await fixture.createSource()
        try await fixture.eventually { try fixture.record(source.id)?.state == .acceptedCleanupPending }
        try await fixture.service.setCloudSyncEnabled(false)
        await fixture.service.shutdown()
        fixture.removals.isBusy = false

        try await fixture.restartService(savesDraftsOnly: true)
        XCTAssertTrue(fixture.service.snapshot.deleteLocalAfterAcceptance, "New drafts still follow the removal setting")
        XCTAssertEqual(fixture.removals.removed, [], "The earlier paid recording is not removed")
        let kept = try await fixture.meetings.loadTranscript(id: source.id)
        XCTAssertNotNil(kept)
        let record = try XCTUnwrap(fixture.record(source.id))
        XCTAssertNil(record.mobileDraft)
        XCTAssertNotNil(record.receipt)
        XCTAssertNotNil(record.transcriptBytes)
        XCTAssertNotEqual(record.sourcePurged, true)

        await fixture.service.shutdown()
        XCTAssertEqual(fixture.removals.removed, [], "The worker did not remove it either")
        try await fixture.restartService(savesDraftsOnly: false)
        try await fixture.eventually { fixture.removals.removed == [source.id] }
        await fixture.shutdown()
    }

    /// A draft admitted by the drafts-only build is never sent to the paid route by a build
    /// that delivers paid analyses: it stops with its recording kept.
    func testDraftAdmissionIsNotReplayedOnThePaidRoute() async throws {
        let fixture = try DraftFixture(savesDraftsOnly: true)
        try await fixture.start()
        try await fixture.service.setDeleteLocalAfterAcceptance(false)
        await fixture.transport.setOffline(true)
        let source = try await fixture.createSource()
        try await fixture.eventually {
            let state = try fixture.record(source.id)?.state
            return state == .retryScheduled || state == .paused
        }
        XCTAssertEqual(try fixture.record(source.id)?.mobileDraft, true)

        await fixture.service.shutdown()
        await fixture.transport.setOffline(false)
        try await fixture.restartService(savesDraftsOnly: false)
        await fixture.service.notifyServerAvailabilityChanged()
        try await fixture.service.send(source.id)
        try await fixture.eventually { try fixture.record(source.id)?.pauseReason == .previousDelivery }
        let stopped = try XCTUnwrap(fixture.record(source.id))
        XCTAssertEqual(stopped.state, .paused)
        XCTAssertNil(stopped.receipt)
        XCTAssertNotNil(stopped.transcriptBytes, "The recording is kept for the user")
        let status = try await fixture.service.status(for: source.id)
        XCTAssertEqual(status, .paused(.previousDelivery))
        let local = try await fixture.meetings.loadTranscript(id: source.id)
        XCTAssertNotNil(local)
        let paths = await fixture.transport.onlineRequestPaths
        XCTAssertTrue(paths.isEmpty, "Neither route received the earlier draft: \(paths)")
        await fixture.shutdown()
    }

    /// The new states have their own interface text, so a stopped earlier delivery and a saved
    /// draft never read like another pause reason or analysis result.
    func testDraftStatesHaveTheirOwnCopy() {
        let previous = DesktopCloudPublicationCopy.pause(.previousDelivery)
        let otherPauses: [PichiPublicationPauseReason] = [.userRequested, .profileTransition, .uncertainDelivery,
                                                          .authenticationRequired, .accountReview, .transportUnavailable]
        XCTAssertFalse(previous.isEmpty)
        XCTAssertFalse(otherPauses.map(DesktopCloudPublicationCopy.pause).contains(previous))
        let draft = DesktopCloudPublicationCopy.analysis(.draft)
        XCTAssertFalse(draft.isEmpty)
        let otherStates = PichiPublicationAnalysisState.allCases.filter { $0 != .draft }
        XCTAssertFalse(otherStates.map(DesktopCloudPublicationCopy.analysis).contains(draft))
    }

    private func assertNotAdmitted(_ operation: () async throws -> Void,
                                   file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("A draft must not open a paid operation", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? PichiPublicationOutboxFailure, .notAdmitted, file: file, line: line)
        }
    }
}

private let draftFixtureKey = Data(repeating: 0xA7, count: 32)

private enum DraftFixtureFailure: Error { case timeout, signIn }

@MainActor private final class DraftFixture {
    let configuration: LegacyAccountConfiguration
    let transport: DraftFixtureTransport
    let profiles: PrivateProfileService
    let account: AccountSessionService
    let removals = DraftFixtureRemovals()
    private let guestCipher: MeetingRecordingCipher
    private(set) var meetings: PrivateProfileMeetingStore
    private(set) var service: PichiCloudPublicationService

    init(savesDraftsOnly: Bool) throws {
        let configuration = LegacyAccountConfiguration(apiBaseURL: URL(string: "https://drafts.example")!,
                                                       bundleIdentifier: "ai.synthetic.voice")
        let transport = DraftFixtureTransport(configuration: configuration)
        let profiles = PrivateProfileService()
        try profiles.configure(isBusy: { false }, prepare: {}, activate: { _ in })
        let account = AccountSessionService(configuration: nil, browser: DraftFixtureBrowser(), transport: DraftFixtureOIDC(),
            credentials: DraftFixtureCredentials(), lifecycle: profiles,
            legacyConfiguration: configuration, legacyTransport: transport)
        let guestCipher = try MeetingRecordingCipher(profileID: "guest", key: draftFixtureKey)
        let meetings = PrivateProfileMeetingStore(sharedGuestCipherProvider: { guestCipher })
        self.configuration = configuration
        self.transport = transport
        self.profiles = profiles
        self.account = account
        self.guestCipher = guestCipher
        self.meetings = meetings
        self.service = Self.makeService(account: account, meetings: meetings, profiles: profiles, removals: removals,
                                        savesDraftsOnly: savesDraftsOnly)
    }

    private static func makeService(account: AccountSessionService, meetings: PrivateProfileMeetingStore,
                                    profiles: PrivateProfileService, removals: DraftFixtureRemovals,
                                    savesDraftsOnly: Bool) -> PichiCloudPublicationService {
        PichiCloudPublicationService(account: account, meetings: meetings, profiles: profiles, savesDraftsOnly: savesDraftsOnly,
            recordingCipher: { try MeetingRecordingCipher(profileID: $0.id, key: draftFixtureKey) },
            localEncryptionRequested: { _ in false },
            deleteAcceptedRecording: { id, owner, expectedSourceSHA256 in
                guard !removals.isBusy else { throw AccountError.busy }
                if let current = try await meetings.loadTranscript(id: id) {
                    guard try PichiProtectedPublicationSource.localFingerprint(for: current) == expectedSourceSHA256 else {
                        throw PichiPublicationOutboxFailure.receiptConflict
                    }
                }
                try await meetings.delete(id: id, expectedOwnership: owner)
                removals.removed.append(id)
            })
    }

    func start() async throws {
        try await service.install()
        await account.signIn(email: "draft@synthetic.example", password: "synthetic-only")
        guard account.presentationError == nil, account.context?.workspaceID == "9" else { throw DraftFixtureFailure.signIn }
        try await service.setCloudSyncEnabled(true)
    }

    /// A relaunch on the same signed-in profile, after the previous service has shut down,
    /// with another build of the delivery policy.
    func restartService(savesDraftsOnly: Bool) async throws {
        let guestCipher = self.guestCipher
        meetings = PrivateProfileMeetingStore(sharedGuestCipherProvider: { guestCipher })
        service = Self.makeService(account: account, meetings: meetings, profiles: profiles, removals: removals,
                                   savesDraftsOnly: savesDraftsOnly)
        try await service.install()
        try await service.activateCurrentProfile()
    }

    func shutdown() async {
        await service.shutdown()
        await account.shutdown()
    }

    func cipher() throws -> MeetingRecordingCipher {
        try MeetingRecordingCipher(profileID: PrivateProfileStorage.current.id, key: draftFixtureKey)
    }

    /// Reads the atomic snapshot on disk instead of opening a second live outbox actor,
    /// which would run crash recovery beside the active owner.
    func record(_ id: UUID) throws -> PichiPublicationOutboxRecord? {
        let profile = PrivateProfileStorage.current
        let cipher = try cipher()
        for leaf in ["settled", "pending"] {
            let file = profile.rootDirectory.appendingPathComponent(
                "CloudPublication/OutboxV1/" + leaf + "/" + id.uuidString.lowercased() + ".json")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            let bytes: Data
            do { bytes = try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { continue }
            let json = MeetingRecordingCipher.isEncryptedEnvelope(bytes)
                ? try cipher.open(bytes, sessionID: id, artifactKind: .publicationOutbox, maximumPlaintextBytes: 1_048_576) : bytes
            return try JSONDecoder().decode(PichiPublicationOutboxRecord.self, from: json)
        }
        return nil
    }

    /// Waits up to twelve seconds.
    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while !(try await condition()) {
            guard ContinuousClock.now < deadline else { throw DraftFixtureFailure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A completed protected in-room recording admitted through the real store and observer.
    func createSource() async throws -> MeetingSession {
        var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic draft Ёё", languageCode: "ru",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"), timestampDefaultTitle: true)
        configuration.audioStorageMode = .memoryOnly; configuration.piiRedactionEnabled = true
        configuration.requiresEncryptedPersistence = true
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(configuration: configuration,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000), timebase: timebase)
        session.state = .recording; session.audioStorageMode = .memoryOnly; session.piiRedactionEnabled = true
        session.profileOwnership = try await meetings.captureOwnership(for: session.id, configuration: configuration)
        let track = UUID(), speaker = UUID()
        session.audioTracks = [.init(id: track, kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic",
            format: nil, timebase: timebase, health: .waiting, chunks: [])]
        try await meetings.create(session)
        session.state = .completed; session.endedAt = session.startedAt.addingTimeInterval(5); session.transcriptIsComplete = true
        session.speakers = [.init(id: speaker, displayName: "Unidentified participant", diarizationClusterID: nil,
            trackKind: .microphone, isLocalUser: false, identityCandidates: [])]
        session.transcriptSegments = [.init(id: UUID(), start: .init(value: 0, timescale: 1), end: .init(value: 5, timescale: 1),
            sourceTrackID: track, speakerID: speaker, text: "Synthetic protected draft [PERSON].", revision: 0,
            status: .final, overlap: .none, completeness: .complete, attributionState: .assigned)]
        try await meetings.save(session)
        return session
    }
}

/// What the local deletion owner did. It can refuse, as the real one does while a recording is in use.
@MainActor private final class DraftFixtureRemovals {
    var isBusy = false
    var removed: [UUID] = []
}

@MainActor private final class DraftFixtureBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL { throw AccountError.unconfigured }
    func cancel() {}
}

private actor DraftFixtureCredentials: AccountCredentialStoring {
    func load() async throws -> AccountGrant? { nil }
    func save(_ grant: AccountGrant) async throws { throw AccountError.invalidConfiguration }
    func clear() async throws {}
}

private actor DraftFixtureOIDC: AccountTransporting {
    func authorizationURL(state: String, nonce: String, challenge: String) async throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func refresh(_ grant: AccountGrant) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func account(accessToken: String) async throws -> AccountSnapshot { throw AccountError.unconfigured }
    func revoke(refreshToken: String) async throws {}
}

/// The legacy server: one workspace, the free draft route and the paid import route.
/// While offline every call fails as an unreachable network.
private actor DraftFixtureTransport: LegacyAccountTransporting {
    static let draftPath = "/api/recordings/transcript-drafts"
    static let paidPath = "/api/recordings/transcript"
    let configuration: LegacyAccountConfiguration
    private var offline = false
    private(set) var requestPaths: [String] = []
    private(set) var onlineRequestPaths: [String] = []
    private(set) var receivedSources: [String] = []
    private var holds = false
    private(set) var isHoldingRequest = false

    /// The server takes the connection and does not answer.
    func setHolding(_ value: Bool) { holds = value }

    init(configuration: LegacyAccountConfiguration) { self.configuration = configuration }

    func setOffline(_ value: Bool) {
        offline = value
        if !value { onlineRequestPaths = [] }
    }

    func login(email: String, password: String, captchaToken: String?) async throws -> AccountSnapshot { try await account() }

    func account() async throws -> AccountSnapshot {
        if offline { throw LegacyAccountConnectivityFailure.unavailable }
        return .init(schemaVersion: 1, account: .init(id: "123", displayName: "Synthetic", email: nil),
            identity: .init(issuer: "", subject: "", legacyOrigin: configuration.apiBaseURL.absoluteString),
            organizations: [.init(id: "17", name: "Synthetic",
                                  workspaces: [.init(id: "9", name: "Synthetic", capabilities: ["recordings:import"])])],
            activeOrganizationID: "17")
    }

    func switchOrganization(_ organizationID: String) async throws -> AccountSnapshot { try await account() }
    func logout() async throws {}
    func clearSession() async {}
    func shutdown() async {}
    func sessionCookie() async throws -> LegacyAccountCookie? {
        .init(value: "synthetic-draft-cookie", receivedAt: Date().addingTimeInterval(-60), expiresAt: Date().addingTimeInterval(3_600))
    }
    func restoreSession(_ cookie: LegacyAccountCookie) async throws {}

    func perform(_ request: URLRequest) async throws -> LegacyAccountHTTPResponse {
        let path = request.url?.path ?? ""
        requestPaths.append(path)
        if offline { throw LegacyAccountConnectivityFailure.unavailable }
        if holds {
            isHoldingRequest = true
            defer { isHoldingRequest = false }
            try await Task.sleep(for: .seconds(60))
        }
        onlineRequestPaths.append(path)
        let body = request.httpBody ?? Data()
        let posted = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let source = posted?["transcriptImport"] as? [String: Any]
        guard let key = (source?["sessionID"] as? String)?.lowercased() else { throw AccountError.invalidConfiguration }
        receivedSources.append(key)
        switch path {
        case Self.draftPath:
            guard let posted, Set(posted.keys) == ["workspaceId", "title", "transcriptImport"] else {
                throw AccountError.invalidConfiguration
            }
            let row: [String: Any] = ["id": 201, "workspaceId": posted["workspaceId"]!, "uploadedById": 123,
                   "sourceMeetingId": key, "transcriptImport": source!]
            return .init(status: 201, body: try JSONSerialization.data(withJSONObject: row), retryAfter: nil)
        case Self.paidPath:
            var accepted = posted ?? [:]
            accepted["id"] = 101; accepted["uploadedById"] = 123; accepted["userId"] = 123
            accepted["managerSpeakerId"] = posted?["managerSpeakerId"] ?? NSNull(); accepted["analysisId"] = NSNull()
            accepted["criteriaIds"] = []; accepted["assessmentPolicyCriteriaIds"] = []
            accepted["importSourceId"] = key; accepted["transcriptionStatus"] = "completed"
            accepted["evaluationResults"] = NSNull(); accepted["importBillingStatus"] = "uncertain"
            return .init(status: 200, body: try JSONSerialization.data(withJSONObject: accepted), retryAfter: nil)
        default:
            throw AccountError.invalidConfiguration
        }
    }
}
