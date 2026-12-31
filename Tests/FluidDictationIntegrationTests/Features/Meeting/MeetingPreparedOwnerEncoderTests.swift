import AVFoundation
import CoreMedia
import Foundation
import XCTest
#if os(iOS)
@testable import PichiVoiceMobile
#else
@testable import FluidVoice_Debug
#endif

@MainActor
final class MeetingPreparedOwnerEncoderTests: XCTestCase {
    func testLiveRefreshReusesOneGraphAndCleanupReleasesIt() async throws {
        let probe = GraphProbe()
        let session = self.session()
        session.prepareOwnerGraphIfNeeded { probe.load() }
        session.prepareOwnerGraphIfNeeded { XCTFail("A second load would replace the admitted graph"); return nil }
        try await self.process(seconds: 22, session: session)
        XCTAssertEqual(probe.events, ["load", "validate", "80000", "80000", "validate", "80000"],
                       "The first clip of the voice did not change, so only the latest one is encoded again")
        XCTAssertTrue(probe.isResident)
        await session.cleanup()
        XCTAssertFalse(probe.isResident, "The adapter itself is still alive")
        session.prepareOwnerGraphIfNeeded { XCTFail("A closed adapter cannot start a new load"); return nil }
        await session.cleanup()
    }

    func testArtifactFailureRetiresGraphAndPreservesEarlierFullProof() async throws {
        let probe = GraphProbe(failure: .secondValidation)
        let session = self.session()
        session.prepareOwnerGraphIfNeeded { probe.load() }
        try await self.process(seconds: 22, session: session)
        XCTAssertEqual(probe.events, ["load", "validate", "80000", "80000", "validate"])
        XCTAssertFalse(probe.isResident)
        await session.cleanup()
    }

    func testInvalidEmbeddingRetiresGraphWithoutConfirmingOwner() async throws {
        let probe = GraphProbe(failure: .invalidEmbedding)
        let session = self.session()
        session.prepareOwnerGraphIfNeeded { probe.load() }
        try await self.process(seconds: 22, session: session, confirmed: false)
        XCTAssertEqual(probe.events, ["load", "validate", "80000", "80000"])
        XCTAssertFalse(probe.isResident)
        await session.cleanup()
    }

    func testShortOwnerAtEOFUsesPreparedGraphAndFirstClipBound() async throws {
        for matches in [true, false] {
            let probe = GraphProbe(matches: matches)
            let session = self.session()
            session.prepareOwnerGraphIfNeeded { probe.load() }
            try await self.process(seconds: 8, session: session, confirmed: matches)
            XCTAssertEqual(probe.events, matches ? ["load", "validate", "61440", "61440"] : ["load", "validate", "61440"])
            await session.cleanup()
            XCTAssertFalse(probe.isResident)
        }
    }

    func testOnlyAnsweredClipsOfTheLastRequestAreReused() throws {
        func voice(_ values: [Float]) -> MeetingSpeakerVoiceSamples {
            .init(token: .init(analysisEpochID: .init(trackID: UUID(), ordinal: 0), label: "slot-0"),
                  clips: values.map { [Float](repeating: $0, count: 48_000) })
        }
        var asked: [Float] = [], refuses = false
        let graph = MeetingSpeakerVoiceEncoder.Prepared(validate: {}, extract: { clip in
            asked.append(clip[0])
            return refuses ? [] : [clip[0]] + [Float](repeating: 0, count: 255)
        })
        func embeddings(_ values: [Float]) throws -> [Float] {
            guard case let .measured(profiles) = try graph.encoder([voice(values)], nil) else { return [] }
            return profiles.flatMap(\.embeddings).map { $0[0] }
        }
        XCTAssertEqual(try embeddings([1, 2]), [1, 2])
        XCTAssertEqual(try embeddings([1, 3]), [1, 3])
        XCTAssertEqual(asked, [1, 2, 3])
        XCTAssertEqual(try embeddings([2, 1]), [2, 1])
        XCTAssertEqual(asked, [1, 2, 3, 2], "A clip that left the request is forgotten")
        refuses = true
        XCTAssertEqual(try embeddings([1, 4]), [])
        refuses = false
        XCTAssertEqual(try embeddings([1, 4]), [1, 4])
        XCTAssertEqual(asked, [1, 2, 3, 2, 4, 4], "A refused clip is encoded again")
    }

