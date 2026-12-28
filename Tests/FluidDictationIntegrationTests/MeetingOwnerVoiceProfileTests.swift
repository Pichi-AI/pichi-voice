@preconcurrency import AVFoundation
import Foundation
import XCTest
#if os(iOS)
@testable import PichiVoiceMobile
#else
@testable import FluidVoice_Debug
#endif

final class MeetingOwnerVoiceProfileTests: XCTestCase {
    private func vector(_ angle: Float) -> [Float] {
        [cos(angle), sin(angle)] + [Float](repeating: 0, count: 254)
    }
    private func snapshot(angle: Float = 0) -> MeetingOwnerVoiceProfileSnapshot {
        .init(metadata: .init(generation: UUID(), enrolledAt: Date()),
              encoderFingerprint: MeetingOwnerVoiceProfileStore.encoderFingerprint,
              embeddings: [self.vector(angle), self.vector(angle)])
    }
    private func profile(track: UUID, epoch: Int = 0, slot: Int, angle: Float = 0) -> MeetingSpeakerVoiceProfile {
        .init(token: .init(analysisEpochID: .init(trackID: track, ordinal: epoch), label: "slot-\(slot)"),
              embeddings: [self.vector(angle), self.vector(angle)])
    }
    private func privateStore() throws -> MeetingOwnerVoiceProfileStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-owner-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return .init(fileURL: root.appendingPathComponent("profile.json"))
    }
    func testConfidentOwnerIsSeparatedFromAnotherVoiceWithoutChangingParticipantClustering() {
        let track = UUID()
        let owner = self.profile(track: track, slot: 0)
        let other = self.profile(track: track, slot: 1, angle: .pi / 2)
        XCTAssertEqual(MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.snapshot(), profiles: [owner, other]), [owner.token])
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: nil, profiles: [owner, other]).isEmpty)
    }
    func testAmbiguousOwnerAndSelfInconsistentOrInvalidReferencesStayUnknown() {
        let track = UUID()
        let first = self.profile(track: track, slot: 0)
        let same = self.profile(track: track, slot: 1, angle: 0.1)
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.snapshot(), profiles: [first, same]).isEmpty)
        let inconsistent = MeetingSpeakerVoiceProfile(token: first.token, embeddings: [self.vector(0), self.vector(.pi / 2)])
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.snapshot(), profiles: [inconsistent]).isEmpty)
        for embeddings in [[[Float](repeating: 0, count: 256), [Float](repeating: 0, count: 256)], [[1, 0], [1, 0]], [[Float.nan] + [Float](repeating: 0, count: 255), self.vector(0)]] {
            let malformed = MeetingOwnerVoiceProfileSnapshot(metadata: self.snapshot().metadata,
                encoderFingerprint: MeetingOwnerVoiceProfileStore.encoderFingerprint, embeddings: embeddings)
            XCTAssertFalse(MeetingOwnerVoiceProfileStore.isValid(malformed))
            XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: malformed, profiles: [first]).isEmpty)
        }
        let incompatible = MeetingOwnerVoiceProfileSnapshot(metadata: self.snapshot().metadata,
            encoderFingerprint: "different-model", embeddings: [self.vector(0), self.vector(0)])
        XCTAssertFalse(MeetingOwnerVoiceProfileStore.isValid(incompatible))
    }
    func testLinkedEpochsAreOneOwnerButDistinctSimultaneousSlotsCannotBothBecomeOwner() {
        let track = UUID()
        let first = self.profile(track: track, slot: 0)
        let later = self.profile(track: track, epoch: 1, slot: 2)
        let link = MeetingSpeakerIdentityLink(token: later.token, canonicalToken: first.token)
        XCTAssertEqual(MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.snapshot(), profiles: [first, later], identityLinks: [link]), [first.token, later.token])
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.snapshot(), profiles: [first, later]).isEmpty)
    }
    @MainActor
    func testLegacyAnonymousStreamingCheckpointKeepsItsRecipeAndNoOwnerAfterEnrollment() throws {
        let store = try self.privateStore()
        let directory = store.fileURL.deletingLastPathComponent()
        let capture = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic legacy stream", languageCode: "ru",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic microphone"),
            audioStorageMode: .retainedFiles, speakerLabelsEnabled: true,
            speakerProcessingMode: .streaming, piiRedactionEnabled: false)
        let session = MeetingSession(configuration: capture,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let old = MeetingFinalProcessingConfiguration(asrModel: PichiMeetingProviderFactory.gigaamModelID,
            asrArtifactFingerprint: "synthetic-asr", languageCode: "ru",
            diarizationFingerprint: MeetingNemotronModelProfile.experimentalFast128FP16CPU.implementationFingerprint,
            speakerProcessingMode: .streaming)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let originalIdentity = old.identityFingerprint
        let originalRecipe = try encoder.encode(old)
        let pin = MeetingRetainedProcessingCheckpoint.Pin(schema: 1, sessionID: session.id,
            backendID: .gigaam, backendVersion: "1", configuration: old,
            piiRedactionEnabled: false, privacyFingerprint: nil)
        let checkpoint = MeetingRetainedProcessingCheckpoint(sessionDirectory: directory)
        try checkpoint.write(.init(pin: pin, inputFingerprint: "synthetic-input", ownerVoiceIdentity: nil,
            runtimeFingerprint: "synthetic-runtime", payload: Data("synthetic-resume-state".utf8)), session: session)
        let saved = try XCTUnwrap(checkpoint.read(session: session))
        let locator = try PichiMeetingProviderFactory.modelLocator(for: saved.pin.configuration)
        XCTAssertFalse(locator.supportsOwnerVoiceVerification)
        let enrolled = self.snapshot()
        let runtime = MeetingParakeetNemotronRuntime(asrServiceProvider: {
            XCTFail("Checkpoint compatibility must not prepare native ASR")
            return ASRService()
        }, modelLocator: locator, ownerVoiceProfileSnapshot: enrolled)
        XCTAssertNil(runtime.ownerVoiceProfileSnapshot, "Current enrollment must not change an anonymous resumed attempt")
        XCTAssertNil(saved.ownerVoiceIdentity)
        XCTAssertEqual(saved.pin.configuration.identityFingerprint, originalIdentity)
        XCTAssertEqual(try encoder.encode(saved.pin.configuration), originalRecipe)
        XCTAssertEqual(saved.payload, Data("synthetic-resume-state".utf8))
        let current = MeetingFinalProcessingConfiguration(asrModel: old.asrModel,
            asrArtifactFingerprint: old.asrArtifactFingerprint, languageCode: old.languageCode,
            diarizationFingerprint: MeetingNemotronModelProfile.experimentalFast128FP16CPU.streamingImplementationFingerprint,
            speakerProcessingMode: .streaming)
        let currentRuntime = MeetingParakeetNemotronRuntime(asrServiceProvider: {
            XCTFail("Capability selection must not prepare native ASR")
            return ASRService()
        }, modelLocator: try PichiMeetingProviderFactory.modelLocator(for: current), ownerVoiceProfileSnapshot: enrolled)
        XCTAssertEqual(currentRuntime.ownerVoiceProfileSnapshot, enrolled)
        XCTAssertNotEqual(current.identityFingerprint, originalIdentity)
    }

    func testStreamingOwnerV2PolicyIsSeparateFromLegacyClusteringAndRejectsAmbiguity() {
        let track = UUID()
        let reference = self.snapshot()
        let crossRecording = self.profile(track: track, slot: 0, angle: 1)
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: reference, profiles: [crossRecording]).isEmpty)
        XCTAssertEqual(MeetingOwnerVoiceVerifier.confirmedTokens(owner: reference, profiles: [crossRecording], policy: .streamingV2), [crossRecording.token])
        XCTAssertEqual(MeetingSpeakerVoiceMatcher.maximumDistance, 0.25)
        XCTAssertEqual(MeetingOwnerVoiceVerifier.Policy.legacy.maximumReferenceDistance, 0.25)
        XCTAssertEqual(MeetingOwnerVoiceVerifier.Policy.legacy.maximumQuerySelfDistance, 0.25)
        XCTAssertEqual(MeetingOwnerVoiceVerifier.Policy.streamingV2.maximumReferenceDistance, 0.65)
        XCTAssertEqual(MeetingOwnerVoiceVerifier.Policy.streamingV2.maximumQuerySelfDistance, 0.45)
        let competitor = self.profile(track: track, slot: 1, angle: 1.05)
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: reference, profiles: [crossRecording, competitor], policy: .streamingV2).isEmpty)
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: reference, profiles: [crossRecording, crossRecording], policy: .streamingV2).isEmpty)
        let reused = MeetingSpeakerVoiceProfile(token: crossRecording.token, embeddings: [self.vector(0), self.vector(.pi / 2)])
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: reference, profiles: [reused], policy: .streamingV2).isEmpty)
    }

    @MainActor
    func testNewV5RecipePreservesEarlierAttemptsAcrossMeetingModels() throws {
        let profile = MeetingNemotronModelProfile.experimentalFast128FP16CPU
        let candidate = profile.ownerV5StreamingFingerprint
        XCTAssertEqual(profile.streamingImplementationFingerprint, candidate)
        for saved in [profile.implementationFingerprint, profile.legacyOwnerStreamingImplementationFingerprint,
                      profile.ownerV2StreamingImplementationFingerprint, profile.ownerV3StreamingImplementationFingerprint,
                      profile.ownerCadenceStreamingImplementationFingerprint, profile.ownerV4StreamingImplementationFingerprint,
                      profile.ownerV4CadenceStreamingImplementationFingerprint, profile.ownerContinuityFingerprint] {
            XCTAssertTrue(profile.acceptsStreamingImplementationFingerprint(saved))
            XCTAssertFalse(profile.allowsShortOwnerAtEOF(implementationFingerprint: saved))
        }
        XCTAssertTrue(profile.requiresFullStreamingOwnerEvidence(implementationFingerprint: candidate))
        XCTAssertTrue(profile.preservesStreamingOwnerCadenceAtEOF(implementationFingerprint: candidate))
        XCTAssertTrue(profile.preservesStreamingOwnerEvidenceOnInconclusiveRefresh(implementationFingerprint: candidate))
        XCTAssertTrue(profile.allowsShortOwnerAtEOF(implementationFingerprint: candidate))
        for model in [SettingsStore.SpeechModel.gigaam, .whisperTiny, .parakeetTDT, .parakeetTDTv2, .fluidParakeetPro] {
            func config(_ fingerprint: String) -> MeetingFinalProcessingConfiguration {
                .init(asrModel: model.rawValue, asrArtifactFingerprint: "synthetic", languageCode: model == .gigaam ? "ru" : "en",
                      diarizationFingerprint: fingerprint, speakerProcessingMode: .streaming)
            }
            let frozen = config(candidate)
            XCTAssertNotEqual(frozen.identityFingerprint, config(profile.ownerContinuityFingerprint).identityFingerprint)
            XCTAssertTrue(try PichiMeetingProviderFactory.modelLocator(for: frozen).supportsOwnerVoiceVerification)
            XCTAssertThrowsError(try PichiMeetingProviderFactory.modelLocator(for: config(candidate + ";changed")))
        }
    }

    func testV5ShortPairNeedsDistinctEvidenceStrictDistancesAndNoRival() throws {
        let track = UUID(), reference = self.snapshot()
        let token = self.profile(track: track, slot: 0).token
        let a = (0..<48_000).map { Float(sin(Double($0) * 0.031)) * 0.1 }
        let b = (0..<48_000).map { Float(sin(Double($0) * 0.041)) * 0.1 }
        let full = MeetingOwnerVoiceVerifier.Policy.streamingV4
        let input = MeetingSpeakerVoiceSamples(token: token, clips: [a, b])
        let short = full.forSingleVoiceAtEOF([input])
        XCTAssertEqual(short, .streamingV5Short)
        XCTAssertEqual(short.diagnosticName, "streamingV5Short")
        XCTAssertEqual(short.maximumReferenceDistance, full.maximumReferenceDistance)
        XCTAssertLessThan(short.maximumQuerySelfDistance, full.maximumQuerySelfDistance)
        XCTAssertEqual(full.forSingleVoiceAtEOF([input, input]), full)
        for clips in [[a], [a, a], [a, Array(b.dropLast())], [Array(a.dropLast()), Array(b.dropLast())]] {
            XCTAssertEqual(full.forSingleVoiceAtEOF([.init(token: token, clips: clips)]), full)
        }
        func result(_ first: Float, _ second: Float, frames: [Int] = [48_000, 48_000],
                    others: [MeetingSpeakerVoiceProfile] = []) -> Set<MeetingBackendSpeakerToken> {
            let query = MeetingSpeakerVoiceProfile(token: token, embeddings: [self.vector(first), self.vector(second)])
            return MeetingOwnerVoiceVerifier.confirmedTokens(owner: reference, profiles: [query] + others,
                policy: short, clipFramesByToken: [token: frames])
        }
        XCTAssertEqual(result(0.1, 0.2), [token])
        XCTAssertEqual(result(0.1, 0.2, frames: [79_999, 79_999]), [token])
        XCTAssertTrue(result(0.9, 1.1, frames: [71_999, 71_999]).isEmpty)
        XCTAssertEqual(result(0.9, 1.1, frames: [72_000, 72_000]), [token])
        XCTAssertTrue(result(1.15, 1.17, frames: [72_000, 72_000]).isEmpty, "Neither clip has the required margin")
        XCTAssertTrue(result(0.9, 1.3, frames: [72_000, 72_000]).isEmpty, "A good anchor cannot excuse a failed second clip")
        XCTAssertTrue(result(-0.5, 0.4, frames: [72_000, 72_000]).isEmpty, "The two clips must agree")
        for proof in [[], [48_000], [47_999, 47_999], [48_000, 48_001], [80_000, 80_000]] {
            XCTAssertTrue(result(0.1, 0.2, frames: proof).isEmpty)
        }
        XCTAssertTrue(result(0.1, 0.1).isEmpty)
        XCTAssertTrue(result(0.3, 0.8).isEmpty, "The worse reference match exceeds 0.25 although V4 would allow it")
        XCTAssertTrue(result(-0.45, 0.45).isEmpty, "Each fits enrollment, but the pair disagrees")
        XCTAssertTrue(result(1.45, 1.5).isEmpty)
        XCTAssertTrue(result(0.1, .pi / 2).isEmpty)
        XCTAssertTrue(result(0.1, .nan).isEmpty)
        XCTAssertTrue(result(0.1, 0.2, others: [self.profile(track: track, slot: 1)]).isEmpty)
        XCTAssertTrue(result(0.1, 0.2, others: [.init(token: self.profile(track: track, slot: 1).token,
            embeddings: [[.nan], [.nan]])]).isEmpty)
    }

    func testEmptyOrAnonymousRequestsNeverOpenAnUnavailableOwnerEncoder() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sample = MeetingSpeakerVoiceSamples(
            token: self.profile(track: UUID(), slot: 0).token,
            clips: [[Float]](repeating: [Float](repeating: 0.1, count: 48_000), count: 2)
        )
        let empty = try MeetingSpeakerVoiceEncoder.encode(samples: [], directory: missing, validateDefaultRoot: false)
        XCTAssertTrue(empty.isEmpty)
        let anonymous = MeetingParakeetNemotronRuntime(
            asrServiceProvider: { fatalError("Voice verification never prepares ASR") },
            modelLocator: MeetingNemotronModelLocator().withoutOwnerVoiceVerification(),
            voiceModelDirectory: missing,
            ownerVoiceProfileSnapshot: self.snapshot()
        )
        let results = try await anonymous.speakerVoiceProfiles(samples: [sample])
        XCTAssertTrue(results.isEmpty)
        XCTAssertNil(anonymous.ownerVoiceProfileSnapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testShortOwnerCanOnlyBeExcludedByAPartialMeasurement() throws {
        let token = self.profile(track: UUID(), slot: 0).token
        let reference = self.snapshot()
        for count in [48_000, 58_000, 67_520, 71_999, 72_000, 79_999] {
            let pair = MeetingSpeakerVoiceSamples(token: token, clips: [
                [Float](repeating: 0.1, count: count), [Float](repeating: 0.2, count: count)
            ])
            let policy = MeetingOwnerVoiceVerifier.Policy.streamingV4.forSingleVoiceAtEOF([pair])
            let bound = try XCTUnwrap(MeetingOwnerVoiceVerifier.SingleVoiceBound(policy: policy, samples: [pair], owner: reference))
            XCTAssertEqual(bound.referenceLimit, count < 72_000 ? 0.25 : 0.65)
            let angles: [Float] = [0, 0.2, 0.7, 0.8, 0.9, 1.1, 1.2, 1.25, 1.3, .pi / 2]
            for (offset, first) in angles.enumerated() {
                let second = angles[(offset + 1) % angles.count]
                let vectors = [self.vector(first), self.vector(second)]
                let full = MeetingSpeakerVoiceProfile(token: token, embeddings: vectors)
                var report: MeetingOwnerVoiceVerifier.Diagnostics?
                func confirmed(_ profiles: [MeetingSpeakerVoiceProfile]) -> Bool {
                    MeetingOwnerVoiceVerifier.confirmedTokens(
                        owner: reference,
                        profiles: profiles,
                        policy: policy,
                        clipFramesByToken: [token: [count, count]],
                        diagnostics: { report = $0 }
                    ) == [token]
                }
                let expected = confirmed([full])
                var calls = 0
                let result = try MeetingSpeakerVoiceEncoder.encodeClips([pair], bound: bound) { clip in
                    defer { calls += 1 }
                    XCTAssertEqual(clip, pair.clips[calls])
                    return vectors[calls]
                }
                switch result {
                case .excludedByFirstClip:
                    XCTAssertEqual(calls, 1)
                    XCTAssertFalse(expected)
                case let .measured(profiles):
                    XCTAssertEqual(calls, 2)
                    XCTAssertEqual(profiles, [full])
                    XCTAssertEqual(confirmed(profiles), expected)
                }
                XCTAssertEqual(calls, (1 - cos(first)) > bound.referenceLimit ? 1 : 2)
                if report?.evidencePolicy != nil {
                    let limit = count < 72_000 ? "0.2500" : "0.6500"
                    XCTAssertTrue(try XCTUnwrap(report).diagnosticFields.contains("evidenceReferenceLimit=" + limit))
                }
            }
        }
    }

    func testShortOwnerBoundIsUnavailableToOtherRecipesAndInvalidProofs() throws {
        let token = self.profile(track: UUID(), slot: 0).token
        let reference = self.snapshot()
        let a = [Float](repeating: 0.1, count: 58_000)
        let pair = MeetingSpeakerVoiceSamples(token: token, clips: [a, a.map { -$0 }])
        typealias Bound = MeetingOwnerVoiceVerifier.SingleVoiceBound
        for policy in [MeetingOwnerVoiceVerifier.Policy.legacy, .streamingV2, .streamingV4] {
            XCTAssertNil(Bound(policy: policy, samples: [pair], owner: reference))
        }
        XCTAssertNil(Bound(policy: .streamingV5Short, samples: [pair], owner: nil))
        XCTAssertNil(Bound(policy: .streamingV5Short, samples: [pair, pair], owner: reference))
        for clips in [[a], [a, Array(a.dropLast())], [Array(a.prefix(47_999)), Array(a.suffix(47_999))]] {
            XCTAssertNil(Bound(policy: .streamingV5Short, samples: [.init(token: token, clips: clips)], owner: reference))
        }
        var calls = 0
        let result = try MeetingSpeakerVoiceEncoder.encodeClips([pair, pair], bound: nil) { _ in
            calls += 1
            return self.vector(.pi / 2)
        }
        guard case let .measured(profiles) = result else { return XCTFail("A rival must always participate in ranking") }
        XCTAssertEqual(profiles.count, 2)
        XCTAssertEqual(calls, 4)
        let bound = try XCTUnwrap(Bound(policy: .streamingV5Short, samples: [pair], owner: reference))
        let other = MeetingSpeakerVoiceSamples(token: self.profile(track: UUID(), slot: 1).token, clips: pair.clips)
        XCTAssertFalse(bound.excludes(self.vector(1.5), for: other))
        let longer = MeetingSpeakerVoiceSamples(token: token, clips: [[Float]](repeating: a + a, count: 2))
        XCTAssertFalse(bound.excludes(self.vector(1.5), for: longer))
        let partial = try MeetingSpeakerVoiceEncoder.encodeClips([pair], bound: bound) { _ in
            calls += 1
            return calls == 5 ? [] : self.vector(.pi / 2)
        }
        guard case let .measured(values) = partial else { return XCTFail("Missing data is not a reference rejection") }
        XCTAssertTrue(values.isEmpty)
        XCTAssertEqual(calls, 6)
    }

    func testShortOwnerUsesBothReferencesAndKeepsEquality() throws {
        let token = self.profile(track: UUID(), slot: 0).token
        let a = [Float](repeating: 0.1, count: 64_000)
        let pair = MeetingSpeakerVoiceSamples(token: token, clips: [a, a.map { -$0 }])
        let enrolled = self.snapshot()
        let anchor = self.vector(0)
        // A vector (3, 1, 1, 1, 1, 1, 1, 1) has norm 4. Its cosine distance
        // from the first axis is exactly 1/4 even in single precision.
        let edge = [Float(3)] + [Float](repeating: 1, count: 7) + [Float](repeating: 0, count: 248)
        XCTAssertEqual(MeetingSpeakerEmbeddingIndex.cosineDistance(anchor, edge), 0.25)
        let reference = MeetingOwnerVoiceProfileSnapshot(
            metadata: enrolled.metadata,
            encoderFingerprint: enrolled.encoderFingerprint,
            embeddings: [anchor, edge]
        )
        let bound = try XCTUnwrap(MeetingOwnerVoiceVerifier.SingleVoiceBound(policy: .streamingV5Short, samples: [pair], owner: reference))
        XCTAssertFalse(bound.excludes(anchor, for: pair))
        XCTAssertFalse(bound.excludes(edge, for: pair))
        let nearFirstOnly = self.vector(-0.4)
        XCTAssertLessThan(try XCTUnwrap(MeetingSpeakerEmbeddingIndex.cosineDistance(anchor, nearFirstOnly)), 0.25)
        XCTAssertGreaterThan(try XCTUnwrap(MeetingSpeakerEmbeddingIndex.cosineDistance(edge, nearFirstOnly)), 0.25)
        XCTAssertTrue(bound.excludes(nearFirstOnly, for: pair))
        var calls = 0
        let result = try MeetingSpeakerVoiceEncoder.encodeClips([pair], bound: bound) { _ in
            calls += 1
            return calls == 1 ? anchor : edge
        }
        guard case let .measured(profiles) = result else { return XCTFail("The reference limit is inclusive") }
        XCTAssertEqual(calls, 2)
        let confirmed = MeetingOwnerVoiceVerifier.confirmedTokens(
            owner: reference,
            profiles: profiles,
            policy: .streamingV5Short,
            clipFramesByToken: [token: [a.count, a.count]]
        )
        XCTAssertEqual(confirmed, [token])
    }

    func testV5SingleVoiceWaitsForEOFAndPreservesFirstFullPair() throws {
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        let audio = (0..<180_800).map { Float(sin(Double($0) * 0.031)) * 0.1 }
        for v5 in [false, true] {
            var collector = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true,
                                                             allowShortOwnerAtEOF: v5)
            collector.append(audio, sourceStartSample: 0)
            collector.collect(activity: [.init(slotIndex: 0, start: 0, end: 10.24)], processedThroughSample: 163_840)
            let live = collector.liveExcerpts(preserveCadenceAtEOF: true)
            XCTAssertEqual(live.first?.clips.map(\.count), v5 ? nil : [76_000, 76_000])
            collector.collect(activity: [.init(slotIndex: 0, start: 0, end: 11.30)], processedThroughSample: audio.count, final: true)
            let final = collector.liveExcerpts(final: true, preserveCadenceAtEOF: true)
            XCTAssertEqual(final.first?.clips.map(\.count), v5 ? [80_000, 80_000] : nil)
            XCTAssertTrue(collector.liveExcerpts(final: true, preserveCadenceAtEOF: true).isEmpty)
        }
    }

    func testV5QualityAdmissionAndLateMaturityWithBriefCompetitor() throws {
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        let pcm = (0..<184_000).map { Float(sin(Double($0) * 0.031)) * 0.1 }
        func collect(_ samples: [Float]) -> [MeetingSpeakerVoiceSamples] {
            var collector = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true,
                                                             allowShortOwnerAtEOF: true)
            collector.append(samples, sourceStartSample: 0)
            collector.collect(activity: [.init(slotIndex: 0, start: 0, end: Double(samples.count) / 16_000)],
                              processedThroughSample: samples.count, final: true)
            return collector.liveExcerpts(final: true, preserveCadenceAtEOF: true)
        }
        XCTAssertTrue(collect(Array(pcm.prefix(101_119))).isEmpty)
        XCTAssertTrue(collect(Array(repeating: 0, count: 128_000)).isEmpty)
        XCTAssertTrue(collect(Array(repeating: 1, count: 128_000)).isEmpty)
        let pair = try XCTUnwrap(collect(Array(pcm.prefix(101_120))).first)
        XCTAssertEqual(pair.clips, [Array(pcm[2_560..<50_560]), Array(pcm[50_560..<98_560])])

        var collector = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true,
                                                         allowShortOwnerAtEOF: true)
        collector.append(pcm, sourceStartSample: 0)
        collector.collect(activity: [.init(slotIndex: 0, start: 0, end: 10.8), .init(slotIndex: 1, start: 0.4, end: 0.8)],
                          processedThroughSample: 172_800)
        XCTAssertFalse(collector.isSingleVoiceCandidate)
        XCTAssertEqual(collector.liveExcerpts(preserveCadenceAtEOF: true).first?.clips.map(\.count), [76_000, 76_000])
        collector.collect(activity: [.init(slotIndex: 0, start: 9, end: 11.5)], processedThroughSample: pcm.count, final: true)
        XCTAssertFalse(collector.isSingleVoiceCandidate, "An earlier rival survives activity eviction")
        XCTAssertEqual(collector.liveExcerpts(final: true, preserveCadenceAtEOF: true).first?.clips.map(\.count), [80_000, 80_000])
    }

    func testV5RetainedSingleVoiceUsesTheSameFinalClipsAndProof() async throws {
        let epoch = MeetingAnalysisEpochID(trackID: UUID(), ordinal: 0)
        let source = ShortOwnerReplay()
        let segments = [MeetingNemotronSpeakerSegment(slotIndex: 0, start: 0, end: 8)]
        let retained = try await MeetingSpeakerVoiceSamples.collectFirstAndLatest(epoch: epoch, source: source,
            segments: segments, requireSuccessfulRead: true)
        var live = MeetingStreamingOwnerVoiceSamples(epoch: epoch, useAdaptiveOwnerEvidence: true, allowShortOwnerAtEOF: true)
        live.append(try await source.readSamples(in: 0..<source.totalSampleCount), sourceStartSample: 0)
        live.collect(activity: segments, processedThroughSample: source.totalSampleCount, final: true)
        let final = live.liveExcerpts(final: true, preserveCadenceAtEOF: true)
        XCTAssertEqual(retained.map(\.clips), final.map(\.clips))
        let token = try XCTUnwrap(retained.first?.token)
        let profiles = [MeetingSpeakerVoiceProfile(token: token, embeddings: [self.vector(0.1), self.vector(0.2)])]
        XCTAssertTrue(MeetingOwnerVoiceVerifier.hasCompleteEncoderResults(samples: retained, profiles: profiles))
        let frames = MeetingOwnerVoiceVerifier.clipFramesByToken(samples: retained, profiles: profiles)
        XCTAssertEqual(frames[token], [61_440, 61_440])
        let policy = MeetingOwnerVoiceVerifier.Policy.streamingV4
        XCTAssertTrue(MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.snapshot(), profiles: profiles,
            policy: policy, clipFramesByToken: frames).isEmpty)
        XCTAssertEqual(MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.snapshot(), profiles: profiles,
            policy: policy.forSingleVoiceAtEOF(retained), clipFramesByToken: frames), [token])
    }

    func testLocalStoreRoundTripPersistsOnlyBoundedEmbeddingsAndDeletionKeepsFrozenSnapshot() throws {
        let store = try self.privateStore()
        XCTAssertNil(try store.load())
        let reference = self.snapshot()
        try store.save(reference)
        let frozen = try XCTUnwrap(store.load())
        XCTAssertEqual(frozen, reference)
        let data = try Data(contentsOf: store.fileURL)
        XCTAssertLessThan(data.count, MeetingOwnerVoiceProfileStore.maximumBytes)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["schema", "generation", "enrolledAt", "encoderFingerprint", "embeddings"])
        let files = try FileManager.default.contentsOfDirectory(atPath: store.fileURL.deletingLastPathComponent().path)
        XCTAssertEqual(files, ["profile.json"])
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        try store.delete()
        XCTAssertNil(try store.load())
        XCTAssertEqual(frozen, reference)
    }
    func testStoreRejectsOversizedOrSymbolicFileWithoutFollowingIt() throws {
        let store = try self.privateStore()
        try Data(repeating: 0, count: MeetingOwnerVoiceProfileStore.maximumBytes + 1).write(to: store.fileURL)
        XCTAssertThrowsError(try store.load())
        try FileManager.default.removeItem(at: store.fileURL)
        let outside = store.fileURL.deletingLastPathComponent().appendingPathComponent("outside")
        try Data("private".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: store.fileURL, withDestinationURL: outside)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(self.snapshot()))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "private")
    }
    @MainActor
    func testExplicitSaveAndDeleteInvalidateAnAlreadyPreparedCandidate() async throws {
        let store = try self.privateStore()
        let vector = self.vector(0)
        let service = MeetingOwnerVoiceProfileService(store: store, prepareResources: {}, encode: { requests in
            requests.map { .init(token: $0.token, embeddings: [vector, vector]) }
        })
        let audio = (0..<160_000).map { index in Float(sin(Double(index) * 0.1)) * 0.08 }
        let draft = try await service.prepare(samples: audio)
        XCTAssertNil(try store.load(), "Preparing an enrollment must never save it implicitly.")
        let metadata = try await service.save(draft)
        XCTAssertEqual(try store.load()?.metadata, metadata)
        do { _ = try await service.save(draft); XCTFail("A candidate can only be saved once.") }
        catch { XCTAssertTrue(error is MeetingOwnerVoiceProfileError) }
        let replacement = try await service.prepare(samples: audio)
        try await service.delete()
        do { _ = try await service.save(replacement); XCTFail("Delete must invalidate pending enrollment.") }
        catch { XCTAssertTrue(error is MeetingOwnerVoiceProfileError) }
        XCTAssertNil(try store.load())
        do { _ = try await service.prepare(samples: [Float](repeating: 0, count: 160_000)); XCTFail("Silence is not enrollment.") }
        catch { XCTAssertTrue(error is MeetingOwnerVoiceProfileError) }
    }
}

