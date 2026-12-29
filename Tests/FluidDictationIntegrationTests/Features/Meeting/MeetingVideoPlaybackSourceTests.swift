@preconcurrency import AVFoundation
import Darwin
@testable import FluidVoice_Debug
import XCTest

@MainActor
final class MeetingVideoPlaybackSourceTests: XCTestCase {
    private typealias Source = MeetingVideoPlaybackSource
    private var folder: URL!

    override func setUp() async throws {
        try await super.setUp()
        self.folder = PichiMeetingUIFixtures.temporaryDirectory("MeetingVideoPlaybackSourceTests")
        try FileManager.default.createDirectory(at: self.folder.appendingPathComponent("tracks"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let folder { try FileManager.default.removeItem(at: folder) }
        try await super.tearDown()
    }

    private func meeting(startedAt hostSeconds: UInt64) -> MeetingSession {
        MeetingSession(
            configuration: .init(mode: .onlineCall, title: "Synthetic", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic")),
            timebase: .init(
                startedHostTime: hostSeconds * 24_000_000,
                machTimebaseNumerator: 125,
                machTimebaseDenominator: 3,
                firstPresentationTime: nil,
                recordingTimePolicy: .hostMonotonicV1
            )
        )
    }

    private func writeWindow(status: MeetingWindowMovie.Status = .completed) throws {
        try MeetingWindowMovie(startSeconds: 1, endSeconds: status == .recording ? nil : 3, status: status).save(in: self.folder)
        try Data("synthetic movie".utf8).write(to: MeetingWindowMovie.url(in: self.folder))
    }

    private func writeCallVideo(times: String) throws {
        try Data("synthetic video".utf8).write(to: Source.callVideo(in: self.folder))
        try MeetingVideoFixture.writeTimeline(times, in: self.folder)
    }

    private func found(in session: MeetingSession) async throws -> Source {
        let found = await Source.find(in: session, directory: self.folder)
        guard case let .video(source) = found else {
            XCTFail("\(found)")
            throw CocoaError(.fileReadCorruptFile)
        }
        return source
    }

    func testClosedVideoStandsAtTheSecondOfItsFirstPicture() async throws {
        try await MeetingVideoFixture.write(in: self.folder, hostSeconds: 5002.5, pictures: [0, 1, 6], pauses: [2], length: 7)
        let source = try await self.found(in: self.meeting(startedAt: 5000))
        XCTAssertEqual(source.url, Source.callVideo(in: self.folder))
        XCTAssertEqual(source.startSeconds, 2.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(source.endSeconds), 9.5, accuracy: 0.0001, "The pause is part of the video")
        XCTAssertEqual(source.status, .completed)

        let asset = AVURLAsset(url: source.url)
        let tracks = try await asset.load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
        for (second, picture) in [(0.5, 0), (1.5, 1), (4.0, 1), (6.5, 2)] {
            let brightness = try await MeetingVideoFixture.brightness(of: asset, at: second)
            XCTAssertEqual(brightness, MeetingVideoFixture.brightness(picture), accuracy: 10, "\(second)")
        }
    }

    func testVideoThatBeganBeforeTheSoundKeepsItsNegativeStart() async throws {
        try self.writeCallVideo(times: """
        {"version":1,"timescale":90000,"origin":449865000,"events":[
        {"at":449865000,"frames":10,"kind":"fragment"},
        {"at":450180000,"kind":"end"}
        ]}
        """)
        let source = try await self.found(in: self.meeting(startedAt: 5000))
        XCTAssertEqual(source.startSeconds, -1.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(source.endSeconds), 2, accuracy: 0.0001)
    }

    func testInterruptedVideoHasNoEndAndIsLeftAsItIs() async throws {
        try await MeetingVideoFixture.write(in: self.folder, hostSeconds: 5001, isClosed: false)
        let files = [Source.callVideo(in: self.folder), Source.callTimeline(in: self.folder)]
        let before = try files.map { try Data(contentsOf: $0) }
        let source = try await self.found(in: self.meeting(startedAt: 5000))
        XCTAssertEqual(source.startSeconds, 1, accuracy: 0.0001)
        XCTAssertNil(source.endSeconds)
        XCTAssertEqual(source.status, .interrupted)

        let asset = AVURLAsset(url: source.url)
        for (second, picture) in [(0.5, 0), (1.5, 1), (2.5, 2), (3.5, 3)] {
            let brightness = try await MeetingVideoFixture.brightness(of: asset, at: second)
            XCTAssertEqual(brightness, MeetingVideoFixture.brightness(picture), accuracy: 10, "\(second)")
        }
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        XCTAssertNotEqual(before[0][32..<36], Data("mdat".utf8), "The fixture has no index")
    }

    private func assertPictures(_ expected: [(second: Double, picture: Int)], of source: Source, lasting seconds: Double, line: UInt = #line) async throws {
        let pictures = try await source.pictures()
        let duration = try await pictures.load(.duration)
        XCTAssertEqual(duration.seconds, seconds, accuracy: 0.001, line: line)
        for (second, picture) in expected {
            let brightness = try await MeetingVideoFixture.brightness(of: pictures, at: second)
            XCTAssertEqual(brightness, MeetingVideoFixture.brightness(picture), accuracy: 10, "\(second)", line: line)
        }
    }

    private func meeting(startedAt hostSeconds: UInt64, soundUntil end: Int64) -> MeetingSession {
        var session = self.meeting(startedAt: hostSeconds)
        session.audioTracks = [.init(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "synthetic",
            sourceDisplayName: "Synthetic",
            format: nil,
            timebase: session.timebase,
            health: .waiting,
            chunks: [.init(
                id: UUID(),
                sequence: 0,
                relativeFilePath: "tracks/synthetic.caf",
                presentationStart: .init(value: Int64(hostSeconds), timescale: 1),
                presentationEnd: .init(value: Int64(hostSeconds) + end, timescale: 1),
                discontinuities: [],
                sha256: "synthetic",
                byteCount: 1,
                finalizationState: .finalized
            )]
        )]
        return session
    }

    func testPicturesWithoutAnIndexStandAtTheTimesOfTheirFragments() async throws {
        for isClosed in [false, true] {
            try await MeetingVideoFixture.write(
                in: self.folder,
                hostSeconds: 5001,
                pictures: [0, 1, 6, 7, 8.5, 14],
                pauses: [2, 9],
                length: 16,
                isClosed: isClosed,
                hasIndex: false
            )
            let source = try await self.found(in: self.meeting(startedAt: 5000))
            XCTAssertEqual(source.endSeconds, isClosed ? 17 : nil)
            XCTAssertEqual(source.fragments.map(\.start.seconds), [0, 6, 8.5, 14])
            XCTAssertEqual(source.fragments.map(\.frames), [2, 2, 1, 1])
            let expected = [(0.5, 0), (1.5, 1), (5.9, 1), (6.5, 2), (8, 3), (8.8, 4), (13.9, 4), (14.5, 5), (15.9, 5)]
            try await self.assertPictures(expected, of: source, lasting: 16)
        }
    }

    func testPicturesBetweenKeyPicturesStandAtTheirTimesToo() async throws {
        try await MeetingVideoFixture.write(
            in: self.folder,
            hostSeconds: 5001,
            pictures: [0, 1, 6, 7, 8.5, 14],
            pauses: [2, 9],
            length: 16,
            isClosed: false,
            keyInterval: 100
        )
        let source = try await self.found(in: self.meeting(startedAt: 5000, soundUntil: 20))
        let tracks = try await AVURLAsset(url: source.url).loadTracks(withMediaType: .video)
        let cursor = try XCTUnwrap(tracks.first?.makeSampleCursorAtFirstSampleInDecodeOrder())
        XCTAssertTrue(cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue)
        while cursor.stepInDecodeOrder(byCount: 1) == 1 {
            XCTAssertFalse(cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue, "The fixture has one key picture")
        }
        let expected = [(18.0, 5), (0.5, 0), (5.9, 1), (6.5, 2), (1.5, 1), (8, 3), (13.9, 4), (14.5, 5), (8.8, 4)]
        try await self.assertPictures(expected, of: source, lasting: 19)
    }

    func testLastPictureStaysUntilTheSoundEndsWhenNothingSaysWhereTheVideoEnds() async throws {
        for hasIndex in [false, true] {
            try await MeetingVideoFixture.write(
                in: self.folder,
                hostSeconds: 5001,
                pictures: [0, 1, 6],
                pauses: [2],
                length: 7,
                isClosed: false,
                hasIndex: hasIndex
            )
            let longer = try await self.found(in: self.meeting(startedAt: 5000, soundUntil: 13))
            try await self.assertPictures([(1.5, 1), (5.9, 1), (6.5, 2), (11.9, 2)], of: longer, lasting: 12)
            let shorter = try await self.found(in: self.meeting(startedAt: 5000, soundUntil: 5))
            try await self.assertPictures([(5.9, 1), (6.5, 2)], of: shorter, lasting: 7)
        }
    }

    func testLastPictureStaysUntilTheEndWhenTheFileWithoutAnIndexIsShorter() async throws {
        let cases: [(pictures: [Double], pauses: [Double], expected: [(second: Double, picture: Int)])] = [
            ([0, 1, 6], [2, 6.5], [(1.5, 1), (5.9, 1), (6.2, 2), (8.9, 2)]),
            ([0], [1], [(0.5, 0), (8.9, 0)]),
        ]
        for (pictures, pauses, expected) in cases {
            try await MeetingVideoFixture.write(in: self.folder, hostSeconds: 5001, pictures: pictures, pauses: pauses, length: 9, hasIndex: false)
            let source = try await self.found(in: self.meeting(startedAt: 5000, soundUntil: 20))
            XCTAssertEqual(source.endSeconds, 10)
            try await self.assertPictures(expected, of: source, lasting: 9)
        }
    }

    func testFileWithAnIndexIsReadAsItIs() async throws {
        for isClosed in [true, false] {
            try await MeetingVideoFixture.write(
                in: self.folder,
                hostSeconds: 5001,
                pictures: [0, 1, 6],
                pauses: [2],
                length: 7,
                isClosed: isClosed,
                hasIndex: true
            )
            let source = try await self.found(in: self.meeting(startedAt: 5000))
            XCTAssertEqual(source.endSeconds, isClosed ? 8 : nil)
            XCTAssertEqual(source.fragments.count, 2)
            let pictures = try await source.pictures()
            XCTAssertTrue(pictures is AVURLAsset)
            try await self.assertPictures([(1.5, 1), (5.9, 1), (6.5, 2)], of: source, lasting: 7)
        }
    }

    func testTornEndIsCutAndTheLastWholePictureStays() async throws {
        let video = Source.callVideo(in: self.folder)
        for tear in ["cut header", "zeros instead of the header"] {
            try await MeetingVideoFixture.write(in: self.folder, hostSeconds: 5001, pictures: [0, 1, 6, 7, 8.5], pauses: [2], length: 9, isClosed: false)
            var data = try Data(contentsOf: video)
            let last = try XCTUnwrap(data.range(of: Data("moof".utf8), options: .backwards)).lowerBound - 4
            if tear == "cut header" {
                data = data.prefix(last + 24)
            } else {
                let frames = try XCTUnwrap(data.range(of: Data("mdat".utf8), options: .backwards)).upperBound
                XCTAssertLessThan(frames, data.count)
                data.resetBytes(in: last..<frames)
            }
            try data.write(to: video)
            let source = try await self.found(in: self.meeting(startedAt: 5000, soundUntil: 11))
            XCTAssertEqual(source.fragments.count, 3, tear)
            try await self.assertPictures([(1.5, 1), (5.9, 1), (6.5, 2), (8, 3), (9.9, 3)], of: source, lasting: 10)
        }
    }

    func testPicturesWhoseTimesWereNotWrittenYetFollowTheLastKnownOnes() async throws {
        try await MeetingVideoFixture.write(in: self.folder, hostSeconds: 5001, pictures: [0, 1, 6, 8], pauses: [2], length: 9, isClosed: false)
        let timeline = Source.callTimeline(in: self.folder)
        let times = try String(contentsOf: timeline, encoding: .utf8)
        let behind = times.replacingOccurrences(of: #",\n[^\n]*\n\]\}$"#, with: "\n]}", options: .regularExpression)
        XCTAssertNotEqual(behind, times)
        try MeetingVideoFixture.writeTimeline(behind, in: self.folder)
        let source = try await self.found(in: self.meeting(startedAt: 5000))
        XCTAssertEqual(source.fragments.map(\.start.seconds), [0, 6])
        try await self.assertPictures([(1.5, 1), (5.9, 1), (7.5, 2), (8.5, 3)], of: source, lasting: 9)
    }

    func testTimesThatDoNotFitThePicturesDamageOnlyAVideoWithoutAnEnd() async throws {
        let session = self.meeting(startedAt: 5000)
        for isClosed in [false, true] {
            try await MeetingVideoFixture.write(in: self.folder, hostSeconds: 5001, isClosed: isClosed, hasIndex: false)
            let times = try String(contentsOf: Source.callTimeline(in: self.folder), encoding: .utf8)
            let second = 5003 * 90_000
            let early = times.replacingOccurrences(of: #""at":\#(second)"#, with: #""at":\#(second - 90_000)"#)
            XCTAssertNotEqual(early, times)
            try MeetingVideoFixture.writeTimeline(early, in: self.folder)
            let source = try await self.found(in: session)
            XCTAssertEqual(source.fragments.map(\.start.seconds), [0, 1])
            if isClosed {
                try await self.assertPictures([(0.5, 0), (1.5, 1), (2.5, 2), (3.5, 3)], of: source, lasting: 4)
            } else {
                do {
                    _ = try await source.pictures()
                    XCTFail("The second fragment begins with the last picture of the first one")
                } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile) }
            }

            let unusable = times.replacingOccurrences(of: #""at":\#(second)"#, with: #""at":0"#)
            try MeetingVideoFixture.writeTimeline(unusable, in: self.folder)
            guard isClosed else {
                let found = await Source.find(in: session, directory: self.folder)
                XCTAssertEqual(found, .damaged)
                continue
            }
            let closed = try await self.found(in: session)
            XCTAssertEqual(closed.status, .completed)
            XCTAssertEqual(closed.fragments, [])
            try await self.assertPictures([(0.5, 0), (1.5, 1), (2.5, 2), (3.5, 3)], of: closed, lasting: 4)
        }
    }

    func testTimesOfManyHoursAreRead() async throws {
        let events = (0..<18_000).map { #"{"at":\#(450_000_000 + $0 * 180_000),"frames":10,"kind":"fragment"}"# }
        try self.writeCallVideo(times: #"{"version":1,"timescale":90000,"origin":450000000,"events":["#
            + events.joined(separator: ",\n") + #",{"at":3690000000,"kind":"end"}]}"#)
        let source = try await self.found(in: self.meeting(startedAt: 5000))
        XCTAssertEqual(try XCTUnwrap(source.endSeconds), 36_000, accuracy: 0.0001)
    }

    func testWindowMovieIsPreferredAndMissingVideoIsAbsent() async throws {
        let session = self.meeting(startedAt: 5000)
        let nothing = await Source.find(in: session, directory: self.folder)
        XCTAssertEqual(nothing, .absent)
        XCTAssertFalse(Source.exists(in: self.folder))

        try self.writeCallVideo(times: #"{"version":1,"timescale":1,"origin":5004,"events":[]}"#)
        XCTAssertTrue(Source.exists(in: self.folder))
        XCTAssertTrue(Source.hasCallVideo(in: self.folder))
        let call = try await self.found(in: session)
        XCTAssertEqual(call.startSeconds, 4, accuracy: 0.0001)

        try self.writeWindow()
        let window = try await self.found(in: session)
        XCTAssertEqual(window, Source(url: MeetingWindowMovie.url(in: self.folder), startSeconds: 1, endSeconds: 3, status: .completed))

        try FileManager.default.removeItem(at: Source.callVideo(in: self.folder))
        XCTAssertTrue(Source.exists(in: self.folder))
        XCTAssertFalse(Source.hasCallVideo(in: self.folder), "The window movie has no Delete button")
        try self.writeWindow(status: .recording)
        let interrupted = try await self.found(in: session)
        XCTAssertEqual(interrupted.status, .interrupted)
        XCTAssertNil(interrupted.endSeconds)
        try self.writeWindow(status: .windowChanged)
        let changed = try await self.found(in: session)
        XCTAssertEqual(changed, Source(url: MeetingWindowMovie.url(in: self.folder), startSeconds: 1, endSeconds: 3, status: .windowChanged))
    }

    func testUnusableWindowMovieDoesNotHideTheCallVideo() async throws {
        let session = self.meeting(startedAt: 5000), manager = FileManager.default
        let movie = MeetingWindowMovie.url(in: self.folder), index = MeetingWindowMovie.index(in: self.folder)
        let cases: [(name: String, spoil: () throws -> Void, withoutCall: Source.Found)] = [
            ("no times", { try manager.removeItem(at: index) }, .absent),
            ("unreadable times", { try Data("not json".utf8).write(to: index) }, .absent),
            ("no movie", { try manager.removeItem(at: movie) }, .damaged),
            ("empty movie", { try Data().write(to: movie) }, .damaged),
        ]
        for (name, spoil, withoutCall) in cases {
            try self.writeWindow()
            try spoil()
            try self.writeCallVideo(times: #"{"version":1,"timescale":1,"origin":5004,"events":[]}"#)
            let call = await Source.find(in: session, directory: self.folder)
            XCTAssertEqual(
                call,
                .video(Source(url: Source.callVideo(in: self.folder), startSeconds: 4, endSeconds: nil, status: .interrupted)),
                name
            )
            XCTAssertTrue(Source.exists(in: self.folder), name)

            try manager.removeItem(at: Source.callVideo(in: self.folder))
            let window = await Source.find(in: session, directory: self.folder)
            XCTAssertEqual(window, withoutCall, name)
            XCTAssertFalse(Source.exists(in: self.folder), name)
        }
    }

    func testUnreadableTimesAreADamagedVideo() async throws {
        let end = #"{"at":900,"kind":"end"}"#
        let cases = [
            "", "not json", "[]",
            #"{"version":1,"timescale":90,"origin":0,"events":[{"at":0,"frames":1,"ki"#,
            #"{"version":2,"timescale":90,"origin":0,"events":[\#(end)]}"#,
            #"{"timescale":90,"origin":0,"events":[\#(end)]}"#,
            #"{"version":1,"timescale":0,"origin":0,"events":[\#(end)]}"#,
            #"{"version":1,"timescale":-90,"origin":0,"events":[\#(end)]}"#,
            #"{"version":1,"timescale":99999999999,"origin":0,"events":[\#(end)]}"#,
            #"{"version":1,"timescale":90,"origin":1e400,"events":[\#(end)]}"#,
            #"{"version":1,"timescale":1,"origin":9223372036854775807,"events":[]}"#,
            #"{"version":1,"timescale":1,"origin":-9223372036854775808,"events":[{"at":9223372036854775807,"kind":"end"}]}"#,
            #"{"version":1,"timescale":90,"origin":0,"events":[{"at":9223372036854775807,"kind":"end"}]}"#,
            #"{"version":1,"timescale":90,"origin":900,"events":[\#(end)]}"#,
            #"{"version":1,"timescale":90,"origin":1800,"events":[\#(end)]}"#,
            #"{"version":1,"timescale":90,"origin":0,"events":[{"at":0,"kind":"fragment"}]}"#,
            #"{"version":1,"timescale":90,"origin":0,"events":[{"at":0,"frames":0,"kind":"fragment"}]}"#,
            #"{"version":1,"timescale":90,"origin":0,"events":[{"at":90,"frames":1,"kind":"fragment"}]}"#,
            #"{"version":1,"timescale":90,"origin":90,"events":[{"at":0,"frames":1,"kind":"fragment"}]}"#,
            #"{"version":1,"timescale":90,"origin":0,"events":[{"at":0,"frames":1,"kind":"fragment"},{"at":0,"frames":1,"kind":"fragment"}]}"#,
            #"{"version":1,"timescale":90,"origin":0,"events":[{"at":0,"frames":1,"kind":"fragment"},{"at":9223372036854775807,"frames":1,"kind":"fragment"}]}"#,
        ]
        for times in cases {
            try self.writeCallVideo(times: times)
            let found = await Source.find(in: self.meeting(startedAt: 0), directory: self.folder)
            XCTAssertEqual(found, .damaged, times)
            XCTAssertTrue(Source.exists(in: self.folder), times)
        }
        try FileManager.default.removeItem(at: Source.callTimeline(in: self.folder))
        let withoutTimes = await Source.find(in: self.meeting(startedAt: 0), directory: self.folder)
        XCTAssertEqual(withoutTimes, .damaged)

        try self.writeCallVideo(times: #"{"version":1,"timescale":90,"origin":0,"events":[\#(end)]}"#)
        try Data().write(to: Source.callVideo(in: self.folder))
        let empty = await Source.find(in: self.meeting(startedAt: 0), directory: self.folder)
        XCTAssertEqual(empty, .damaged)
        XCTAssertTrue(Source.hasCallVideo(in: self.folder), "An empty file can still be deleted")
    }

    func testOversizedTimesAreADamagedVideo() async throws {
        let times = #"{"version":1,"timescale":90,"origin":0,"events":[]}"#
        try self.writeCallVideo(times: times)
        let source = try await self.found(in: self.meeting(startedAt: 0))
        XCTAssertEqual(source.startSeconds, 0, accuracy: 0.0001)

        try self.writeCallVideo(times: times + String(repeating: " ", count: 8 * 1024 * 1024))
        let oversized = await Source.find(in: self.meeting(startedAt: 0), directory: self.folder)
        XCTAssertEqual(oversized, .damaged)
    }

    func testLinksAreNotAVideo() async throws {
        let outside = self.folder.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let times = #"{"version":1,"timescale":90,"origin":0,"events":[]}"#
        try Data("foreign".utf8).write(to: outside.appendingPathComponent("video.mp4"))
        try Data(times.utf8).write(to: outside.appendingPathComponent("video.json"))
        let session = self.meeting(startedAt: 0), manager = FileManager.default

        try manager.createSymbolicLink(at: Source.callVideo(in: self.folder), withDestinationURL: outside.appendingPathComponent("video.mp4"))
        try MeetingVideoFixture.writeTimeline(times, in: self.folder)
        let linkedVideo = await Source.find(in: session, directory: self.folder)
        XCTAssertEqual(linkedVideo, .absent)

        try manager.removeItem(at: Source.callVideo(in: self.folder))
        try self.writeCallVideo(times: times)
        let source = try await self.found(in: session)
        XCTAssertEqual(source.status, .interrupted)
        try manager.removeItem(at: Source.callTimeline(in: self.folder))
        try manager.createSymbolicLink(at: Source.callTimeline(in: self.folder), withDestinationURL: outside.appendingPathComponent("video.json"))
        let linkedTimes = await Source.find(in: session, directory: self.folder)
        XCTAssertEqual(linkedTimes, .damaged)

        try manager.removeItem(at: self.folder.appendingPathComponent("tracks"))
        try manager.createSymbolicLink(at: self.folder.appendingPathComponent("tracks"), withDestinationURL: outside)
        let linkedFolder = await Source.find(in: session, directory: self.folder)
        XCTAssertEqual(linkedFolder, .absent)
        XCTAssertFalse(Source.exists(in: self.folder))
    }

    private struct Recording {
        let store: MeetingSessionStore
        let session: MeetingSession
        let directory: URL
        var video: URL { Source.callVideo(in: self.directory) }
        var times: URL { Source.callTimeline(in: self.directory) }
        func names() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: self.directory.appendingPathComponent("tracks").path))
        }
    }

    private func recording() async throws -> Recording {
        let store = MeetingSessionStore(rootDirectory: self.folder.appendingPathComponent("Meetings"))
        let session = try await MeetingWholeRecordingTests.recording(in: store)
        let recording = Recording(store: store, session: session, directory: try await store.sessionDirectory(for: session.id))
        for url in [recording.video, recording.times, MeetingWindowMovie.url(in: recording.directory), MeetingWindowMovie.index(in: recording.directory)] {
            try Data("synthetic".utf8).write(to: url)
        }
        return recording
    }

    private func assertRefused(_ recording: Recording, session: MeetingSession? = nil, profile: PrivateProfileSnapshot = PrivateProfileStorage.current,
                               file: StaticString = #filePath, line: UInt = #line, _ check: (any Error) -> Void = { _ in }) async throws {
        let before = try recording.names()
        do {
            try await Source.deleteCallVideo(of: session ?? recording.session, profile: profile, store: recording.store)
            XCTFail("The video was deleted", file: file, line: line)
        } catch { check(error) }
        XCTAssertEqual(try recording.names(), before, file: file, line: line)
    }

    func testDeletingRemovesOnlyTheCallVideoAndCanBeRepeated() async throws {
        let recording = try await self.recording()
        let before = try recording.names()
        XCTAssertTrue(before.isSuperset(of: ["video.mp4", "video.json", "window.mov", "window.json"]))
        for _ in 0..<2 {
            try await Source.deleteCallVideo(of: recording.session, profile: PrivateProfileStorage.current, store: recording.store)
            XCTAssertEqual(try recording.names(), before.subtracting(["video.mp4", "video.json"]))
        }
        let saved = try await recording.store.load(id: recording.session.id)
        XCTAssertEqual(saved?.hasFinalizedAudio, true)
    }

    func testVideoInUseStaysWholeUntilItIsFree() async throws {
        let recording = try await self.recording()
        var reading: MeetingAudioReading? = MeetingAudioReading(recording.session.id)
        try await self.assertRefused(recording) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteNoPermission) }
        withExtendedLifetime(reading) {}
        reading = nil

        let writer = open(recording.video.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(writer, 0)
        XCTAssertEqual(flock(writer, LOCK_EX | LOCK_NB), 0)
        try await self.assertRefused(recording) { XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteNoPermission) }
        close(writer)

        try await Source.deleteCallVideo(of: recording.session, profile: PrivateProfileStorage.current, store: recording.store)
        XCTAssertFalse(Source.hasCallVideo(in: recording.directory))
    }

    func testAnotherOwnerOrProfileOrACancelledRequestDeletesNothing() async throws {
        let recording = try await self.recording()
        var foreign = recording.session
        foreign.profileOwnership = .init(profileID: "other", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        try await self.assertRefused(recording, session: foreign)
        let current = PrivateProfileStorage.current
        let previous = PrivateProfileSnapshot(
            id: current.id,
            context: nil,
            generation: UUID(),
            rootDirectory: current.rootDirectory,
            legacyRootDirectory: current.legacyRootDirectory,
            isReadable: true
        )
        try await self.assertRefused(recording, profile: previous) { XCTAssertTrue($0 is CancellationError) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await self.assertRefused(recording) { XCTAssertTrue($0 is CancellationError) }
        }
        try await task.value
    }

    func testRequestCancelledWhileTheFolderIsFoundDeletesNothing() async throws {
        let recording = try await self.recording()
        let before = try recording.names()
        let store = CancellingStore(directory: recording.directory)
        let task = Task {
            try await Source.deleteCallVideo(of: recording.session, profile: PrivateProfileStorage.current, store: store)
        }
        do {
            try await task.value
            XCTFail("The video was deleted")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        let lookups = await store.lookups
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(try recording.names(), before)
    }

    func testTheVideoGoesFirstAndAFailureWithItsTimesCanBeRepeated() async throws {
        let recording = try await self.recording(), manager = FileManager.default
        try manager.removeItem(at: recording.times)
        try manager.createDirectory(at: recording.times, withIntermediateDirectories: false)
        do {
            try await Source.deleteCallVideo(of: recording.session, profile: PrivateProfileStorage.current, store: recording.store)
            XCTFail("A folder is not the times of a video")
        } catch {}
        XCTAssertFalse(manager.fileExists(atPath: recording.video.path))
        XCTAssertTrue(manager.fileExists(atPath: recording.times.path))
        try manager.removeItem(at: recording.times)
        try Data("synthetic".utf8).write(to: recording.times)
        try await Source.deleteCallVideo(of: recording.session, profile: PrivateProfileStorage.current, store: recording.store)
        XCTAssertFalse(manager.fileExists(atPath: recording.times.path))
    }

    func testDeletingThroughALinkLeavesForeignFiles() async throws {
        let recording = try await self.recording(), manager = FileManager.default
        let outside = self.folder.appendingPathComponent("outside"), tracks = recording.directory.appendingPathComponent("tracks")
        try manager.moveItem(at: tracks, to: outside)
        try manager.createSymbolicLink(at: tracks, withDestinationURL: outside)
        do {
            try await Source.deleteCallVideo(of: recording.session, profile: PrivateProfileStorage.current, store: recording.store)
            XCTFail("The files behind the link were deleted")
        } catch {}
        for name in ["video.mp4", "video.json"] {
            XCTAssertTrue(manager.fileExists(atPath: outside.appendingPathComponent(name).path), name)
        }
    }
}

private actor CancellingStore: MeetingSessionStoring {
    private let directory: URL
    private(set) var lookups = 0

    init(directory: URL) { self.directory = directory }

    func existingSessionDirectory(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> URL? {
        self.lookups += 1
        withUnsafeCurrentTask { $0?.cancel() }
        return self.directory
    }

    func create(_ session: MeetingSession) async throws {}
    func save(_ session: MeetingSession) async throws {}
    func load(id: MeetingSessionID) async throws -> MeetingSession? { nil }
    func loadAll() async throws -> [MeetingSession] { [] }
    func loadRecoverable() async throws -> [MeetingSession] { [] }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { throw CocoaError(.featureUnsupported) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { nil }
    func delete(id: MeetingSessionID) async throws {}
    func deleteAudioFiles(for id: MeetingSessionID) async throws {}
}
