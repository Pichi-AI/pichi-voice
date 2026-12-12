import Foundation

/// Small attempt-local identity evidence, protected separately from model residency.
/// No PCM or audio files are retained here.
final nonisolated class MeetingPCMIdentityState: @unchecked Sendable {
    private let lock = NSLock()
    private var attemptID: UUID?
    private var busy = false
    private var previewPacing = MeetingPCMPreviewPacing()
    private var resourcePin: (attemptID: UUID, configuration: String, artifact: MeetingNemotronModelArtifact?)?

    func pin(attemptID: UUID, configuration: String, artifact: MeetingNemotronModelArtifact?) throws {
        try self.lock.withLock {
            guard !self.busy else { throw MeetingParakeetNemotronRuntimeError.concurrentPCMWindow }
            if let pin = self.resourcePin, pin.attemptID == attemptID {
                guard pin.configuration == configuration else { throw MeetingModelResidencyError.staleGrant }
                guard pin.artifact == artifact else {
                    throw MeetingNemotronModelReadinessError.artifactChanged(path: artifact?.packageURL.path ?? "")
                }
                return
            }
            self.resourcePin = (attemptID, configuration, artifact)
        }
    }

    func pinnedArtifact(attemptID: UUID, configuration: String) throws -> MeetingNemotronModelArtifact? {
        try self.lock.withLock {
            guard let pin = self.resourcePin, pin.attemptID == attemptID,
                  pin.configuration == configuration else { throw MeetingModelResidencyError.staleGrant }
            return pin.artifact
        }
    }

    /// Returns whether this attempt's preview pacing permits intermediate observations.
    func begin(attemptID: UUID) throws -> Bool {
        try self.lock.withLock {
            guard !self.busy else { throw MeetingParakeetNemotronRuntimeError.concurrentPCMWindow }
            if self.attemptID != attemptID {
                self.attemptID = attemptID
                self.previewPacing = MeetingPCMPreviewPacing()
            }
            self.busy = true
            return self.previewPacing.permitsIntermediateObservations
        }
    }

    func recordCompute(computeSeconds: TimeInterval, audioSeconds: TimeInterval) {
        self.lock.withLock { self.previewPacing.record(computeSeconds: computeSeconds, audioSeconds: audioSeconds) }
    }

    func end() { self.lock.withLock { self.busy = false } }
}
