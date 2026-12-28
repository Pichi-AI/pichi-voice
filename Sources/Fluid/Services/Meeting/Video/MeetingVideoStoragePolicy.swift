import CoreMedia
import Foundation

/// The sound comes first: video never takes the room that the sound of the next recording needs.
nonisolated enum MeetingVideoStoragePolicy {
    static let startReserveBytes: Int64 = 1024 * 1024 * 1024
    static let checkInterval = CMTime(value: 10, timescale: 1)

    private static let soundBytes = MeetingPCMStoragePolicy.requiredFreeBytes(
        trackCount: MeetingPCMStoragePolicy.trackCount(for: .onlineCall)
    )

    static func canStart(freeBytes: Int64) -> Bool { freeBytes >= self.soundBytes + self.startReserveBytes }
    static func canContinue(freeBytes: Int64) -> Bool { freeBytes > self.soundBytes }

    static func freeBytes(at directory: URL) -> Int64? {
        // A URL keeps the values it has read, and off the main thread nothing clears them.
        try? URL(fileURLWithPath: directory.path)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }
}
