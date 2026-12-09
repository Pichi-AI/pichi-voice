import CoreMedia
import Foundation
import XCTest
@testable import PichiVoiceMobile

final class MobileSpeakerAdmissionTests: XCTestCase {
    private func profile(track: UUID, epoch: Int, slot: Int = 0, angle: Float = 0,
                         secondAngle: Float? = nil) -> MeetingSpeakerVoiceProfile {
        func vector(_ angle: Float) -> [Float] {
            [cos(angle), sin(angle)] + [Float](repeating: 0, count: 254)
        }
        return .init(token: .init(analysisEpochID: .init(trackID: track, ordinal: epoch), label: "slot-\(slot)"),
                     embeddings: [vector(angle), vector(secondAngle ?? angle)])
    }

    func testNativeSegmentIntervalsPreserveSpeakerTransitionsAndMonologuePresentation() throws {
        let track = UUID(), attempt = UUID()
        let epoch = MeetingAnalysisEpochID(trackID: track, ordinal: 0)
        let first = MeetingBackendSpeakerToken(analysisEpochID: epoch, label: "slot-0")
        let second = MeetingBackendSpeakerToken(analysisEpochID: epoch, label: "slot-1")
        let timings = [ASRSegmentTiming(text: "Здравствуйте, обсудим документ.", start: 0.2, end: 3),
                       .init(text: "Я уточню результаты.", start: 3.2, end: 5.5),
                       // Both real voice turns must meet the existing 5-second evidence
                       // policy; a 3-second secondary response is correctly kept unknown.
                       .init(text: "Хорошо, я вас слушаю.", start: 6, end: 11)]
        let result = ASRTranscriptionResult(text: timings.map(\.text).joined(separator: " "), segmentTimings: timings)
        let activity = [MeetingBackendSpeakerActivity(token: first, start: 0, end: 5.8),
                        .init(token: second, start: 5.8, end: 12)]
        let coarse = try MeetingParakeetNemotronBackend.pcmUnits(result: .init(text: result.text), words: [],
            epoch: epoch, duration: 12, activity: activity, identityTokens: [first, second])
        XCTAssertEqual(coarse.count, 1)
        guard case .ambiguous = coarse[0].speaker else { return XCTFail("Whole-window timing cannot choose between two voices") }
        let units = try MeetingParakeetNemotronBackend.pcmUnits(result: result, words: [],
            epoch: epoch, duration: 12, activity: activity, identityTokens: [first, second])
        XCTAssertEqual(units.map(\.precision), [.utterance, .utterance, .utterance])
        XCTAssertEqual(units.map(\.analysisStart), [0.2, 3.2, 6])
        XCTAssertEqual(units.map(\.analysisEnd), [3, 5.5, 11])
        XCTAssertEqual(units.map(\.speaker), [.assigned(first), .assigned(first), .assigned(second)])
        let batch = try MeetingTranscriptAssembler().assemblePCMWindow(attemptID: attempt,
            epoch: epoch, offset: 10, duration: 12, units: units)
        XCTAssertEqual(batch.speakers.count, 2)
        XCTAssertEqual(batch.segments.map { $0.start.seconds }, [10.2, 13.2, 16])
        var session = MeetingSession(configuration: .init(mode: .inRoom, title: "Synthetic native segments",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic")),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1,
                machTimebaseDenominator: 1, firstPresentationTime: nil))
        session.speakers = batch.speakers
        let paragraphs = MeetingTranscriptExporter.displayParagraphs(for: batch.segments, in: session)
        XCTAssertEqual(paragraphs.count, 2, "Multiple native intervals from the same speaker remain one readable turn")
        let firstParagraph = try XCTUnwrap(paragraphs.first)
        let secondParagraph = try XCTUnwrap(paragraphs.dropFirst().first)
        XCTAssertEqual(firstParagraph.text, "Здравствуйте, обсудим документ. Я уточню результаты.")
        XCTAssertEqual(secondParagraph.text, "Хорошо, я вас слушаю.")
        XCTAssertEqual(paragraphs.flatMap(\.segments), batch.segments, "Presentation must retain canonical boundaries")
        let noIdentity = try MeetingParakeetNemotronBackend.pcmUnits(result: result, words: [], epoch: epoch,
            duration: 12, activity: activity, identityTokens: [])
        XCTAssertTrue(noIdentity.allSatisfy { $0.speaker == .unassigned }, "Timing alone cannot mint identity")
    }

