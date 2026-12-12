import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The native master microphone tap when single packets are lost: an unproven stamp, a backwards
/// acquisition, a non-finite block or a full handoff costs only the packet, and only a sustained
/// loss stops the microphone. Moved from MeetingMicrophoneCaptureTests.swift, a parent file; the
/// helpers below are local copies of its private ones, trimmed to the members these tests use.
final class MeetingNativeMasterTapLossTests: XCTestCase {
    func testNativeMasterTapDropsAnUnprovenStampAndPublishesLaterPCMAfterAGap() async throws {
        let failure = MasterClockFailureCounter(), loss = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onFailure: failure.record, onTimingLoss: loss.record)
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        fixture.tap.handle(buffer: raw, time: AVAudioTime(sampleTime: 0, atRate: 48_000))
        for index in 0..<5 {
            fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(1_000 + Double(index) * 0.1),
                sampleTime: Int64(index) * 4_800, atRate: 48_000))
        }
        await fixture.tap.drainClockHandoff()
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
        XCTAssertEqual(failure.count, 0, "One unproven stamp must not stop the microphone")
        XCTAssertEqual(loss.count, 1, "The lost packet is reported once")
        XCTAssertEqual(fixture.sink.frames, 24_000, "Later valid PCM keeps its measured time")
        XCTAssertEqual(fixture.sink.discontinuities, 1)
        XCTAssertEqual(fixture.stats.snapshot().conversionFailures, 1)
    }

    func testNativeMasterTapBackwardsAcquisitionRetiresPendingPCMAndContinuesInANewEpoch() async throws {
        let failure = MasterClockFailureCounter(), loss = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onFailure: failure.record, onTimingLoss: loss.record)
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(1_000.1), sampleTime: 0, atRate: 48_000))
        await fixture.tap.drainClockHandoff()
        fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(1_000), sampleTime: 4_800, atRate: 48_000))
        await fixture.tap.drainClockHandoff()
        fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(1_000.2), sampleTime: 9_600, atRate: 48_000))
        await fixture.tap.drainClockHandoff()
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
        XCTAssertEqual(failure.count, 0)
        XCTAssertEqual(loss.count, 1)
        XCTAssertEqual(fixture.sink.frames, 4_800, "Unproved pending acquisition is not rescued; the next valid packet is published")
        XCTAssertEqual(fixture.sink.firstHost, 1_000.2, accuracy: 1e-9)
        XCTAssertEqual(fixture.stats.snapshot().conversionFailures, 1)
    }

    func testNativeMasterTapSurvivesAFullHandoffAndResumesInANewEpoch() async throws {
        let failure = MasterClockFailureCounter(), loss = MasterClockFailureCounter()
        let hold = MasterSinkHold()
        let fixture = try self.masterTapFixture(onFailure: failure.record, onTimingLoss: loss.record,
                                                beforeSample: hold.enter)
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        var index = 0
        func offerNext() {
            fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(1_000 + Double(index) * 0.1),
                sampleTime: Int64(index) * 4_800, atRate: 48_000))
            index += 1
        }
        offerNext(); offerNext()
        XCTAssertTrue(hold.waitUntilHeld(), "The first emitted packet holds the bounded handoff queue")
        for _ in 0..<12 { offerNext() }
        hold.release()
        await fixture.tap.drainClockHandoff()
        for _ in 0..<3 {
            offerNext()
            await fixture.tap.drainClockHandoff()
        }
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
        let dropped = fixture.stats.snapshot().conversionFailures
        XCTAssertGreaterThanOrEqual(dropped, 4, "At most eight packets fit the handoff while it is held")
        XCTAssertEqual(failure.count, 0, "A momentarily full handoff must not stop the microphone")
        XCTAssertEqual(loss.count, 1)
        XCTAssertEqual(fixture.sink.frames, (index - dropped) * 4_800, "Every admitted packet is published, none twice")
        XCTAssertEqual(fixture.sink.producerEpochs.count, 2, "Audio after the dropped packets starts a new epoch")
        XCTAssertEqual(fixture.sink.discontinuities, 2)
        XCTAssertTrue(fixture.sink.observedGap, "The dropped interval stays an explicit gap")
    }

    func testNativeMasterTapDropsANonFiniteBlockAndKeepsCapturing() async throws {
        let failure = MasterClockFailureCounter(), loss = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onFailure: failure.record, onTimingLoss: loss.record)
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        let poisoned = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        try XCTUnwrap(poisoned.floatChannelData)[0][100] = .nan
        for index in 0..<5 {
            fixture.tap.handle(buffer: index == 2 ? poisoned : raw,
                time: AVAudioTime(hostTime: Self.privacyHostTime(1_000 + Double(index) * 0.1),
                    sampleTime: Int64(index) * 4_800, atRate: 48_000))
            await fixture.tap.drainClockHandoff()
        }
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
        XCTAssertEqual(failure.count, 0)
        XCTAssertEqual(loss.count, 1)
        XCTAssertEqual(fixture.sink.frames, 19_200)
        XCTAssertTrue(fixture.sink.samplesValid)
        XCTAssertEqual(fixture.sink.producerEpochs.count, 2)
    }

    func testNativeMasterTapEscalatesOnlyAfterTwoSecondsWithoutAnAcceptedPacket() async throws {
        let failure = MasterClockFailureCounter(), loss = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onFailure: failure.record, onTimingLoss: loss.record)
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        for index in 0..<20 { fixture.tap.handle(buffer: raw, time: AVAudioTime(sampleTime: Int64(index) * 4_800, atRate: 48_000)) }
        XCTAssertEqual(failure.count, 0, "Two seconds of unproven input stay a per-packet loss")
        fixture.tap.handle(buffer: raw, time: AVAudioTime(sampleTime: 20 * 4_800, atRate: 48_000))
        XCTAssertEqual(failure.count, 1, "A longer run without any published packet escalates as before")
        XCTAssertEqual(fixture.stats.snapshot().conversionFailures, 21, "Every lost packet is counted once")
        fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(1_000), sampleTime: 21 * 4_800, atRate: 48_000))
        await fixture.tap.drainClockHandoff()
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
        XCTAssertEqual(failure.count, 1)
        XCTAssertEqual(loss.count, 1)
        XCTAssertEqual(fixture.sink.frames, 0, "After escalation the failed producer publishes nothing")
    }

    func testNativeMasterTapEscalatesWhenEveryPendingPacketIsRetired() async throws {
        // A packet that only becomes pending is not yet audio. When each one is retired by a
        // backwards successor, nothing is ever published and the loss must still escalate.
        let failure = MasterClockFailureCounter(), loss = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onFailure: failure.record, onTimingLoss: loss.record)
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        func pair(_ index: Int) async {
            let host = 1_000 + Double(index) * 0.2
            fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(host),
                sampleTime: Int64(index) * 9_600, atRate: 48_000))
            await fixture.tap.drainClockHandoff()
            fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(host - 0.05),
                sampleTime: Int64(index) * 9_600 + 4_800, atRate: 48_000))
            await fixture.tap.drainClockHandoff()
        }
        for index in 0..<10 { await pair(index) }
        XCTAssertEqual(failure.count, 0, "Two seconds of retired and rejected audio stay a per-packet loss")
        await pair(10)
        XCTAssertEqual(failure.count, 1, "More than two seconds without a published packet escalate")
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
        XCTAssertEqual(loss.count, 1, "One unbroken loss episode is reported once")
        XCTAssertEqual(fixture.sink.frames, 0)
    }

    func testNativeMasterTapReportsEveryLossEpisode() async throws {
        // A starting runtime may not forward the first report. A later loss after published audio
        // is a new episode and must be reported again, or the transcript would look complete.
        let failure = MasterClockFailureCounter(), loss = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onFailure: failure.record, onTimingLoss: loss.record)
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        for index in 0..<8 {
            let time = index == 0 || index == 4
                ? AVAudioTime(sampleTime: Int64(index) * 4_800, atRate: 48_000)
                : AVAudioTime(hostTime: Self.privacyHostTime(1_000 + Double(index) * 0.1),
                    sampleTime: Int64(index) * 4_800, atRate: 48_000)
            fixture.tap.handle(buffer: raw, time: time)
            await fixture.tap.drainClockHandoff()
        }
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
        XCTAssertEqual(failure.count, 0)
        XCTAssertEqual(loss.count, 2, "Each loss episode after published audio is reported")
        XCTAssertEqual(fixture.sink.frames, 6 * 4_800)
    }

    func testNativeMasterTapEscalatesWhenTimingNeverSettles() async throws {
        // Every interval is 3 percent long: each packet keeps its audio as its own segment, but a
        // device that never produces a plausible interval for two seconds has no usable timeline.
        let failure = MasterClockFailureCounter(), loss = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onFailure: failure.record, onTimingLoss: loss.record)
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        func offer(_ index: Int) async {
            fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(1_000 + Double(index) * 0.103),
                sampleTime: Int64(index) * 4_800, atRate: 48_000))
            await fixture.tap.drainClockHandoff()
        }
        for index in 0..<21 { await offer(index) }
        XCTAssertEqual(failure.count, 0, "Two seconds of implausible intervals are still recorded")
        XCTAssertGreaterThanOrEqual(fixture.sink.frames, 19 * 4_800, "Each packet keeps its audio and its own end")
        await offer(21)
        XCTAssertEqual(failure.count, 1, "Timing that never settles escalates like a sustained loss")
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
        XCTAssertEqual(loss.count, 0, "No packet was dropped")
    }

    func testCommittedStartupCandidateCarriesItsTimingLoss() async throws {
        // A voice-processing candidate loses a packet while its audio still waits in the commit
        // gate. When the candidate commits, that audio enters the recording without the lost
        // packet, so the loss must be charged then, or the transcript would be labelled complete.
        let gate = MeetingVoiceProcessingCommitGate()
        let failure = MasterClockFailureCounter(), reportedNow = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onFailure: failure.record,
            onTimingLoss: { if gate.admitTimingLoss() { reportedNow.record() } },
            forward: { _ = gate.offer($0) })
        try await self.feedOneLostThenFiveValidPackets(fixture)
        XCTAssertEqual(failure.count, 0)
        XCTAssertEqual(reportedNow.count, 0, "A buffering candidate cannot charge the recording yet")
        XCTAssertFalse(gate.takeDeferredTimingLoss(), "Nothing is handed over before the audio is committed")
        var flushed = try XCTUnwrap(gate.beginCommitFlush()).reduce(0) { $0 + CMSampleBufferGetNumSamples($1) }
        while let next = gate.continueCommitFlush() { flushed += next.reduce(0) { $0 + CMSampleBufferGetNumSamples($1) } }
        XCTAssertEqual(flushed, 24_000, "The valid audio after the gap is committed")
        XCTAssertTrue(gate.isCommitted)
        XCTAssertTrue(gate.takeDeferredTimingLoss(), "The committed candidate hands over its loss")
        XCTAssertFalse(gate.takeDeferredTimingLoss(), "The loss is charged once")
    }

    func testAbortedStartupCandidateIsNotCharged() async throws {
        // A probe whose audio never enters the recording cannot mark the transcript incomplete.
        for abortsByOverflow in [false, true] {
            let gate = MeetingVoiceProcessingCommitGate(ringCapBytes: abortsByOverflow ? 1 : MeetingVoiceProcessingCommitGate.defaultRingCapBytes)
            let reportedNow = MasterClockFailureCounter()
            let fixture = try self.masterTapFixture(onTimingLoss: { if gate.admitTimingLoss() { reportedNow.record() } },
                                                    forward: { _ = gate.offer($0) })
            try await self.feedOneLostThenFiveValidPackets(fixture)
            if !abortsByOverflow { XCTAssertTrue(gate.offerTerminalEventPreCommit()) }
            XCTAssertNil(gate.beginCommitFlush())
            XCTAssertFalse(gate.admitTimingLoss(), "A later loss of the aborted probe is not charged either")
            XCTAssertFalse(gate.takeDeferredTimingLoss())
            XCTAssertEqual(reportedNow.count, 0)
        }
    }

    func testCandidateLossDuringTheCommitFlushIsChargedAfterTheFlush() throws {
        // A recovery candidate can still be abandoned between the start of its flush and the
        // writes; its loss waits until the flush has delivered the audio to the recording.
        let gate = MeetingVoiceProcessingCommitGate()
        XCTAssertEqual(try XCTUnwrap(gate.beginCommitFlush()).count, 0)
        XCTAssertFalse(gate.admitTimingLoss(), "A loss during the flush is held")
        XCTAssertFalse(gate.takeDeferredTimingLoss(), "The flush has not delivered the audio yet")
        XCTAssertNil(gate.continueCommitFlush())
        XCTAssertTrue(gate.takeDeferredTimingLoss())
        XCTAssertFalse(gate.takeDeferredTimingLoss())
    }

    func testLossAfterTheCandidateCommittedIsReportedImmediately() async throws {
        let gate = MeetingVoiceProcessingCommitGate()
        XCTAssertEqual(try XCTUnwrap(gate.beginCommitFlush()).count, 0)
        XCTAssertNil(gate.continueCommitFlush())
        let reportedNow = MasterClockFailureCounter()
        let fixture = try self.masterTapFixture(onTimingLoss: { if gate.admitTimingLoss() { reportedNow.record() } },
                                                forward: { _ = gate.offer($0) })
        try await self.feedOneLostThenFiveValidPackets(fixture)
        XCTAssertEqual(reportedNow.count, 1, "A committed candidate reports its loss at once")
        XCTAssertFalse(gate.takeDeferredTimingLoss(), "Nothing is held for a committed candidate")
    }

    func testDiscardedAVCaptureCandidateLeavesTheDroppedInputCountUnchanged() async throws {
        // The rebind retry loop discards a candidate whose PCM still waits behind its gate. The
        // successor records into the same writer, so the discarded candidate's loss must go with it.
        for abortsByOverflow in [false, true] {
            let recording = try SkippedInputRecording()
            let gate = MeetingVoiceProcessingCommitGate(ringCapBytes: abortsByOverflow ? 1 : MeetingVoiceProcessingCommitGate.defaultRingCapBytes)
            let candidate = AVCaptureCandidateLoss(gate: gate, writer: recording.writer)
            let fixture = try self.masterTapFixture(onTimingLoss: { candidate.timingLoss() }, forward: { _ = gate.offer($0) })
            try await self.feedOneLostThenFiveValidPackets(fixture)
            if abortsByOverflow { XCTAssertNil(gate.beginCommitFlush(), "The overflowed probe cannot commit") }
            candidate.retire()
            candidate.timingLoss()
            XCTAssertFalse(gate.takeDeferredTimingLoss(), "A candidate that never committed hands over nothing")
            let dropped = await recording.droppedInput()
            XCTAssertEqual(dropped, 0, "No audio of the discarded candidate entered the recording")
            await recording.close()
        }
    }

    func testCommittedAVCaptureCandidateChargesItsEarlierLossOnceAfterTheFlush() async throws {
        let recording = try SkippedInputRecording()
        let gate = MeetingVoiceProcessingCommitGate()
        let candidate = AVCaptureCandidateLoss(gate: gate, writer: recording.writer)
        let fixture = try self.masterTapFixture(onTimingLoss: { candidate.timingLoss() }, forward: { _ = gate.offer($0) })
        try await self.feedOneLostThenFiveValidPackets(fixture)
        let beforeCommit = await recording.droppedInput()
        XCTAssertEqual(beforeCommit, 0, "The loss waits with the candidate's buffered PCM")
        XCTAssertNotNil(gate.beginCommitFlush())
        candidate.timingLoss()
        let duringFlush = await recording.droppedInput()
        XCTAssertEqual(duringFlush, 0, "A loss during the flush waits until the audio is delivered")
        while gate.continueCommitFlush() != nil {}
        // The runtime hands the held loss over once its flush delivered the audio.
        if gate.takeDeferredTimingLoss() { recording.writer.recordSkippedInput() }
        XCTAssertFalse(gate.takeDeferredTimingLoss(), "The held loss is handed over once")
        let afterCommit = await recording.droppedInput()
        XCTAssertEqual(afterCommit, 1, "The committed candidate's loss is counted exactly once")
        await recording.close()
    }

    func testAVCaptureLossAfterTheCommitCountsAtOnce() async throws {
        let recording = try SkippedInputRecording()
        let gate = MeetingVoiceProcessingCommitGate()
        XCTAssertEqual(try XCTUnwrap(gate.beginCommitFlush()).count, 0)
        XCTAssertNil(gate.continueCommitFlush())
        let candidate = AVCaptureCandidateLoss(gate: gate, writer: recording.writer)
        let fixture = try self.masterTapFixture(onTimingLoss: { candidate.timingLoss() }, forward: { _ = gate.offer($0) })
        try await self.feedOneLostThenFiveValidPackets(fixture)
        let counted = await recording.droppedInput()
        XCTAssertEqual(counted, 1, "A loss of the committed candidate counts at once")
        XCTAssertFalse(gate.takeDeferredTimingLoss(), "Nothing is held to be counted again")
        candidate.retire()
        candidate.timingLoss()
        let afterRetirement = await recording.droppedInput()
        XCTAssertEqual(afterRetirement, 1, "A retired candidate cannot charge its successor")
        await recording.close()
    }

    /// The decision of the call-mode runtime's AVCapture timing-loss handler, with a real writer.
    private final nonisolated class AVCaptureCandidateLoss: @unchecked Sendable {
        private let lock = NSLock()
        private let token = MeetingAVCaptureAttemptToken()
        private var activeToken: MeetingAVCaptureAttemptToken?
        private let gate: MeetingVoiceProcessingCommitGate
        private let writer: MeetingAudioChunkWriter
        init(gate: MeetingVoiceProcessingCommitGate, writer: MeetingAudioChunkWriter) {
            self.gate = gate; self.writer = writer; self.activeToken = self.token
        }
        func retire() { self.lock.withLock { self.activeToken = nil } }
        func timingLoss() {
            let accepted = self.lock.withLock {
                MeetingAVCaptureFailureAdmission.accepts(currentGeneration: 1, eventGeneration: 1,
                    activeToken: self.activeToken, eventToken: self.token, stopRequested: false)
            }
            guard MeetingAVCaptureFailureAdmission.chargesTimingLossNow(accepted: accepted, gate: self.gate) else { return }
            self.writer.recordSkippedInput()
        }
    }

    private struct SkippedInputRecording {
        let root: URL
        let writer: MeetingAudioChunkWriter
        init() throws {
            self.root = FileManager.default.temporaryDirectory.appendingPathComponent("FluidVoice-loss-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
            let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic",
                sourceDisplayName: "Synthetic", format: nil,
                timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
                health: .waiting, chunks: [])
            self.writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: self.root, chunkDuration: 60, eventHandler: { _ in })
        }
        func droppedInput() async -> Int { await self.writer.snapshot().health.droppedSampleCount }
        func close() async {
            _ = await self.writer.stop()
            try? FileManager.default.removeItem(at: self.root)
        }
    }

    private func feedOneLostThenFiveValidPackets(_ fixture: MasterTapFixture) async throws {
        let raw = try self.masterRawPCM(rate: 48_000, frames: 4_800, channels: 1)
        fixture.tap.handle(buffer: raw, time: AVAudioTime(sampleTime: 0, atRate: 48_000))
        for index in 0..<5 {
            fixture.tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.privacyHostTime(1_000 + Double(index) * 0.1),
                sampleTime: Int64(index) * 4_800, atRate: 48_000))
        }
        await fixture.tap.drainClockHandoff()
        await fixture.tap.finishClockInput()
        await fixture.tap.stopPrivacyDelivery()
    }

    private final nonisolated class MasterSinkHold: @unchecked Sendable {
        private let lock = NSLock()
        private var held = false
        private let entered = DispatchSemaphore(value: 0)
        private let released = DispatchSemaphore(value: 0)
        func enter() {
            let first = self.lock.withLock { () -> Bool in defer { self.held = true }; return !self.held }
            guard first else { return }
            self.entered.signal()
            _ = self.released.wait(timeout: .now() + 10)
        }
        func waitUntilHeld() -> Bool { self.entered.wait(timeout: .now() + 10) == .success }
        func release() { self.released.signal() }
    }

    private final nonisolated class MasterClockFailureCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { self.lock.withLock { self.value } }
        func record() { self.lock.withLock { self.value += 1 } }
    }

    private struct MasterTapFixture {
        let tap: MeetingMicrophoneTapState
        let stats: MeetingMicrophoneCaptureStats
        let sink: MasterTapSink
    }
    private func masterTapFixture(onFailure: @escaping @Sendable () -> Void = {},
                                  onTimingLoss: @escaping @Sendable () -> Void = {},
                                  beforeSample: @escaping @Sendable () -> Void = {},
                                  forward: @escaping @Sendable (CMSampleBuffer) -> Void = { _ in }) throws -> MasterTapFixture {
        var timebase = mach_timebase_info_data_t(); mach_timebase_info(&timebase)
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: Self.privacyHostTime(999),
            machTimebaseNumerator: timebase.numer, machTimebaseDenominator: timebase.denom, firstPresentationTime: nil))
        let context = clock.source(UUID())
        let sink = MasterTapSink(), stats = MeetingMicrophoneCaptureStats()
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let tap = MeetingMicrophoneTapState(statsBox: stats, canonicalFormat: format, clockContext: context,
            onClockFailure: onFailure, onTimingLoss: onTimingLoss, onSample: { beforeSample(); sink.receive($0); forward($0) })
        return MasterTapFixture(tap: tap, stats: stats, sink: sink)
    }
    private func masterRawPCM(rate: Double, frames: AVAudioFrameCount, channels: AVAudioChannelCount,
                              interleaved: Bool = false) throws -> AVAudioPCMBuffer {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels))
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: rate, interleaved: interleaved, channelLayout: layout))
        let raw = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)); raw.frameLength = frames
        let data = try XCTUnwrap(raw.floatChannelData)
        if interleaved { data[0].initialize(repeating: 0.25, count: Int(frames * channels)) }
        else { for channel in 0..<Int(channels) { data[channel].initialize(repeating: 0.25, count: Int(frames)) } }
        return raw
    }
    private final nonisolated class MasterTapSink: @unchecked Sendable {
        private(set) var frames = 0
        private(set) var firstHost = Double.nan
        private(set) var lastHost = Double.nan
        private(set) var discontinuities = 0
        private(set) var observedGap = false
        private(set) var producerEpochs: Set<UInt64> = []
        private(set) var samplesValid = true
        func receive(_ sample: CMSampleBuffer) {
            guard let packet = MeetingCaptureClockMetadata.read(from: sample) else { return }
            self.producerEpochs.insert(packet.producerEpoch)
            if let first = packet.mapping.spans.first {
                if self.firstHost.isNaN { self.firstHost = first.hostStart.seconds }
                if first.discontinuityBefore {
                    self.discontinuities += 1
                    if self.lastHost.isFinite && first.hostStart.seconds > self.lastHost + 0.1 { self.observedGap = true }
                }
            }
            self.lastHost = packet.mapping.spans.last?.hostEnd.seconds ?? .nan
            self.frames += CMSampleBufferGetNumSamples(sample)
            if let block = CMSampleBufferGetDataBuffer(sample) {
                var marker: Float = 0
                let frameCount = CMSampleBufferGetNumSamples(sample)
                let status = withUnsafeMutableBytes(of: &marker) {
                    CMBlockBufferCopyDataBytes(block, atOffset: frameCount >= 1024 ? (frameCount / 2) * 4 : CMBlockBufferGetDataLength(block) - 4,
                        dataLength: 4, destination: $0.baseAddress!)
                }
                // Check the steady constant marker after any finite resampling startup transient.
                self.samplesValid = self.samplesValid && status == noErr && marker.isFinite
                    && (frameCount < 1024 || abs(marker - 0.25) < 0.01)
            } else { self.samplesValid = false }
        }
    }

    private static func privacyHostTime(_ seconds: Double) -> UInt64 {
        CMClockConvertHostTimeToSystemUnits(CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
    }
}
