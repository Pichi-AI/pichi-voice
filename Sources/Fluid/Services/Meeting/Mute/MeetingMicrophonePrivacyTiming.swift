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