    func testNativeSegmentThatCrossesTwoVoicesRemainsAmbiguous() throws {
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        let first = MeetingBackendSpeakerToken(analysisEpochID: epoch, label: "slot-0")
        let second = MeetingBackendSpeakerToken(analysisEpochID: epoch, label: "slot-1")
        let units = try MeetingParakeetNemotronBackend.pcmUnits(result: .init(text: "Mixed native segment.",
            segmentTimings: [.init(text: "Mixed native segment.", start: 0.2, end: 9)]), words: [],
            epoch: epoch, duration: 12, activity: [.init(token: first, start: 0, end: 6),
                .init(token: second, start: 6, end: 12)], identityTokens: [first, second])
        XCTAssertEqual(units.count, 1)
        XCTAssertEqual(units[0].precision, .utterance)
        guard case .ambiguous = units[0].speaker else { return XCTFail("Never split a native utterance at fabricated word boundaries") }
    }

    func testInvalidNativeSegmentMetadataFallsBackWithoutDroppingUnalignedText() throws {
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        for segments: [ASRSegmentTiming] in [
            [.init(text: "Keep", start: 0, end: 1)],
            [.init(text: "Keep every word.", start: 0, end: 13)],
            [.init(text: "Keep every", start: 0, end: 8), .init(text: "word.", start: 7, end: 9)]
        ] {
            let units = try MeetingParakeetNemotronBackend.pcmUnits(result: .init(text: "Keep every word.",
                segmentTimings: segments), words: [], epoch: epoch, duration: 12, activity: [], identityTokens: [])
            XCTAssertEqual(units.count, 1)
            XCTAssertEqual(units[0].text, "Keep every word.")
            XCTAssertEqual(units[0].analysisStart, 0)
            XCTAssertEqual(units[0].analysisEnd, 12)
            XCTAssertEqual(units[0].speaker, .unassigned)
        }
    }

    private func ownerSnapshot() -> MeetingOwnerVoiceProfileSnapshot {
        .init(metadata: .init(generation: UUID(), enrolledAt: Date(timeIntervalSince1970: 1)),
              encoderFingerprint: MeetingOwnerVoiceProfileStore.encoderFingerprint,
              embeddings: [[1, 0] + [Float](repeating: 0, count: 254),
                           [1, 0] + [Float](repeating: 0, count: 254)])
    }

    /// Attempt-local voice evidence carried between this fixture's synthetic windows. Production
    /// attributes speakers once per attempt; these windows only feed the coordinator's checkpoints.
    private final class OwnerWindowEvidence {
        var profiles: [MeetingSpeakerVoiceProfile] = []
        var speakers: [MeetingSessionSpeaker] = []
    }

