import Combine
import Foundation

nonisolated enum MeetingVideoQuality: Int, CaseIterable {
    case p720 = 720
    case p1080 = 1080

    var height: Int { self.rawValue }
    var bitRate: Int { self == .p720 ? 170_000 : 400_000 }
    var fps: Int { 5 }
}

extension SettingsStore.Keys {
    static let meetingVideoQuality = "MeetingVideoQuality"
    static let meetingVideoCountdownSeconds = "MeetingVideoCountdownSeconds"
    static let meetingVideoLimitGB = "MeetingVideoLimitGB"
}

extension SettingsStore {
    var meetingVideoCountdownSeconds: Int {
        get {
            guard let seconds = self.defaults.object(forKey: Keys.meetingVideoCountdownSeconds) as? Int,
                  [0, 3, 5].contains(seconds) else { return 3 }
            return seconds
        }
        set {
            guard [0, 3, 5].contains(newValue) else { return }
            self.objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.meetingVideoCountdownSeconds)
        }
    }

    var meetingVideoQuality: MeetingVideoQuality {
        get { MeetingVideoQuality(rawValue: self.defaults.integer(forKey: Keys.meetingVideoQuality)) ?? .p720 }
        set {
            self.objectWillChange.send()
            self.defaults.set(newValue.rawValue, forKey: Keys.meetingVideoQuality)
        }
    }

    var meetingVideoLimitGB: Int {
        get {
            let saved = self.defaults.integer(forKey: Keys.meetingVideoLimitGB)
            return MeetingVideoBudget.limitsGB.contains(saved) ? saved : 10
        }
        set {
            guard MeetingVideoBudget.limitsGB.contains(newValue) else { return }
            self.objectWillChange.send()
            self.defaults.set(newValue, forKey: Keys.meetingVideoLimitGB)
        }
    }
}

/// Logical movie bytes, in decimal GB. Never spend the space reserved for sound and transcription.
nonisolated struct MeetingVideoBudget: Equatable {
    enum Status: Equatable {
        case ready, nearLimit, limitReached, lowDiskSpace, unavailable, restricted

        var allowsVideo: Bool { self == .ready || self == .nearLimit }
    }

    static let limitsGB = [1, 5, 10, 20, 50, 100]
    static let audioReserve = MeetingPCMStoragePolicy.requiredFreeBytes(trackCount: 2)
    // Twenty seconds at the higher target rate. The encoder can overshoot a target.
    static let headroom = Int64(MeetingVideoQuality.p1080.bitRate / 8 * 20)
    let used: Int64
    let free: Int64?

    func status(limitGB: Int) -> Status {
        guard Self.limitsGB.contains(limitGB), self.used >= 0 else { return .unavailable }
        let limit = Int64(limitGB) * 1_000_000_000
        guard self.used <= limit - Self.headroom else { return .limitReached }
        guard let free, free >= 0 else { return .unavailable }
        guard free >= Self.audioReserve + Self.headroom else { return .lowDiskSpace }
        return self.used >= limit * 9 / 10 || free < Self.audioReserve + 100_000_000 ? .nearLimit : .ready
    }
}

/// Pichi: the recorder asks for a decision only. This service never controls capture or applies audio retention.
@MainActor
final class MeetingVideoStorage {
    static let shared = MeetingVideoStorage(
        store: MeetingSessionStore.shared,
        settings: .shared,
        isCurrent: { PrivateProfileStorage.isReadable($0) && PrivateProfileStorage.acceptsNewWork },
        canRemove: { AppServices.shared.meetingSessionCoordinator.canCorrectTranscript($0) }
    )
    private let store: any MeetingSessionStoring
    private let settings: SettingsStore
    private let isCurrent: (PrivateProfileSnapshot) -> Bool
    private let canRemove: @MainActor (UUID) -> Bool
    private let available: @Sendable (URL) throws -> Int64?
    private let remove: (MeetingVideoFiles.Candidate, URL) throws -> Void

