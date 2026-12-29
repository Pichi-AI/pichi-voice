#if os(macOS)
@preconcurrency import AVFoundation
import Foundation

/// A screen recording is a completed local meeting. The original MOV already
/// contains the selected audio mix, if any. No transcription or upload is requested.
nonisolated enum MeetingScreenHistory {
    static func asset(at url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    @concurrent
    static func session(movie: URL, id: UUID, startedAt: Date?, profile: PrivateProfileSnapshot) async throws -> MeetingSession {
        try Task.checkCancellation()
        guard movie.isFileURL, movie.pathExtension.lowercased() == "mov", MeetingWindowMovie.isRegular(movie)
        else { throw CocoaError(.fileReadCorruptFile) }
        let asset = self.asset(at: movie)
        let (duration, playable, tracks) = try await asset.load(.duration, .isPlayable, .tracks)
        guard duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0, playable,
              tracks.contains(where: { $0.mediaType == .video }) else { throw CocoaError(.fileReadCorruptFile) }
        let created = try movie.resourceValues(forKeys: [.creationDateKey]).creationDate
        let start = startedAt ?? created ?? Date().addingTimeInterval(-duration.seconds)
        let configuration = MeetingCaptureConfiguration(
            mode: .inRoom,
            title: AppLocalization.text("Screen recording"),
            languageCode: "auto",
            microphone: .init(captureDeviceID: "", displayName: ""),
            speakerLabelsEnabled: false
        )
        var session = MeetingSession(
            id: id,
            configuration: configuration,
            startedAt: start,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1)
        )
        session.profileOwnership = MeetingProfileOwnership(profile: profile)
        session.isScreenRecording = true
        session.state = .completed
        session.endedAt = start.addingTimeInterval(duration.seconds)
        session.updatedAt = Date()
        try session.validateForPersistence()
        return session
    }

    @MainActor
    static func save(movie: URL, id: UUID, startedAt: Date?, profile: PrivateProfileSnapshot) async throws -> MeetingSession {
        guard MeetingScreenRecorder.allowed, PrivateProfileStorage.isReadable(profile) else { throw CancellationError() }
        let session = try await self.session(movie: movie, id: id, startedAt: startedAt, profile: profile)
        try Task.checkCancellation()
        guard MeetingScreenRecorder.allowed, PrivateProfileStorage.isReadable(profile) else { throw CancellationError() }
        try await PrivateProfileMeetingStore.shared.createScreenRecording(session, movie: movie, profile: profile)
        return session
    }

    static func movie(in directory: URL) throws -> URL {
        let url = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: "tracks/window.mov")
        guard MeetingWindowMovie.isRegular(url) else { throw CocoaError(.fileNoSuchFile) }
        return url
    }

    /// Nil when the video to download is the window movie, or there is none.
    @concurrent
    private static func callVideo(of session: MeetingSession, in directory: URL) async throws -> (timing: RecordingShareMovie, source: URL)? {
        let movie = MeetingVideoPlaybackSource.callVideo(in: directory)
        switch await MeetingVideoPlaybackSource.find(in: session, directory: directory) {
        case let .video(found) where found.url == movie:
            let pictures = try await found.pictures()
            let end: Double
            if let closed = found.endSeconds {
                end = closed
            } else {
                let length = try await pictures.load(.duration)
                guard length.isNumeric, length > .zero else { throw CocoaError(.fileReadCorruptFile) }
                end = found.startSeconds + length.seconds
            }
            let timing = RecordingShareMovie(
                version: 1,
                status: found.status.rawValue,
                startSeconds: found.startSeconds,
                endSeconds: end,
                pictures: pictures
            )
            return (timing, movie)
        case .damaged where MeetingVideoPlaybackSource.hasCallVideo(in: directory):
            throw CocoaError(.fileReadCorruptFile)
        case .video, .damaged, .absent:
            return nil
        }
    }

    private static func windowMovie(in directory: URL) throws -> (timing: RecordingShareMovie, source: URL) {
        let movie = try self.movie(in: directory)
        let index = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: "tracks/window.json")
        return (try RecordingShareMovie.load(from: index, movie: movie), movie)
    }

    /// Export the intact movie or use the meeting's existing synchronized audio/video exporter.
    @concurrent
    static func download(_ selected: MeetingSession, into folder: URL, profile: PrivateProfileSnapshot,
                         store: any MeetingSessionStoring = MeetingSessionStore.shared,
                         copyItem: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) async throws -> URL {
        @Sendable func check() throws {
            try Task.checkCancellation()
            guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile) else { throw CancellationError() }
        }
        try check()
        let reading = MeetingAudioReading(selected.id)
        defer { withExtendedLifetime(reading) {} }
        guard let source = try await store.loadExistingSource(id: selected.id, expectedOwnership: selected.profileOwnership ?? .guest),
              source.session.id == selected.id, source.session.isScreenRecording == selected.isScreenRecording,
              source.session.audioStorageMode == .retainedFiles, source.session.requiresEncryptedPersistence != true,
              source.session.retention.meetingDeletedAt == nil, source.session.maskSavedVoices != true,
              source.session.piiRedactionEnabled != true else { throw CocoaError(.fileReadNoPermission) }
        try check()
        if source.session.isScreenRecording != true && source.session.hasFinalizedAudio && source.session.retention.audioDeletedAt == nil {
            let call = try await self.callVideo(of: source.session, in: source.directory)
            return try await MeetingAudioExporter.export(
                of: source.session,
                from: source.directory,
                into: folder,
                window: try call ?? self.windowMovie(in: source.directory),
                copyItem: copyItem,
                validatePublication: check
            )
        }
        let movie = try self.movie(in: source.directory)
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        let staging = folder.appendingPathComponent(".screen-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let ready = staging.appendingPathComponent("recording.mov")
        try copyItem(movie, ready)
        guard MeetingWindowMovie.isRegular(ready) else { throw CocoaError(.fileReadCorruptFile) }
        // A meeting can retain its silent window video after audio deletion. Check the
        // staged copy itself so a replaced or muxed movie cannot reintroduce sound.
        if source.session.isScreenRecording != true {
            let tracks = try await self.asset(at: ready).load(.tracks)
            guard tracks.count == 1, tracks.first?.mediaType == .video else { throw CocoaError(.fileReadNoPermission) }
        }
        let name = MeetingAudioExporter.sanitizedExportName(source.session.displayTitle)
        var number = 1
        while true {
            try check()
            let file = number == 1 ? name + ".mov" : name + " (\(number)).mov"
            let output = folder.appendingPathComponent(file)
            do {
                try manager.moveItem(at: ready, to: output)
                return output
            } catch CocoaError.fileWriteFileExists { number += 1 }
        }
    }
}
#endif
