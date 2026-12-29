import Darwin
import Foundation

/// Which picture a finished meeting has and where it stands in the meeting's time. Only this type chooses between
/// `tracks/window.mov`, whose source the user picked, and the call video in `tracks/video.mp4`.
nonisolated struct MeetingVideoPlaybackSource: Equatable, Sendable {
    enum Found: Equatable, Sendable {
        case absent
        /// There is a call video, but its place in the meeting cannot be read. Or there is none, and the window video
        /// left its times without a movie.
        case damaged
        case video(MeetingVideoPlaybackSource)
    }

    let url: URL
    /// The meeting's second at which the file's second 0 stands. Negative when the picture began before the sound.
    let startSeconds: Double
    /// Nil when the file was never closed. The picture then lasts as long as the file.
    let endSeconds: Double?
    let status: MeetingWindowMovie.Status

    private struct Timeline: Decodable {
        struct Event: Decodable {
            let kind: String
            let at: Int64
        }

        let version: Int
        let timescale: Int32
        let origin: Int64
        let events: [Event]
    }

    /// An hour of call video takes about 100 KB of times.
    private static let maximumTimelineBytes: Int64 = 8 * 1024 * 1024
    /// Farther from the meeting than this the times are damaged, and too large for media time as well.
    private static let maximumSeconds = 7.0 * 86_400

    static func callVideo(in directory: URL) -> URL { directory.appendingPathComponent("tracks/video.mp4") }
    static func callTimeline(in directory: URL) -> URL { directory.appendingPathComponent("tracks/video.json") }

    @concurrent
    static func find(in session: MeetingSession, directory: URL) async -> Found {
        if let window = self.window(in: directory) { return .video(window) }
        guard self.hasCallVideo(in: directory) else {
            return MeetingWindowMovie.read(in: directory) == nil ? .absent : .damaged
        }
        let url = self.callVideo(in: directory), timeline = self.callTimeline(in: directory)
        guard MeetingWindowMovie.isRegular(url),
              MeetingWindowMovie.isRegular(timeline, maximumSize: self.maximumTimelineBytes),
              let data = try? Data(contentsOf: timeline),
              let times = try? JSONDecoder().decode(Timeline.self, from: data),
              let source = self.place(url, times, origin: MeetingAnalysisManifest.presentationOrigin(of: session))
        else { return .damaged }
        return .video(source)
    }

    /// Whether there is a window movie with its times or any call video, even a damaged one. Times of a window video
    /// without its movie do not count, although `find` calls them damaged.
    static func exists(in directory: URL) -> Bool {
        self.window(in: directory) != nil || self.hasCallVideo(in: directory)
    }

    /// The only video that `deleteCallVideo` removes. A damaged or empty file counts, so that it can be deleted too.
    static func hasCallVideo(in directory: URL) -> Bool {
        guard MeetingWindowMovie.tracksAreLocal(in: directory),
              let values = try? self.callVideo(in: directory).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink == false
    }

    private static func window(in directory: URL) -> Self? {
        let url = MeetingWindowMovie.url(in: directory)
        guard let record = MeetingWindowMovie.read(in: directory), MeetingWindowMovie.isRegular(url) else { return nil }
        return Self(
            url: url,
            startSeconds: record.startSeconds,
            endSeconds: record.endSeconds,
            status: record.status == .recording ? .interrupted : record.status
        )
    }

    private static func place(_ url: URL, _ times: Timeline, origin: Double) -> Self? {
        guard times.version == 1, times.timescale > 0 else { return nil }
        let scale = Double(times.timescale), first = Double(times.origin)
        let start = first / scale - origin
        guard abs(start) <= self.maximumSeconds else { return nil }
        guard let last = times.events.last, last.kind == "end" else {
            return Self(url: url, startSeconds: start, endSeconds: nil, status: .interrupted)
        }
        let length = (Double(last.at) - first) / scale
        guard length > 0, length <= self.maximumSeconds else { return nil }
        return Self(url: url, startSeconds: start, endSeconds: start + length, status: .completed)
    }

    /// Removes the call video and its times and nothing else. While the meeting is played, exported or its video is
    /// still being written, this throws and leaves both files. Repeating it is safe.
    @concurrent
    static func deleteCallVideo(of session: MeetingSession, profile: PrivateProfileSnapshot,
                                store: any MeetingSessionStoring = MeetingSessionStore.shared) async throws {
        @Sendable func check() throws {
            try Task.checkCancellation()
            guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile) else { throw CancellationError() }
        }
        try check()
        guard let directory = try await store.existingSessionDirectory(for: session.id, expectedOwnership: session.profileOwnership ?? .guest)
        else { throw CocoaError(.fileNoSuchFile) }
        try MeetingAudioReading.whileIdle(session.id) {
            try check()
            try self.removeCallVideo(in: directory)
        }
    }

    /// Holds the folders open through both unlinks, so a link put in their place leads nowhere else.
    private static func removeCallVideo(in directory: URL) throws {
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let folderFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let meeting = open(directory.path, folderFlags)
        guard meeting >= 0 else { throw failure() }
        defer { close(meeting) }
        let tracks = openat(meeting, "tracks", folderFlags)
        guard tracks >= 0 else {
            if errno == ENOENT { return }
            throw failure()
        }
        defer { close(tracks) }
        let movie = self.callVideo(in: directory).lastPathComponent
        let video = openat(tracks, movie, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if video >= 0 {
            defer { close(video) }
            // The recorder keeps the file locked until it is closed.
            guard flock(video, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            guard unlinkat(tracks, movie, 0) == 0 else { throw failure() }
        } else if errno != ENOENT {
            throw failure()
        }
        // Last, so that a failure here leaves times without a video, which is no video.
        guard unlinkat(tracks, self.callTimeline(in: directory).lastPathComponent, 0) == 0 || errno == ENOENT else { throw failure() }
    }
}