    init(
        store: any MeetingSessionStoring,
        settings: SettingsStore,
        isCurrent: @escaping (PrivateProfileSnapshot) -> Bool,
        canRemove: @escaping @MainActor (UUID) -> Bool,
        available: @escaping @Sendable (URL) throws -> Int64? = {
            try $0.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        },
        remove: @escaping (MeetingVideoFiles.Candidate, URL) throws -> Void = MeetingVideoFiles.remove
    ) {
        self.store = store
        self.settings = settings
        self.isCurrent = isCurrent
        self.canRemove = canRemove
        self.available = available
        self.remove = remove
    }

    /// Use the same admission snapshot before opening the file and on each video-only check.
    func check(session: MeetingSession, directory: URL, profile: PrivateProfileSnapshot) async -> MeetingVideoBudget.Status {
        let expected = profile.directory("Meetings").appendingPathComponent(session.id.uuidString, isDirectory: true)
        guard self.isCurrent(profile), session.profileOwnership == MeetingProfileOwnership(profile: profile),
              session.audioStorageMode == .retainedFiles, session.requiresEncryptedPersistence != true,
              session.maskSavedVoices != true, session.piiRedactionEnabled != true,
              directory.isFileURL, directory.standardizedFileURL.path == expected.standardizedFileURL.path
        else { return .restricted }
        guard let budget = try? await self.budget(profile: profile) else { return .unavailable }
        return budget.status(limitGB: self.settings.meetingVideoLimitGB)
    }

    func budget(profile: PrivateProfileSnapshot) async throws -> MeetingVideoBudget {
        try self.validate(profile)
        let value = try await MeetingVideoFiles.budget(root: profile.directory("Meetings"), available: self.available)
        try self.validate(profile)
        return value
    }

    private func validate(_ profile: PrivateProfileSnapshot) throws {
        guard self.isCurrent(profile), !Task.isCancelled else { throw CancellationError() }
    }

    /// Never use the visible catalog here. It can include another profile's shared guest recordings.
    func review(profile: PrivateProfileSnapshot) async throws -> [MeetingVideoFiles.Candidate] {
        try self.validate(profile)
        let sessions = try await self.store.loadHistoryForMaintenance()
        try self.validate(profile)
        let candidates = try await MeetingVideoFiles.candidates(sessions: sessions, profile: profile)
        try self.validate(profile)
        return candidates.filter { self.canRemove($0.id) && !MeetingAudioReading.isActive($0.id) }
    }

    /// A confirmation is for the exact selected versions only. Never substitute a newer file or a new candidate.
    func deleteConfirmed(_ selected: [MeetingVideoFiles.Candidate], profile: PrivateProfileSnapshot) async throws -> Int {
        guard !selected.isEmpty else { return 0 }
        let fresh = try await self.review(profile: profile)
        var removed = 0
        for candidate in selected {
            try self.validate(profile)
            guard fresh.contains(candidate), self.canRemove(candidate.id) else { continue }
            do {
                try MeetingAudioReading.whileIdle(candidate.id) {
                    try self.remove(candidate, profile.directory("Meetings"))
                }
                removed += 1
            } catch {
                // Continue with other explicitly selected files. The UI reports partial failure and rescans.
                continue
            }
        }
        return removed
    }

    func hasVideo(of session: MeetingSession) async -> Bool {
        guard session.isScreenRecording != true,
              let directory = try? await self.store.existingSessionDirectory(for: session.id, expectedOwnership: session.profileOwnership ?? .guest)
        else { return false }
        return await MeetingVideoFiles.exists(in: directory)
    }

    /// Unlike the cleanup in the settings, takes a video of any age and state. A screen recording is nothing but its movie.
    func deleteVideo(of session: MeetingSession, profile: PrivateProfileSnapshot) async throws {
        try self.validate(profile)
        guard session.isScreenRecording != true else { throw CocoaError(.featureUnsupported) }
        guard let directory = try await self.store.existingSessionDirectory(for: session.id, expectedOwnership: session.profileOwnership ?? .guest)
        else { throw CocoaError(.fileNoSuchFile) }
        // Nothing suspends from here on, so no recording or transcription can start before the files are gone.
        try self.validate(profile)
        guard self.canRemove(session.id) else { throw MeetingCoordinatorError.activityInProgress }
        try MeetingAudioReading.whileIdle(session.id) { try MeetingVideoFiles.removeVideo(from: directory) }
    }
}