    /// Real matching and canonical assembly; only the encoder's input embeddings are synthetic.
    /// No runtime, capture or model behavior is reimplemented.
    private func ownerBatch(current: [MeetingSpeakerVoiceProfile], attempt: UUID,
                            state: OwnerWindowEvidence, speakerNameFormat: String = "Speaker %lld") throws -> MeetingPCMTranscriptBatch {
        let epoch = try XCTUnwrap(current.first).token.analysisEpochID
        let profiles = state.profiles + current
        let allLinks = MeetingSpeakerVoiceMatcher.links(profiles: profiles,
            allowedTokens: Set(profiles.map(\.token)))
        let owner = MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.ownerSnapshot(),
            profiles: profiles, identityLinks: allLinks)
        let units = current.enumerated().map { index, profile in
            MeetingFinalTextUnit(id: "owner-reconciliation:\(epoch):\(index)", trackID: epoch.trackID,
                analysisEpochID: epoch, precision: .utterance, text: "Synthetic voice phrase",
                analysisStart: Double(index * 6), analysisEnd: Double(index * 6 + 6),
                speaker: .assigned(profile.token),
                analysisSpanIDs: [])
        }
        let batch = try MeetingTranscriptAssembler(speakerNameFormat: speakerNameFormat).assemblePCMWindow(attemptID: attempt,
            epoch: epoch, offset: Double(epoch.ordinal * 6), duration: Double(current.count * 6),
            units: units, identityLinks: allLinks.filter { $0.token.analysisEpochID == epoch }, priorSpeakers: state.speakers,
            confirmedLocalUserTokens: owner)
        state.profiles = profiles
        state.speakers = batch.mergingSpeakers(into: state.speakers)
        return batch
    }

    func testLaterAmbiguousVoiceRevokesEarlierOwnerAbsentFromCurrentWindow() throws {
        let state = OwnerWindowEvidence(), track = UUID(), attempt = UUID()
        let first = try self.ownerBatch(current: [profile(track: track, epoch: 0, angle: 0.4)],
            attempt: attempt, state: state)
        let owner = try XCTUnwrap(first.speakers.first)
        XCTAssertTrue(owner.isLocalUser)
        XCTAssertEqual(owner.displayName, "Speaker 1", "The owner marker must never replace the stable raw alias")
        let ambiguous = try self.ownerBatch(current: [profile(track: track, epoch: 1, angle: -0.4)],
            attempt: attempt, state: state)
        XCTAssertEqual(ambiguous.speakers.count, 2)
        XCTAssertTrue(ambiguous.speakers.allSatisfy { !$0.isLocalUser })
        XCTAssertEqual(ambiguous.speakers.first(where: { $0.id == owner.id })?.displayName, "Speaker 2",
            "An initially confirmed owner had no published number; demotion must preserve the other speaker's number 1")
        XCTAssertTrue(state.speakers.allSatisfy { !$0.isLocalUser }, "Revocation must survive merging into the attempt's speakers")
        XCTAssertEqual(Set(state.speakers.map(\.displayName)), ["Speaker 1", "Speaker 2"])
    }

    func testLaterEvidencePromotesExistingOwnerAndPreservesStableIdentity() throws {
        let state = OwnerWindowEvidence(), track = UUID(), attempt = UUID()
        let initial = try self.ownerBatch(current: [profile(track: track, epoch: 0),
            profile(track: track, epoch: 0, slot: 1, angle: 0.3)], attempt: attempt, state: state)
        XCTAssertTrue(initial.speakers.allSatisfy { !$0.isLocalUser })
        let firstID = try XCTUnwrap(initial.segments.first?.speakerID)
        let resolved = try self.ownerBatch(current: [profile(track: track, epoch: 1, angle: 0.8)],
            attempt: attempt, state: state)
        XCTAssertEqual(resolved.speakers.filter(\.isLocalUser).map(\.id), [firstID],
            "Global owner evidence can promote a prior speaker absent from this window")
        let returned = try self.ownerBatch(current: [profile(track: track, epoch: 2)],
            attempt: attempt, state: state)
        XCTAssertEqual(returned.segments.first?.speakerID, firstID)
        XCTAssertEqual(state.speakers.filter(\.isLocalUser).map(\.id), [firstID])
        XCTAssertEqual(state.speakers.first(where: { $0.id == firstID })?.displayName, "Speaker 1")
    }

    @MainActor
    func testConfirmedOwnerAndOtherNumberSurviveStopAndFreshStoreReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OwnerStop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "OwnerStop.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let store = MeetingSessionStore(rootDirectory: root)
        let processing = OwnerCheckpointProcessing(completesUsingCheckpoint: true)
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic-mic",
            sourceDisplayName: "Synthetic microphone", format: nil,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
            health: .waiting, chunks: [])
        let coordinator = MeetingSessionCoordinator(store: store, capture: OwnerCheckpointCapture(track: track),
            processing: processing, audioArbiter: OwnerCheckpointArbiter(), settings: settings)
        addTeardownBlock { await coordinator.shutdownForTermination() }
        var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic owner Stop",
            microphone: .init(captureDeviceID: "synthetic-mic", displayName: "Synthetic microphone"))
        configuration.languageCode = "en"
        configuration.audioStorageMode = .memoryOnly
        configuration.transcriptionBackendID = MeetingBackendID.productionDefault.rawValue
        let session = try await coordinator.startRecording(configuration: configuration)
        let attempt = UUID(), identity = OwnerWindowEvidence()
        let anonymous = try self.ownerBatch(current: [profile(track: track.id, epoch: 0),
            profile(track: track.id, epoch: 0, slot: 1, angle: 0.3)], attempt: attempt, state: identity)
        XCTAssertTrue(anonymous.speakers.allSatisfy { !$0.isLocalUser })
        XCTAssertEqual(anonymous.speakers.map(\.generatedParticipantNumber), [1, 2])
        try await processing.checkpoint(anonymous)
        let token = MeetingBackendSpeakerToken(analysisEpochID: .init(trackID: track.id, ordinal: 0), label: "slot-0")
        let promoted = MeetingTranscriptAssembler.applyingLocalUserTokens(to: anonymous.speakers,
            attemptID: attempt, tokens: [token], speakerNameFormat: "Frozen %lld")
        try await processing.checkpoint(.init(segments: [], speakers: promoted))
        XCTAssertEqual(coordinator.activeSession?.speakers.filter(\.isLocalUser).count, 1)
        // Combined regression: a short unresolved turn takes the real protected-tail path
        // after owner promotion, then merges through the coordinator and durable store.
        // Runtime refresh scoring has separate actual-source tests; this verifies its
        // retained owner result is not erased by unresolved reading text. With no nearby
        // acoustic anchor, the brief reply reuses an admitted source participant for reading
        // without consuming another participant ID or inventing native identity evidence.
        let unresolved = MeetingTranscriptSegment(id: UUID(),
            start: .init(value: 20_100, timescale: 1_000),
            end: .init(value: 20_400, timescale: 1_000), sourceTrackID: track.id,
            speakerID: nil, text: "Synthetic brief reply.", revision: 0, status: .final,
            overlap: .none, completeness: .complete, attributionState: .unassigned,
            nativePrecision: .word, nativeUnitID: "combined-short-reply",
            nativeSpeakerAssignment: .unassigned, nativeTiming: .init(start: 20.1, end: 20.4))
        var tail = try MeetingStreamingProtectedWordTail(attemptID: attempt,
            epoch: token.analysisEpochID, speakerNameFormat: "Frozen %lld", priorSpeakers: promoted)
        let finalTail = try tail.finish(safeWords: .init(segments: [unresolved]), activity: [],
            watermarks: .init(asrStableThrough: 21, diarizationProcessedThrough: 21, privacySafeThrough: 21),
            attemptID: attempt, epoch: token.analysisEpochID)
        XCTAssertEqual(finalTail.inserted.first?.speakerID, promoted.first?.id)
        XCTAssertEqual(finalTail.inserted.first?.speakerAttribution?.rule, .readingParticipantContext)
        XCTAssertNil(finalTail.inserted.first?.speakerAttribution?.selectedToken)
        XCTAssertNil(finalTail.inserted.first?.speakerIdentityIsProvisional)
        XCTAssertEqual(finalTail.inserted.first?.text, unresolved.text)
        XCTAssertEqual(finalTail.speakers.map(\.id), promoted.map(\.id))
        XCTAssertEqual(finalTail.inserted.first?.nativeSpeakerAssignment, unresolved.nativeSpeakerAssignment)
        XCTAssertEqual(finalTail.inserted.first?.nativeTiming, unresolved.nativeTiming)
        try await processing.checkpoint(.init(segments: finalTail.inserted, speakers: finalTail.speakers))
        XCTAssertEqual(coordinator.activeSession?.speakers.filter(\.isLocalUser).count, 1)
        let stopped = try await coordinator.stopAndTranscribe()
        let stored = try await MeetingSessionStore(rootDirectory: root).load(id: session.id)
        let reopened = try XCTUnwrap(stored)
        XCTAssertEqual(stopped.state, .completed)
        XCTAssertEqual(reopened.speakers, stopped.speakers)
        XCTAssertEqual(reopened.speakers.map(\.id), anonymous.speakers.map(\.id))
        XCTAssertEqual(reopened.speakers.map(\.generatedParticipantNumber), [1, 2])
        XCTAssertTrue(reopened.speakers.allSatisfy { !$0.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        XCTAssertEqual(reopened.speakers.filter(\.isLocalUser).map(\.id), promoted.filter(\.isLocalUser).map(\.id))
        XCTAssertEqual(reopened.transcriptSegments, anonymous.segments + finalTail.inserted)
    }

    func testDurablePCMCheckpointsPromoteAndRevokeOwnerWithoutReplacingManualAliases() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OwnerCheckpoint-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "OwnerCheckpoint.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let store = MeetingSessionStore(rootDirectory: root)
        let processing = OwnerCheckpointProcessing()
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic-mic",
            sourceDisplayName: "Synthetic microphone", format: nil,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
            health: .waiting, chunks: [])
        let coordinator = MeetingSessionCoordinator(store: store, capture: OwnerCheckpointCapture(track: track),
            processing: processing, audioArbiter: OwnerCheckpointArbiter(), settings: settings)
        addTeardownBlock { await coordinator.shutdownForTermination() }
        var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic owner checkpoint",
            microphone: .init(captureDeviceID: "synthetic-mic", displayName: "Synthetic microphone"))
        configuration.languageCode = "en"
        configuration.audioStorageMode = .memoryOnly
        configuration.transcriptionBackendID = MeetingBackendID.productionDefault.rawValue
        let session = try await coordinator.startRecording(configuration: configuration)
        let state = OwnerWindowEvidence(), attempt = UUID()
        var initial = try self.ownerBatch(current: [profile(track: track.id, epoch: 0),
            profile(track: track.id, epoch: 0, slot: 1, angle: 0.3)], attempt: attempt, state: state, speakerNameFormat: "Frozen %lld")
        let firstID = try XCTUnwrap(initial.segments.first?.speakerID)
        let firstIndex = try XCTUnwrap(initial.speakers.firstIndex(where: { $0.id == firstID }))
        initial.speakers[firstIndex].displayName = "Synthetic custom alias"
        initial.speakers[firstIndex].generatedParticipantNumber = nil
        try await processing.checkpoint(initial)
        let promoted = try self.ownerBatch(current: [profile(track: track.id, epoch: 1, angle: 0.8)],
            attempt: attempt, state: state, speakerNameFormat: "Frozen %lld")
        try await processing.checkpoint(promoted)
        let promotedStored = try await store.load(id: session.id)
        let promotedDisk = try XCTUnwrap(promotedStored)
        XCTAssertEqual(promotedDisk.speakers.filter(\.isLocalUser).map(\.id), [firstID])
        XCTAssertEqual(promotedDisk.speakers.first(where: { $0.id == firstID })?.displayName, "Synthetic custom alias")
        // A newly admitted independent near-owner voice makes the full evidence ambiguous.
        let revoked = try self.ownerBatch(current: [profile(track: track.id, epoch: 2, angle: 0.1),
            profile(track: track.id, epoch: 2, slot: 1, angle: -0.1)],
            attempt: attempt, state: state, speakerNameFormat: "Frozen %lld")
        XCTAssertTrue(revoked.speakers.allSatisfy { !$0.isLocalUser })
        try await processing.checkpoint(revoked)
        let revokedStored = try await store.load(id: session.id)
        let revokedDisk = try XCTUnwrap(revokedStored)
        XCTAssertTrue(revokedDisk.speakers.allSatisfy { !$0.isLocalUser })
        XCTAssertEqual(revokedDisk.speakers.first(where: { $0.id == firstID })?.displayName, "Synthetic custom alias")
        XCTAssertEqual(revokedDisk.transcriptSegments.map(\.id), (initial.segments + promoted.segments + revoked.segments).map(\.id))
        XCTAssertEqual(revokedDisk.transcriptSegments.map(\.text), (initial.segments + promoted.segments + revoked.segments).map(\.text))
        XCTAssertEqual(coordinator.activeSession?.speakers, revokedDisk.speakers)
        for speaker in revokedDisk.speakers {
            if let number = speaker.generatedParticipantNumber, number > 0 {
                XCTAssertEqual(speaker.displayName, String(format: "Frozen %lld", number),
                    "The durable merge must use producer-frozen labels rather than the current interface template")
            }
        }
        await coordinator.shutdownForTermination()
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        XCTAssertFalse(files.contains { ["caf", "wav", "m4a"].contains(URL(fileURLWithPath: $0).pathExtension) })
    }

}


