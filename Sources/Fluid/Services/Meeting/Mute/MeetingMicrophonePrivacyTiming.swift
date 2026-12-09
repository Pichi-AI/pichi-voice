import CoreMedia
import Foundation

/// Privacy admission needs acquisition evidence, independently of the writer's intentionally
/// sample-count-based timeline. A host-clock gap must never turn fresh private PCM into old PCM.
nonisolated enum MeetingMicrophonePrivacyTiming {
    static let maximumDivergenceSeconds = MeetingMicrophonePrivacyGate.maximumAcquisitionDivergenceSeconds

    static func acceptsTap(hostTime: UInt64?, windowHostTime: UInt64?, accumulatedFrameCount: Int) -> Bool {
        guard let hostTime, accumulatedFrameCount >= 0 else { return false }
        guard accumulatedFrameCount > 0 else { return windowHostTime == nil }
        guard let windowHostTime else { return false }
        let actualDelta = CMTimeSubtract(CMClockMakeHostTimeFromSystemUnits(hostTime),
            CMClockMakeHostTimeFromSystemUnits(windowHostTime)).seconds
        let expectedDelta = Double(accumulatedFrameCount) / Double(MeetingMicrophonePTSClock.timescale)
        return actualDelta.isFinite && abs(actualDelta - expectedDelta) <= Self.maximumDivergenceSeconds
    }

    static func acceptsEmission(_ outcome: MeetingMicrophonePTSClock.Outcome, acquisitionHostTime: UInt64?) -> Bool {
        guard let acquisitionHostTime, case let .emitted(pts, synthesized, _, _) = outcome,
              !synthesized, pts.isNumeric else { return false }
        let actual = CMClockMakeHostTimeFromSystemUnits(acquisitionHostTime)
        let divergence = CMTimeSubtract(pts, actual).seconds
        return divergence.isFinite && abs(divergence) <= Self.maximumDivergenceSeconds
    }
}

nonisolated extension MeetingMicrophonePTSClock {
    /// Privacy capture may reject a proposed stamp before any PCM is published. In that case
    /// retire its entire clock update before re-anchoring, so the monotonic clamp retains only
    /// the preceding accepted end rather than repeatedly inheriting an unpublished future end.
    /// Ordinary capture keeps using `stamp` and its sample-count timeline unchanged.
    mutating func stampVerifiedAcquisition(hostTime: UInt64?, frameCount: Int) -> Outcome? {
        let preceding = self
        let outcome = self.stamp(hostTime: hostTime, frameCount: frameCount)
        guard MeetingMicrophonePrivacyTiming.acceptsEmission(outcome, acquisitionHostTime: hostTime) else {
            self = preceding
            self.requestTimelineReset()
            return nil
        }
        return outcome
    }
}
