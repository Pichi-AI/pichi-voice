@preconcurrency import AVFoundation
import Combine
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingVideoPlaybackTests: XCTestCase {
    private typealias Source = MeetingVideoPlaybackSource
    private var folder: URL!

    private struct Recording {
        let store: MeetingSessionStore
        let session: MeetingSession
        let directory: URL
    }

    override func setUp() async throws {
        try await super.setUp()
        self.folder = PichiMeetingUIFixtures.temporaryDirectory("MeetingVideoPlaybackTests")
    }

    override func tearDown() async throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    private func recording(sound: [Range<Int>]) async throws -> Recording {
        let store = MeetingSessionStore(rootDirectory: self.folder.appendingPathComponent(UUID().uuidString))
        var session = MeetingSession(
            configuration: .init(
                mode: .inRoom,
                title: "Synthetic",
                microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"),
                audioStorageMode: .retainedFiles
            ),
            timebase: PichiMeetingUIFixtures.timebase
        )
        session.profileOwnership = .guest
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        let track = MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "synthetic",
            sourceDisplayName: "Synthetic",
            format: nil,
            timebase: PichiMeetingUIFixtures.timebase,
            health: .waiting,
            chunks: []
        )
        let writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: directory, chunkDuration: 60, eventHandler: { _ in })
        for second in sound.joined() {
            let sample = try MeetingCapturePCMConverter.sampleBuffer(
                buffer: PichiMeetingUIFixtures.quietBuffer(seconds: 1),
                presentationTime: CMTime(value: CMTimeValue(second), timescale: 1)
            )
            let written = expectation(description: "Second \(second) is written")
            XCTAssertTrue(writer.enqueue(sample, onConsumed: { written.fulfill() }))
            await fulfillment(of: [written], timeout: 10)
        }
        session.audioTracks = [await writer.stop()]
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        try await store.save(session)
        return Recording(store: store, session: session, directory: directory)
    }

    private func started(_ playback: MeetingSegmentPlayback, _ play: () -> Void) async throws -> AVPlayer {
        let started = expectation(description: "The sound plays")
        let observation = playback.progress.$isPlaying.first { $0 }.sink { _ in started.fulfill() }
        defer { observation.cancel() }
        play()
        await fulfillment(of: [started], timeout: 10)
        return try XCTUnwrap(playback.player)
    }

    private func pausedVideo(of recording: Recording, in playback: MeetingSegmentPlayback) async throws -> AVPlayer {
        let player = try await self.started(playback) { playback.playWindowVideo(in: recording.session, places: []) }
        XCTAssertTrue(playback.setPaused(true))
        return player
    }

    private func reach(_ second: Double, in player: AVPlayer) async {
        let reached = expectation(description: "The player is at \(second)")
        reached.assertForOverFulfill = false
        let observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { time in
            if time.seconds >= second - 0.02 { reached.fulfill() }
        }
        await fulfillment(of: [reached], timeout: 10)
        player.removeTimeObserver(observer)
    }

    private func tracks(_ type: AVMediaType, of player: AVPlayer) async throws -> [AVAssetTrack] {
        try await XCTUnwrap(player.currentItem).asset.loadTracks(withMediaType: type)
    }

    private func assertPicture(_ picture: Int, at second: Double, in player: AVPlayer, line: UInt = #line) async throws {
        let brightness = try await MeetingVideoFixture.brightness(of: XCTUnwrap(player.currentItem).asset, at: second)
        XCTAssertEqual(brightness, MeetingVideoFixture.brightness(picture), accuracy: 10, "\(second)", line: line)
    }

    private func brightness(givenBy output: AVPlayerItemVideoOutput, at second: Double) async throws -> Int {
        let given = expectation(description: "The player gives a picture at \(second)")
        var picture: CVPixelBuffer?
        let observation = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect().sink { _ in
            guard picture == nil else { return }
            picture = output.copyPixelBuffer(forItemTime: CMTime(seconds: second, preferredTimescale: 600), itemTimeForDisplay: nil)
            if picture != nil { given.fulfill() }
        }
        defer { observation.cancel() }
        await fulfillment(of: [given], timeout: 10)
        let pixels = try XCTUnwrap(picture)
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        return Int(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).load(as: UInt8.self))
    }

    private func damageThirdPicture(of video: URL, isClosed: Bool) async throws {
        var data = try Data(contentsOf: video)
        if isClosed {
            let asset = AVURLAsset(url: video)
            defer { withExtendedLifetime(asset) {} }
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let time = CMTime(seconds: 2.5, preferredTimescale: 600)
            let place = try XCTUnwrap(tracks.first?.makeSampleCursor(presentationTimeStamp: time)).currentSampleStorageRange
            guard place.offset > 0, place.length > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let bytes = Int(place.offset)..<Int(place.offset + place.length)
            data.replaceSubrange(bytes, with: Data(repeating: 0xFF, count: bytes.count))
        } else {
            let pictures = try XCTUnwrap(data.range(of: Data("mdat".utf8), options: .backwards)).upperBound
            data = data.prefix(pictures + (data.count - pictures) / 4)
        }
        try data.write(to: video)
        let shown = try? await MeetingVideoFixture.brightness(of: AVURLAsset(url: video), at: 2.5)
        XCTAssertGreaterThan(abs((shown ?? 0) - MeetingVideoFixture.brightness(2)), 10, "The picture is damaged, closed: \(isClosed)")
    }

    func testPauseOfTheRecordingLeavesPictureAndSoundTogether() async throws {
        let recording = try await self.recording(sound: [0..<4, 8..<12])
        try await MeetingVideoFixture.write(
            in: recording.directory,
            hostSeconds: 0,
            pictures: [0, 2, 8, 10],
            pauses: [4],
            length: 12
        )
        let playback = MeetingSegmentPlayback(store: recording.store)
        defer { playback.stop() }
        let player = try await self.pausedVideo(of: recording, in: playback)
        XCTAssertEqual(playback.windowVideo, .completed)
        for (second, picture) in [(1.0, 0), (3, 1), (5, 2), (7, 3)] {
            try await self.assertPicture(picture, at: second, in: player)
        }

        playback.seek(to: 9)
        await self.reach(5, in: player)
        XCTAssertEqual(player.currentTime().seconds, 5, accuracy: 0.05, "The pause is passed over")
        XCTAssertEqual(try XCTUnwrap(playback.position), 9, accuracy: 0.05)
        try await self.assertPicture(2, at: player.currentTime().seconds, in: player)
    }

    func testPauseOfTheRecordingAndAStillPictureOfAnUnclosedFileKeepTheirPlaces() async throws {
        let recording = try await self.recording(sound: [0..<6, 9..<13])
        try await MeetingVideoFixture.write(
            in: recording.directory,
            hostSeconds: 0,
            pictures: [0, 1, 4, 5, 9, 10],
            pauses: [2, 6],
            length: 11,
            isClosed: false
        )
        let playback = MeetingSegmentPlayback(store: recording.store)
        defer { playback.stop() }
        let player = try await self.pausedVideo(of: recording, in: playback)
        XCTAssertEqual(playback.windowVideo, .interrupted)
        for (second, picture) in [(0.5, 0), (3.9, 1), (4.5, 2), (5.9, 3), (6.1, 4), (7.5, 5), (9.9, 5)] {
            try await self.assertPicture(picture, at: second, in: player)
        }
        playback.seek(to: 9.5)
        await self.reach(6.5, in: player)
        XCTAssertEqual(player.currentTime().seconds, 6.5, accuracy: 0.05, "The pause is passed over")
    }

    func testLastPictureStaysWhileOnlyTheVideoIsInterrupted() async throws {
        for (isClosed, hasIndex) in [(true, true), (true, false), (false, false), (false, true)] {
            let recording = try await self.recording(sound: [0..<9])
            try await MeetingVideoFixture.write(
                in: recording.directory,
                hostSeconds: 1,
                pictures: [0, 1, 6],
                pauses: [2],
                length: 7,
                isClosed: isClosed,
                hasIndex: hasIndex
            )
            let playback = MeetingSegmentPlayback(store: recording.store)
            defer { playback.stop() }
            let player = try await self.pausedVideo(of: recording, in: playback)
            XCTAssertEqual(playback.windowVideo, isClosed ? .completed : .interrupted)
            XCTAssertEqual(playback.progress.duration, 9, accuracy: 0.05)
            for (second, picture) in [(1.5, 0), (2.5, 1), (5, 1), (7.5, 2)] {
                try await self.assertPicture(picture, at: second, in: player)
            }
            let video = try await self.tracks(.video, of: player), sound = try await self.tracks(.audio, of: player)
            let (pictures, shown) = try await XCTUnwrap(video.first).load(.segments, .timeRange)
            XCTAssertEqual(shown.end.seconds, isClosed ? 8 : 9, accuracy: 0.05, "Without an end the last picture stays with the sound")
            XCTAssertTrue(
                pictures.allSatisfy { !$0.isEmpty || $0.timeMapping.target.end.seconds < 1.01 },
                "Nothing is empty after the first picture, closed: \(isClosed)"
            )
            let heard = try await XCTUnwrap(sound.first).load(.segments)
            XCTAssertFalse(heard.contains { $0.isEmpty })

            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ])
            try XCTUnwrap(player.currentItem).add(output)
            playback.seek(to: 5)
            await self.reach(5, in: player)
            let given = try await self.brightness(givenBy: output, at: 5)
            XCTAssertEqual(given, MeetingVideoFixture.brightness(1), accuracy: 10, "The player shows it too, closed: \(isClosed)")
        }
    }

    func testReadablePartOfAnUnclosedFileIsShownAndTheFileStaysAsItIs() async throws {
        for (isTorn, pictures) in [(false, [0, 1, 2, 3]), (true, [0, 1])] {
            let recording = try await self.recording(sound: [0..<6])
            try await MeetingVideoFixture.write(in: recording.directory, hostSeconds: 1, isClosed: false)
            let files = [Source.callVideo(in: recording.directory), Source.callTimeline(in: recording.directory)]
            if isTorn {
                let whole = try Data(contentsOf: files[0])
                let lastFragment = try XCTUnwrap(whole.range(of: Data("moof".utf8), options: .backwards)).lowerBound
                try whole.prefix(lastFragment + 20).write(to: files[0])
            }
            let before = try files.map { try Data(contentsOf: $0) }
            let playback = MeetingSegmentPlayback(store: recording.store)
            defer { playback.stop() }
            let player = try await self.pausedVideo(of: recording, in: playback)
            XCTAssertEqual(playback.windowVideo, .interrupted)
            for picture in pictures {
                try await self.assertPicture(picture, at: Double(picture) + 1.5, in: player)
            }
            let video = try await self.tracks(.video, of: player)
            let range = try await XCTUnwrap(video.first).load(.timeRange)
            XCTAssertEqual(range.end.seconds, 6, accuracy: 0.05)
            try await self.assertPicture(pictures.count - 1, at: 5.9, in: player)
            XCTAssertEqual(playback.progress.duration, 6, accuracy: 0.05)
            playback.stop()
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        }
    }

    func testClickedWordBringsPictureAndSoundToItsMoment() async throws {
        let store = MeetingSessionStore(rootDirectory: self.folder)
        let session = try await MeetingWholeRecordingTests.recording(in: store)
        let directory = try await store.sessionDirectory(for: session.id)
        try await MeetingVideoFixture.write(in: directory, hostSeconds: 2, pictures: [0, 3, 6], length: 9)
        let words = Array(session.transcriptSegments[0..<8])
        let paragraph = MeetingTranscriptExporter.DisplayParagraph(segments: words)
        let places = MeetingSpokenWords.places(of: [paragraph], withEnds: true)
        let playback = MeetingSegmentPlayback(store: store, soundStart: { _, _, start, _ in start })
        defer { playback.stop() }
        var opened: AVPlayer?
        for (word, picture) in [(3, 0), (6, 1)] {
            let start = MeetingSegmentPlaybackPlan.start(of: words[word], after: words[word - 1])
            let player = try await self.started(playback) {
                playback.play(session: session, trackID: words[word].sourceTrackID, places: places, from: start, in: paragraph.id)
            }
            await self.reach(start.position, in: player)
            XCTAssertTrue(playback.setPaused(true))
            let now = player.currentTime().seconds
            XCTAssertEqual(now, start.position, accuracy: 1)
            XCTAssertEqual(try XCTUnwrap(playback.position), now, accuracy: 0.1)
            XCTAssertEqual(playback.windowVideo, .completed)
            let sound = try await self.tracks(.audio, of: player)
            XCTAssertEqual(sound.count, 2)
            try await self.assertPicture(picture, at: now, in: player)
            if let opened { XCTAssertTrue(opened === player, "The next word needs no loading") }
            opened = player
        }
    }

    func testDamagedVideoLeavesTheSoundWithAMessage() async throws {
        let recording = try await self.recording(sound: [0..<3])
        let playback = MeetingSegmentPlayback(store: recording.store)
        defer { playback.stop() }
        let before = await playback.hasWindowVideo(in: recording.session)
        XCTAssertFalse(before)
        let soundOnly = try await self.pausedVideo(of: recording, in: playback)
        XCTAssertNil(playback.windowVideo, "A meeting without video has no message")
        let nothing = try await self.tracks(.video, of: soundOnly)
        XCTAssertTrue(nothing.isEmpty)
        playback.stop()

        try await MeetingVideoFixture.write(in: recording.directory, hostSeconds: 0, length: 4)
        let intact = try await self.pausedVideo(of: recording, in: playback)
        XCTAssertEqual(playback.windowVideo, .completed)
        try await self.assertPicture(1, at: 1.5, in: intact)
        playback.stop()

        let times = try String(contentsOf: Source.callTimeline(in: recording.directory), encoding: .utf8)
        let spoiled = [
            "not json",
            String(times.prefix(times.count / 2)),
            times.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
        ]
        for (index, text) in (spoiled + [times]).enumerated() {
            try MeetingVideoFixture.writeTimeline(text, in: recording.directory)
            if index == spoiled.count {
                try Data("synthetic video".utf8).write(to: Source.callVideo(in: recording.directory))
            }
            let available = await playback.hasWindowVideo(in: recording.session)
            XCTAssertTrue(available, "\(index)")
            let player = try await self.pausedVideo(of: recording, in: playback)
            XCTAssertEqual(playback.windowVideo, .unavailable, "\(index)")
            XCTAssertNil(playback.errorMessage, "\(index)")
            let sound = try await self.tracks(.audio, of: player), video = try await self.tracks(.video, of: player)
            XCTAssertEqual(sound.count, 1, "\(index)")
            XCTAssertTrue(video.isEmpty, "\(index)")
            playback.stop()
        }
    }

    func testTimesThatDoNotFitThePicturesLeaveTheSoundWithAMessage() async throws {
        let recording = try await self.recording(sound: [0..<5])
        try await MeetingVideoFixture.write(in: recording.directory, hostSeconds: 0, isClosed: false)
        let times = try String(contentsOf: Source.callTimeline(in: recording.directory), encoding: .utf8)
        let early = times.replacingOccurrences(of: #""at":180000"#, with: #""at":90000"#)
        XCTAssertNotEqual(early, times)
        try MeetingVideoFixture.writeTimeline(early, in: recording.directory)
        let playback = MeetingSegmentPlayback(store: recording.store)
        defer { playback.stop() }
        let player = try await self.pausedVideo(of: recording, in: playback)
        XCTAssertEqual(playback.windowVideo, .unavailable)
        XCTAssertNil(playback.errorMessage)
        XCTAssertEqual(playback.progress.duration, 5, accuracy: 0.05)
        let sound = try await self.tracks(.audio, of: player), video = try await self.tracks(.video, of: player)
        XCTAssertEqual(sound.count, 1)
        XCTAssertTrue(video.isEmpty)
    }

    func testDamagedPictureDoesNotStopTheSound() async throws {
        for isClosed in [true, false] {
            let recording = try await self.recording(sound: [0..<5])
            try await MeetingVideoFixture.write(in: recording.directory, hostSeconds: 0, isClosed: isClosed)
            try await self.damageThirdPicture(of: Source.callVideo(in: recording.directory), isClosed: isClosed)
            let playback = MeetingSegmentPlayback(store: recording.store)
            defer { playback.stop() }
            let player = try await self.pausedVideo(of: recording, in: playback)
            XCTAssertEqual(playback.windowVideo, isClosed ? .completed : .interrupted)
            let item = try XCTUnwrap(player.currentItem)

            playback.seek(to: 1.5)
            XCTAssertTrue(playback.setPaused(false), "closed: \(isClosed)")
            let stopped = expectation(description: "The sound ends, fails or pauses, closed: \(isClosed)")
            let observation = playback.progress.$isPlaying.first { !$0 }.sink { _ in stopped.fulfill() }
            defer { observation.cancel() }
            await fulfillment(of: [stopped], timeout: 15)
            let outcome = "closed: \(isClosed), at \(item.currentTime().seconds), error: \(String(describing: item.error))"
            XCTAssertNil(playback.errorMessage, outcome)
            XCTAssertTrue(playback.hasEnded, outcome)
            XCTAssertTrue(playback.player === player, outcome)
            XCTAssertEqual(item.currentTime().seconds, 5, accuracy: 0.1, outcome)
        }
    }

    func testVideoThatBeganBeforeTheSoundIsShownFromTheFirstSound() async throws {
        let recording = try await self.recording(sound: [10..<14])
        try await MeetingVideoFixture.write(in: recording.directory, hostSeconds: 8.5)
        let playback = MeetingSegmentPlayback(store: recording.store)
        defer { playback.stop() }
        let player = try await self.pausedVideo(of: recording, in: playback)
        XCTAssertEqual(playback.windowVideo, .completed)
        for (second, picture) in [(0.25, 1), (1, 2), (2, 3)] {
            try await self.assertPicture(picture, at: second, in: player)
        }
        let video = try await self.tracks(.video, of: player)
        let range = try await XCTUnwrap(video.first).load(.timeRange)
        XCTAssertEqual(range.end.seconds, 2.5, accuracy: 0.05)
    }
}
