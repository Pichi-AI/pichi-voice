import Foundation

/// Storage budget for PCM-first meeting capture.
///
/// Meeting capture keeps the authoritative recording as native Float32 PCM until the
/// transcript is published.  This policy deliberately budgets for a normal one-hour
/// meeting plus analysis working space instead of using the old compressed-audio floor.
nonisolated enum MeetingPCMStoragePolicy {
    static let sampleRate: Int64 = 48_000
    static let bytesPerSample: Int64 = 4 // Float32
    static let defaultMeetingDuration: TimeInterval = 60 * 60
    static let safetyMultiplier: Double = 1.25
    static let materializationHeadroomBytes: Int64 = 1 * 1024 * 1024 * 1024
    static let stagingHeadroomBytes: Int64 = 512 * 1024 * 1024

    static func trackCount(for mode: MeetingCaptureMode) -> Int {
        mode.capturesComputerAudio ? 2 : 1
    }

    /// Worst-case PCM bytes per second for the capture topology.
    /// Online calls are application stereo + microphone mono; in-room meetings are microphone
    /// mono.  The count is intentionally bounded to the supported topology.
    static func pcmBytesPerSecond(trackCount: Int) -> Int64 {
        let channels = trackCount >= 2 ? 3 : 1
        return self.sampleRate * self.bytesPerSample * Int64(channels)
    }

    static func estimatedPCMBytes(
        trackCount: Int,
        duration: TimeInterval = Self.defaultMeetingDuration
    ) -> Int64 {
        guard duration.isFinite, duration > 0 else { return 0 }
        let seconds = Int64(ceil(duration))
        return self.pcmBytesPerSecond(trackCount: trackCount) * seconds
    }

    /// Free-space floor required before starting a capture.  The safety multiplier covers file
    /// headers, short overruns, and timeline duplication; the two fixed reserves cover the
    /// canonical 16 kHz materialization and temporary processing/staging files.
    static func requiredFreeBytes(
        trackCount: Int,
        duration: TimeInterval = Self.defaultMeetingDuration
    ) -> Int64 {
        let pcm = Double(estimatedPCMBytes(trackCount: trackCount, duration: duration))
        let protectedPCM = Int64(ceil(pcm * self.safetyMultiplier))
        return protectedPCM + self.materializationHeadroomBytes + self.stagingHeadroomBytes
    }

    /// Pichi: iPhone and iPad record one 16 kHz track. An hour of it, its working copy for the
    /// transcript and the staging reserve take about 1 GB, less than half of the Mac's floor.
    static func requiredFreeBytesForMobileCapture(duration: TimeInterval = Self.defaultMeetingDuration) -> Int64 {
        guard duration.isFinite, duration > 0 else { return self.stagingHeadroomBytes }
        let pcm = 16_000 * self.bytesPerSample * Int64(ceil(duration))
        return Int64(ceil(Double(pcm) * self.safetyMultiplier)) + pcm + self.stagingHeadroomBytes
    }

    /// Pichi: what the system says about the free space of a volume. `reclaimable` also counts what it
    /// would delete for an important file, but it can be far too low or missing on a phone with plenty
    /// of room. `unused` is free right now. Either one that is large enough is a yes.
    struct FreeSpace: Equatable, Sendable {
        var reclaimable: Int64?, unused: Int64?

        init(reclaimable: Int64?, unused: Int64?) { (self.reclaimable, self.unused) = (reclaimable, unused) }

        init(at url: URL) throws {
            let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            self.init(reclaimable: values.volumeAvailableCapacityForImportantUsage, unused: values.volumeAvailableCapacity.map(Int64.init))
        }

        func holds(_ required: Int64) -> Bool { [self.reclaimable, self.unused].contains { ($0 ?? -1) >= required } }
    }

    static func requiredFreeSpaceDescription(trackCount: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: self.requiredFreeBytes(trackCount: trackCount))
    }
}