    func testMissingPreparationFallsBackWithoutLosingCoverage() async throws {
        let session = self.session()
        session.prepareOwnerGraphIfNeeded { nil }
        // The fallback's isolated model directory is missing as well.
        try await self.process(seconds: 8, session: session, confirmed: false)
        await session.cleanup()
    }

    func testCleanupCancelsAndJoinsPreparationWithoutSpeech() async {
        let probe = GraphProbe()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, hold) = AsyncStream<Void>.makeStream()
        let session = self.session()
        session.prepareOwnerGraphIfNeeded {
            signal.finish()
            for await _ in waiting {}
            XCTAssertTrue(Task.isCancelled)
            // A synchronous native loader can still return a result after cancellation.
            return probe.load()
        }
        for await _ in started {}
        await session.cleanup()
        hold.finish()
        XCTAssertEqual(probe.events, ["load"])
        XCTAssertFalse(probe.isResident)
    }

    func testAnonymousSharedAndLegacySessionsNeverStartPreparation() async {
        for session in [self.session(enrolled: false), self.session(shared: true), self.session(v5: false)] {
            session.prepareOwnerGraphIfNeeded { XCTFail("No per-track owner graph"); return nil }
            await session.cleanup()
        }
    }

    func testIdleGraphTransfersOnceAndRejectsChangedSelection() {
        typealias Idle = MeetingSpeakerVoiceEncoder.IdleGraph
        let url = URL(fileURLWithPath: "/synthetic/voice")
        let profile = UUID(), enrollment = UUID()
        let original = Idle.Selection(directory: url, profileGeneration: profile, enrollmentGeneration: enrollment)
        let selections: [Idle.Selection?] = [
            nil,
            .init(directory: url.appendingPathComponent("other"), profileGeneration: profile, enrollmentGeneration: enrollment),
            .init(directory: url, profileGeneration: UUID(), enrollmentGeneration: enrollment),
            .init(directory: url, profileGeneration: profile, enrollmentGeneration: UUID()),
            original
        ]
        for selection in selections {
            var slot = Idle()
            let graph = MeetingSpeakerVoiceEncoder.Prepared(validate: {}, extract: { _ in [] })
            slot.park(graph, for: original)
            XCTAssertEqual(slot.take(for: selection) === graph, selection == original)
            XCTAssertNil(slot.take(for: original))
        }
    }

    private func session(enrolled: Bool = true, shared: Bool = false, v5: Bool = true) -> MeetingPreparedStreamingRuntime {
        let vector = [Float(1)] + [Float](repeating: 0, count: 255)
        let profile = MeetingNemotronModelProfile.experimentalFast128FP16CPU
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let owner = MeetingOwnerVoiceProfileSnapshot(
            metadata: .init(generation: UUID(), enrolledAt: Date()),
            encoderFingerprint: MeetingOwnerVoiceProfileStore.encoderFingerprint,
            embeddings: [vector, vector]
        )
        let runtime = MeetingParakeetNemotronRuntime(
            asrServiceProvider: { fatalError("Synthetic speech only") },
            modelLocator: MeetingNemotronModelLocator(environment: [:], profile: profile, appFolder: missing),
            voiceModelDirectory: missing,
            ownerVoiceProfileSnapshot: enrolled ? owner : nil
        )
        return MeetingPreparedStreamingRuntime(
            runtime: runtime,
            asr: SilentASR(),
            diarizer: OneVoice(),
            trackID: UUID(),
            attemptID: UUID(),
            configuration: .init(
                asrModel: PichiMeetingProviderFactory.gigaamModelID,
                asrArtifactFingerprint: "synthetic",
                languageCode: "ru",
                diarizationFingerprint: v5 ? profile.ownerV5StreamingFingerprint : profile.ownerContinuityFingerprint,
                speakerProcessingMode: .streaming
            ),
            speakerNameFormat: "Speaker %lld",
            collectOwnerEvidence: enrolled,
            useAdaptiveOwnerEvidence: true,
            verifyOwnerDuringCapture: true,
            ownerVerificationPolicy: .streamingV4,
            preserveOwnerCadenceAtEOF: true,
            preserveOwnerEvidenceOnInconclusiveRefresh: true,
            allowShortOwnerAtEOF: v5,
            inferenceGate: shared ? MeetingStreamingInferenceGate() : nil,
            onProgress: { _ in }
        )
    }

    private func process(seconds: Int, session: MeetingPreparedStreamingRuntime, confirmed: Bool = true) async throws {
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20,
            recognize: { window, offset in
                try await session.recognize(window: window, offset: offset, preview: nil).batch
            },
            checkpoint: { _ in },
            didProcessWindow: { try await session.recordWindowProcessing($0) },
            finalize: {
                let final = try await session.finishStreaming()
                XCTAssertEqual(final.acceptedThroughSample, seconds * 16_000)
                XCTAssertEqual(final.processedThroughSample, final.acceptedThroughSample)
                XCTAssertEqual(final.asrStableThroughSample, final.acceptedThroughSample)
                XCTAssertEqual(final.confirmedLocalUserTokens?.count, confirmed ? 1 : 0)
                return final.batch
            },
            failure: { XCTFail("Unexpected processing failure \($0)") }
        )
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        for second in 0..<seconds {
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            pcm.frameLength = 16_000
            let data = try XCTUnwrap(pcm.floatChannelData?[0])
            for index in 0..<16_000 { data[index] = 0.1 * sin(Float(second * 16_000 + index) * 0.031) }
            let packet = try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm, presentationTime: CMTime(value: Int64(second), timescale: 1))
            XCTAssertTrue(consumer.enqueue(packet))
        }
        try await consumer.finish()
        try session.requireFinished()
    }
}