/// Explicit synthetic checkpoint processor. The coordinator, session store and speaker
/// reconciliation run unchanged; this fixture never owns microphone or inference resources.
@MainActor
private final class OwnerCheckpointProcessing: MeetingProcessingControlling {
    private var operation: (@MainActor (MeetingPCMTranscriptBatch) async throws -> Void)?
    private let completesUsingCheckpoint: Bool
    init(completesUsingCheckpoint: Bool = false) { self.completesUsingCheckpoint = completesUsingCheckpoint }
    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        try XCTUnwrap(MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID))
    }
    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
        checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws {
        self.operation = checkpoint
    }
    func checkpoint(_ batch: MeetingPCMTranscriptBatch) async throws { try await XCTUnwrap(self.operation)(batch) }
    func cancelMemoryAudio(sessionID: MeetingSessionID) async { self.operation = nil }
    func process(session: MeetingSession, sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        guard self.completesUsingCheckpoint else { throw CancellationError() }
        var attempt = try XCTUnwrap(session.processingAttempts.last)
        attempt.stage = .completed
        attempt.completedAt = Date()
        return .init(speakers: session.speakers, segments: session.transcriptSegments, attempt: attempt)
    }
}

private struct OwnerCheckpointCapture: MeetingCaptureControlling {
    let track: MeetingAudioTrack
    func preflightPermissions() async throws {}
    func start(session: MeetingSession, configuration: MeetingCaptureConfiguration, sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
        .init(tracks: [self.track], firstPresentationTime: nil)
    }
    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult { .init(tracks: [self.track], stoppedAt: Date()) }
    func shutdownForTermination() async {}
}

@MainActor
private final class OwnerCheckpointArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { .init(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}
