import CoreMedia
import Foundation

/// Puts the output of the echo canceller through the microphone mute gate.
///
/// The canceller has to hear the microphone together with the speaker sound that leaks into it, and the
/// gate holds the microphone back for a second. So the canceller runs first, in memory only, and nothing
/// it returns reaches a diagnostic, a file or a transcript before the gate admits it. It also keeps
/// running while the microphone is muted: the echo path stays learned, and an unmute needs no new warm-up.
final nonisolated class MeetingAECPrivacyAdmission: @unchecked Sendable {
    typealias Commit = @Sendable (CMSampleBuffer) -> Void

    private let gate: MeetingMicrophonePrivacyGate
    private let deliveryQueue: DispatchQueue
    private let isCurrent: @Sendable () -> Bool
    private let deliverRetired: Commit
    private let inputObserver: Commit?

    /// `isCurrent` says whether the canceller's own committer still owns the microphone when a packet leaves
    /// the gate. The route or the stream can change within that second: `deliverRetired` then keeps the packet.
    /// `inputObserver` receives the microphone sound before cancellation, once it is admitted.
    init(gate: MeetingMicrophonePrivacyGate, deliveryQueue: DispatchQueue,
         isCurrent: @escaping @Sendable () -> Bool, deliverRetired: @escaping Commit, inputObserver: Commit? = nil)
    {
        self.gate = gate
        self.deliveryQueue = deliveryQueue
        self.isCurrent = isCurrent
        self.deliverRetired = deliverRetired
        self.inputObserver = inputObserver
    }

    /// Call with every microphone packet before the canceller gets it.
    func noteInput(_ sampleBuffer: CMSampleBuffer) {
        self.gate.noteEchoCancellerInput(sampleBuffer)
    }

    func submit(_ sampleBuffer: CMSampleBuffer, originalCapture: CMSampleBuffer?, commit: @escaping Commit) {
        let input = originalCapture.map { UncheckedSample($0) }
        self.gate.submit(sampleBuffer, fromEchoCanceller: true, deliveryQueue: self.deliveryQueue) { approved in
            self.inputObserver?(input?.sampleBuffer ?? approved)
            if self.isCurrent() { commit(approved) } else { self.deliverRetired(approved) }
        }
    }

    /// Sound of the old route is unfiltered at best, whatever the new route promises. On the same stream it
    /// goes on to the transcript under that label. After a replaced stream it is only kept as audio.
    static func keepAfterRouteChange(
        _ sampleBuffer: CMSampleBuffer, current: MeetingAECOutputCommitter?, retired: MeetingAECOutputCommitter
    ) {
        if let current { current.commitWarmup(sampleBuffer) }
        else { retired.retainPendingCapture(sampleBuffer, unfiltered: true) }
    }

    private struct UncheckedSample: @unchecked Sendable {
        let sampleBuffer: CMSampleBuffer
        init(_ sampleBuffer: CMSampleBuffer) { self.sampleBuffer = sampleBuffer }
    }
}