#if os(iOS)
// Exercise the mobile trace reader with the same two EOF paths as the prepared encoder above.
private extension MobileMeetingEndToEndTests.OwnerOracleFixture {
    func shortEvents(_ outcome: String, slots: [String] = [], overrides: [String: String] = [:]) -> [StreamingOwnerIdentityOracle.Event] {
        var decision = fields(slots: slots, outcome: outcome)
        decision["policy"] = "streamingV5Short"
        decision["fullEvidenceProfiles"] = "0"
        decision["inconclusiveRefreshProfiles"] = "0"
        if outcome == "firstClipReference" {
            decision["encodedProfiles"] = "0"
            decision["candidateProfiles"] = "0"
        }
        decision.merge(overrides) { _, new in new }
        return [activity([(4, 0, manifest.sourceFrames)]), event("owner_verification", fields: decision),
            event("owner_observation", fields: fields(slots: slots))]
    }
}

extension MobileMeetingEndToEndTests {
    func testOwnerIdentityOracleV5ShortConfirmsOnlyReviewedOwnerAtEOF() throws {
        let owner = OwnerOracleFixture(intervals: [.init(startFrame: 0, endFrame: 128_000, identity: .owner)], expectedOwner: 1)
        let live = [owner.activity([(4, 0, 112_000)], accepted: 112_000, final: false),
            owner.event("owner_observation", fields: owner.fields(accepted: 112_000, final: false))]
        let report = try owner.evaluate(live + owner.shortEvents("confirmed", slots: ["slot-4"]))
        XCTAssertTrue(report.accepted)
        XCTAssertEqual(report.candidateEvaluationCalls, 1)
        XCTAssertEqual(report.confirmedDecisionCalls, 1)
        XCTAssertEqual(report.confirmedObservationCalls, 1)
        XCTAssertNil(report.canonicalFirstOwnerSeconds)

        let other = OwnerOracleFixture(intervals: [.init(startFrame: 0, endFrame: 128_000, identity: .nonowner)], expectedOwner: 0)
        let rejected = try other.evaluate(other.shortEvents("confirmed", slots: ["slot-4"]))
        XCTAssertFalse(rejected.accepted)
        XCTAssertTrue(rejected.failures.contains("confirmedReviewedNonowner"))
        for outcome in ["referenceDistance", "noValidCandidates", "insufficientEvidence"] {
            let negative = try other.evaluate(other.shortEvents(outcome))
            XCTAssertTrue(negative.accepted)
            XCTAssertEqual(negative.candidateEvaluationCalls, 1)
            XCTAssertEqual(negative.unconfirmedDecisionCalls, 1)
            XCTAssertEqual(negative.insufficientEvidenceDecisionCalls, outcome == "insufficientEvidence" ? 1 : 0)
        }
    }