private nonisolated struct ShortOwnerReplay: MeetingPCMReplaySource {
    let totalSampleCount = 128_000
    func readSamples(in range: Range<Int>) async throws -> [Float] {
        range.map { Float(sin(Double($0) * 0.031)) * 0.1 }
    }
}

private nonisolated final class OwnerVoiceEncodingLatch: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    let lock = NSLock()
    private var returned = false
    func didReturn() { self.lock.withLock { self.returned = true } }
    var hasReturned: Bool { self.lock.withLock { self.returned } }
}

extension MeetingOwnerVoiceProfileTests {
    func testRealWeSpeakerEnrollmentMatchesOnlyTheEnrolledSyntheticVoice() async throws {
        let assets = try MobileInferenceTestAssets.resolve()
        let package = assets.appendingPathComponent("models/speaker-resources/voice/\(MeetingSpeakerVoiceModelArtifacts.packageName)", isDirectory: true)
        let read: (String) throws -> [Float] = { name in
            let file = try AVAudioFile(forReading: assets.appendingPathComponent("audio/\(name).wav"))
            XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
            XCTAssertEqual(file.processingFormat.channelCount, 1)
            XCTAssertTrue((102_400...320_000).contains(file.length))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                       frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            return Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData?[0]), count: Int(buffer.frameLength)))
        }
        // Explicitly staged Apple TTS. Enrollment and later speech have different
        // text, so the positive comparison does not reuse identical PCM excerpts.
        let enrollment = try read("owner-enrollment")
        let first = try read("owner-observation")
        let second = try read("other-observation")
        let store = try self.privateStore()
        let service = MeetingOwnerVoiceProfileService(store: store,
            prepareResources: { try MeetingSpeakerVoiceModelArtifacts.validate(at: package) },
            encode: { try MeetingSpeakerVoiceEncoder.encode(samples: $0, directory: package, validateDefaultRoot: false) })
        let draft = try await service.prepare(samples: enrollment)
        XCTAssertNil(try store.load(), "Checking must not enroll a voice without Save.")
        _ = try await service.save(draft)
        let saved = try XCTUnwrap(store.load())
        XCTAssertEqual(saved.embeddings.map(\.count), [256, 256])
        let track = UUID()
        let ownSamples = MeetingSpeakerVoiceSamples.collect(epoch: .init(trackID: track, ordinal: 0),
            samples: first, segments: [.init(slotIndex: 0, start: 0, end: Double(first.count) / 16_000)])
        let otherSamples = MeetingSpeakerVoiceSamples.collect(epoch: .init(trackID: track, ordinal: 0),
            samples: second, segments: [.init(slotIndex: 1, start: 0, end: Double(second.count) / 16_000)])
        XCTAssertEqual(ownSamples.count, 1)
        XCTAssertEqual(otherSamples.count, 1)
        let profiles = try await TranscriptionExecutor().runBlocking {
            try MeetingSpeakerVoiceEncoder.encode(samples: ownSamples + otherSamples,
                directory: package, validateDefaultRoot: false)
        }
        XCTAssertEqual(profiles.count, 2)
        let matched = MeetingOwnerVoiceVerifier.confirmedTokens(owner: saved, profiles: profiles)
        XCTAssertEqual(matched, Set(ownSamples.map(\.token)), "A different real encoded voice must remain an ordinary participant.")
        try await service.delete()
        XCTAssertNil(try store.load())
        XCTAssertEqual(MeetingOwnerVoiceVerifier.confirmedTokens(owner: saved, profiles: profiles), matched,
                       "A running attempt keeps its immutable profile even if settings delete it.")
    }

    @MainActor
    func testCancelledEnrollmentWaitsForTheActualEncoderAndDoesNotSave() async throws {
        let store = try self.privateStore()
        let began = self.expectation(description: "actual native encoder entered")
        let latch = OwnerVoiceEncodingLatch()
        let vector = self.vector(0)
        let service = MeetingOwnerVoiceProfileService(store: store, prepareResources: {}, encode: { requests in
            began.fulfill()
            _ = latch.release.wait(timeout: .now() + 5)
            return requests.map { .init(token: $0.token, embeddings: [vector, vector]) }
        })
        let audio = (0..<160_000).map { Float(sin(Double($0) * 0.1)) * 0.08 }
        let operation = Task {
            defer { latch.didReturn() }
            return try await service.prepare(samples: audio)
        }
        await self.fulfillment(of: [began], timeout: 3)
        operation.cancel()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(latch.hasReturned, "Cancellation must join synchronous model work before releasing the microphone lease.")
        latch.release.signal()
        do { _ = try await operation.value; XCTFail("Cancelled enrollment cannot produce a candidate.") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(latch.hasReturned)
        XCTAssertNil(try store.load())
    }
}
