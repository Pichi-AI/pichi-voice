@preconcurrency import AVFoundation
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

    /// Some frames in a row. `start` counts from the file's second 0.
    struct Fragment: Equatable, Sendable {
        let start: CMTime
        let frames: Int
    }

    let url: URL
    /// The meeting's second at which the file's second 0 stands. Negative when the picture began before the sound.
    let startSeconds: Double
    /// Nil when the file was never closed.
    let endSeconds: Double?
    let status: MeetingWindowMovie.Status
    /// Of the call video. A file with an `end` needs them too: its index is written after the `end` and can be missing.
    var fragments: [Fragment] = []
    /// The last picture of the call video stays until this second: its end, or the end of the sound when nothing says it.
    var shownUntil: Double?

    private struct Timeline: Decodable {
        struct Event: Decodable {
            let kind: String
            let at: Int64
            let frames: Int?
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
              let source = self.place(url, times, in: session)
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

    private static func place(_ url: URL, _ times: Timeline, in session: MeetingSession) -> Self? {
        guard times.version == 1, times.timescale > 0 else { return nil }
        let origin = MeetingAnalysisManifest.presentationOrigin(of: session)
        let scale = Double(times.timescale), first = Double(times.origin)
        let start = first / scale - origin
        guard abs(start) <= self.maximumSeconds else { return nil }
        guard let last = times.events.last, last.kind == "end" else {
            guard let fragments = try? self.fragments(of: times) else { return nil }
            return Self(
                url: url,
                startSeconds: start,
                endSeconds: nil,
                status: .interrupted,
                fragments: fragments,
                shownUntil: session.audioTracks.flatMap(\.chunks).map { $0.presentationEnd.seconds - origin }.max()
            )
        }
        let length = (Double(last.at) - first) / scale
        guard length > 0, length <= self.maximumSeconds else { return nil }
        return Self(
            url: url,
            startSeconds: start,
            endSeconds: start + length,
            status: .completed,
            fragments: (try? self.fragments(of: times)) ?? [],
            shownUntil: start + length
        )
    }

    private static func fragments(of times: Timeline) throws -> [Fragment] {
        var fragments: [Fragment] = []
        for event in times.events where event.kind == "fragment" {
            let seconds = (Double(event.at) - Double(times.origin)) / Double(times.timescale)
            guard let frames = event.frames, frames > 0, seconds >= 0, seconds <= self.maximumSeconds else { throw CocoaError(.fileReadCorruptFile) }
            let start = CMTime(value: event.at - times.origin, timescale: times.timescale)
            guard fragments.last.map({ $0.start < start }) ?? (start == .zero) else { throw CocoaError(.fileReadCorruptFile) }
            fragments.append(.init(start: start, frames: frames))
        }
        return fragments
    }

    /// The pictures at their own times. AVFoundation ignores the start time of a fragment (`tfdt`) and shows it right
    /// after the one before, so in a file without an index everything after a still or interrupted picture comes too
    /// early. Here the last picture before such a place stays until the next fragment, and the last one of the file until
    /// `shownUntil`. A file that is right already is returned as it is. The file is only read.
    @concurrent
    func pictures() async throws -> AVAsset {
        let file = AVURLAsset(url: self.url)
        defer { withExtendedLifetime(file) {} }
        guard self.shownUntil != nil || self.fragments.count > 1 else { return file }
        guard let track = try await file.loadTracks(withMediaType: .video).first,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder(),
              let lastPicture = track.makeSampleCursorAtLastSampleInDecodeOrder()?.presentationTimeStamp
        else { throw CocoaError(.fileReadCorruptFile) }
        let range = try await track.load(.timeRange)
        var segments: [AVCompositionTrackSegment] = []
        var from = range.start, place = CMTime.zero
        func add(until end: CMTime, at next: CMTime) {
            guard end > from else { return }
            segments.append(.init(
                url: self.url,
                trackID: track.trackID,
                sourceTimeRange: CMTimeRange(start: from, end: end),
                targetTimeRange: CMTimeRange(start: place, end: next)
            ))
            from = end
            place = next
        }
        for (fragment, next) in zip(self.fragments, self.fragments.dropFirst()) {
            try Task.checkCancellation()
            // The end of the file can be torn off, and its times are still listed.
            guard cursor.stepInDecodeOrder(byCount: Int64(fragment.frames) - 1) == fragment.frames - 1 else { break }
            let last = cursor.presentationTimeStamp
            guard cursor.stepInDecodeOrder(byCount: 1) == 1 else { break }
            let end = cursor.presentationTimeStamp
            guard next.start != place + (end - from) else { continue }
            guard next.start > place + (last - from) else {
                if self.endSeconds != nil { return file }
                throw CocoaError(.fileReadCorruptFile)
            }
            add(until: last, at: place + (last - from))
            add(until: end, at: next.start)
        }
        let held = CMTime(seconds: (self.shownUntil ?? self.startSeconds) - self.startSeconds, preferredTimescale: 90_000)
        let length = max(place + (range.end - from), held)
        guard !segments.isEmpty || length > range.duration else { return file }
        add(until: lastPicture, at: place + (lastPicture - from))
        add(until: range.end, at: length)
        let composition = AVMutableComposition()
        guard let pictures = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw CocoaError(.fileReadCorruptFile) }
        try pictures.validateSegments(segments)
        pictures.segments = segments
        guard let result = composition.copy() as? AVComposition else { throw CocoaError(.fileReadCorruptFile) }
        return result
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