    func testOwnerIdentityOracleV5FirstClipRejectionIsNotCandidateEvaluation() throws {
        let intervals = [StreamingOwnerIdentityOracle.Interval(startFrame: 0, endFrame: 128_000, identity: .nonowner)]
        let fixture = OwnerOracleFixture(intervals: intervals, expectedOwner: 0, requireCandidateEvaluation: false)
        let report = try fixture.evaluate(fixture.shortEvents("firstClipReference"))
        XCTAssertTrue(report.accepted)
        XCTAssertEqual(report.unconfirmedDecisionCalls, 1)
        XCTAssertEqual(report.decisions.first?.outcome, "firstClipReference")
        XCTAssertEqual(report.candidateEvaluationCalls, 0)
        XCTAssertEqual(report.insufficientEvidenceDecisionCalls, 0)
        let required = OwnerOracleFixture(intervals: intervals, expectedOwner: 0)
        XCTAssertThrowsError(try required.evaluate(required.shortEvents("firstClipReference"))) {
            XCTAssertEqual($0 as? StreamingOwnerIdentityOracle.Failure, .missingEvaluation)
        }
        for overrides in [["encodedProfiles": "1"], ["candidateProfiles": "1"], ["policy": "streamingV4"], ["final": "false"]] {
            XCTAssertThrowsError(try fixture.evaluate(fixture.shortEvents("firstClipReference", overrides: overrides)))
        }
        XCTAssertThrowsError(try fixture.evaluate(fixture.shortEvents("firstClipReference", slots: ["slot-4"])))
        XCTAssertThrowsError(try fixture.evaluate(fixture.shortEvents("encoderUnavailablePreserved")))
        XCTAssertThrowsError(try fixture.evaluate(fixture.shortEvents("winnerMargin")))
    }

    func testOwnerIdentityOracleV5ShortRejectsInvalidEvidenceAndKeepsV4Strict() throws {
        let fixture = OwnerOracleFixture(intervals: [.init(startFrame: 0, endFrame: 128_000, identity: .owner)], expectedOwner: 1)
        let slots = ["slot-4"]
        for overrides in [["policy": "streamingV4"], ["policy": "streamingV5"], ["final": "false"],
                          ["fullEvidenceProfiles": "1"], ["inconclusiveRefreshProfiles": "1"],
                          ["encodedProfiles": "0"], ["encodedProfiles": "2"], ["candidateProfiles": "0"],
                          ["candidateProfiles": "2"], ["decisionOutcome": "referenceDistance"]] {
            XCTAssertThrowsError(try fixture.evaluate(fixture.shortEvents("confirmed", slots: slots, overrides: overrides))) {
                XCTAssertEqual($0 as? StreamingOwnerIdentityOracle.Failure, .decision, "\(overrides)")
            }
        }
        XCTAssertThrowsError(try fixture.evaluate(fixture.shortEvents("confirmed")))
        XCTAssertThrowsError(try fixture.evaluate(fixture.shortEvents("confirmed", slots: ["slot-2"])))
        let events = fixture.shortEvents("confirmed", slots: slots)
        let rival = fixture.activity([(2, 0, 3_200)], accepted: 3_200, final: false)
        XCTAssertThrowsError(try fixture.evaluate([rival] + events))
        let earlier = [fixture.activity([(4, 0, 112_000)], accepted: 112_000, final: false),
            fixture.event("owner_verification", fields: fixture.fields(accepted: 112_000, final: false, outcome: "referenceDistance")),
            fixture.event("owner_observation", fields: fixture.fields(accepted: 112_000, final: false))]
        XCTAssertThrowsError(try fixture.evaluate(earlier + events))
        for activity in [fixture.activity([(4, 0, 128_000)], final: false), fixture.activity([(4, 0, 96_000)])] {
            XCTAssertThrowsError(try fixture.evaluate([activity, events[1], events[2]]))
        }
        XCTAssertThrowsError(try fixture.evaluate([events[0], events[1], events[1], events[2]]))
        XCTAssertThrowsError(try fixture.evaluate([events[0], events[1], fixture.event("owner_observation", fields: fixture.fields())]))
    }
}
#endif

/// The model substitute records only lengths. The production encoder still owns all clip rules.
private final nonisolated class GraphProbe: @unchecked Sendable {
    nonisolated enum Failure { case secondValidation, invalidEmbedding }
    private let lock = NSLock()
    private weak var graph: MeetingSpeakerVoiceEncoder.Prepared?
    private var history: [String] = []
    private let failure: Failure?
    private let matches: Bool
    var events: [String] { self.lock.withLock { self.history } }
    var isResident: Bool { self.lock.withLock { self.graph != nil } }

    init(failure: Failure? = nil, matches: Bool = true) {
        self.failure = failure
        self.matches = matches
    }

    func load() -> MeetingPreparedStreamingRuntime.OwnerEncoder {
        let graph = MeetingSpeakerVoiceEncoder.Prepared(validate: {
            try self.lock.withLock {
                if self.failure == .secondValidation, self.history.contains("validate") {
                    self.history.append("validate")
                    throw MeetingModelResidencyError.unsupportedProvider
                }
                self.history.append("validate")
            }
        }, extract: { clip in
            let angle: Float = self.lock.withLock {
                self.history.append(String(clip.count))
                return self.matches ? Float(self.history.count) * 0.01 : .pi
            }
            if self.failure == .invalidEmbedding { return [Float.nan] }
            return [cos(angle), sin(angle)] + [Float](repeating: 0, count: 254)
        })
        self.lock.withLock { self.history.append("load"); self.graph = graph }
        return graph.encoder
    }
}

private nonisolated struct SilentASR: MeetingParakeetASRSession {
    func transcribeWithTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        (.init(text: ""), [])
    }
}

private nonisolated struct OneVoice: MeetingIncrementalNemotronDiarizerSession {
    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        self.update(sourceStartSample + samples.count, final: false)
    }
    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        self.update(totalSamples, final: true)
    }
    private func update(_ frames: Int, final: Bool) -> MeetingIncrementalDiarizationUpdate {
        .init(
            activity: [.init(slotIndex: 0, start: 0, end: Double(frames) / 16_000)],
            acceptedThroughSample: frames,
            processedThroughSample: frames,
            retainedFromSample: 0,
            isFinal: final
        )
    }
    func discardActivity(beforeSample: Int) async throws {}
    func cleanupStreaming() async {}
    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] {
        XCTFail("A streaming session cannot replay audio")
        return []
    }
}
