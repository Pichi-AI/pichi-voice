@preconcurrency import AVFoundation
import Combine
@testable import FluidVoice_Debug
import CoreMedia
import SwiftUI
import XCTest

/// Pichi: a click on a word plays the meeting from it. The recording is a real one and nearly silent.
@MainActor
final class MeetingWordPlaybackTests: XCTestCase {
    private static let spoken = "Let us start with queue books today please", reply = "Agreed tomorrow"

    private final class Model: ObservableObject {
        @Published var meeting: MeetingSession
        init(_ meeting: MeetingSession) { self.meeting = meeting }
    }

    private struct Page: View {
        @ObservedObject var model: Model
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }

        var body: some View {
            MeetingResultCanvas(
                session: self.model.meeting, isQuiescent: true, canUndo: false, notes: self.notes,
                onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
                onEditTranscriptSegments: { edits, _ in
                    var meeting = self.model.meeting
                    for edit in edits {
                        guard let index = meeting.transcriptSegments.firstIndex(where: { $0.id == edit.segmentID }) else { continue }
                        meeting.transcriptSegments[index].text = edit.text
                        meeting.transcriptSegments[index].revision += 1
                    }
                    do { try await MeetingSessionStore.shared.save(meeting) } catch { return error.localizedDescription }
                    self.model.meeting = meeting
                    return nil
                },
                onNameUnknownSegment: { _, _ in }, onUndo: { false }, onRenameSession: { _ in }, onAssignSpeakers: { _ in nil }, onClose: nil
            )
        }
    }

    private var profile: PichiMeetingGuestProfile?

    override func setUp() async throws {
        try await super.setUp()
        self.profile = try PichiMeetingGuestProfile(composingAccount: true)
    }

    override func tearDown() async throws {
        self.profile?.restore()
        self.profile = nil
        try await super.tearDown()
    }

    /// Ada says a word a second, and Grace answers after a pause. A finished transcription stores every word with its
    /// time. Older ones stored a line as a whole.
    private func meeting(in store: any MeetingSessionStoring, isStoredByLine: Bool = false) async throws -> MeetingSession {
        var session = MeetingSession(configuration: .init(
            mode: .inRoom, title: "Synthetic playback", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"),
            audioStorageMode: .retainedFiles), timebase: PichiMeetingUIFixtures.timebase)
        session.profileOwnership = .guest
        try await store.create(session)
        let writer = try MeetingAudioChunkWriter(
            track: .init(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
                         timebase: PichiMeetingUIFixtures.timebase, health: .waiting, chunks: []),
            sessionDirectory: try await store.sessionDirectory(for: session.id), chunkDuration: 60, eventHandler: { _ in })
        for second in 0..<10 {
            let sound = try MeetingCapturePCMConverter.sampleBuffer(
                buffer: PichiMeetingUIFixtures.quietBuffer(seconds: 1), presentationTime: CMTime(value: CMTimeValue(second), timescale: 1))
            // The writer takes a few seconds at once.
            while !writer.enqueue(sound) { try await Task.sleep(for: .milliseconds(5)) }
        }
        session.audioTracks = [await writer.stop()]
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(10)
        session = PichiMeetingUIFixtures.withTranscript(session, texts: [Self.spoken, Self.reply])
        for (index, (start, end)) in [(0.0, 8.0), (8.5, 9.5)].enumerated() {
            session.transcriptSegments[index].start = .init(value: Int64(start * 1000), timescale: 1000)
            session.transcriptSegments[index].end = .init(value: Int64(end * 1000), timescale: 1000)
            session.transcriptSegments[index].nativeTiming = .init(start: start, end: end)
        }
        if !isStoredByLine { session = PichiMeetingUIFixtures.wordByWord(session) }
        try await store.save(session)
        return session
    }

    private func wait(_ timeout: TimeInterval = 10, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: - The player

    func testAPlaceInTheMeetingIsFoundInTheSoundOfItsParagraph() {
        // Two seconds of sound, three that were not recorded, three more seconds.
        let stretches: [MeetingSegmentPlaybackPlan.Stretch] = [.init(position: 10, elapsed: 0, duration: 2), .init(position: 15, elapsed: 2, duration: 3)]
        for (moment, elapsed) in [(9.0, 0.0), (10, 0), (11.5, 1.5), (13, 2), (15, 2), (16.5, 3.5), (99, 5)] {
            XCTAssertEqual(MeetingSegmentPlaybackPlan.elapsed(at: moment, in: stretches), elapsed, accuracy: 0.0001, "\(moment)")
        }
        XCTAssertEqual(MeetingSegmentPlaybackPlan.elapsed(at: 3, in: []), 0)
    }

    func testPlaybackPositionAtBoundariesAndThroughGapsOnALongTimeline() {
        typealias Plan = MeetingSegmentPlaybackPlan
        XCTAssertNil(Plan.position(at: 1, in: []))
        var pieces = (0..<3_600).map { Plan.Stretch(position: Double(2 * $0), elapsed: Double($0), duration: 1) }
        XCTAssertEqual(Plan.position(at: -1, in: pieces), 0)
        for index in 0..<pieces.count {
            let time = Double(index)
            XCTAssertEqual(Plan.position(at: time, in: pieces), 2 * time)
            XCTAssertEqual(Plan.position(at: time + 0.75, in: pieces), 2 * time + 0.75)
        }
        XCTAssertEqual(Plan.position(at: 3_601, in: pieces), 7_199)
        // A piece shorter than a frame can round down to zero in the composition.
        pieces.insert(.init(position: 19, elapsed: 10, duration: 0), at: 10)
        XCTAssertEqual(Plan.position(at: 10, in: pieces), 20)
    }

    func testMergedPlaybackTimeMatchesFirstMatchAcrossManyGapsAndOverlaps() {
        typealias Plan = MeetingSegmentPlaybackPlan
        let source = Plan.Source(url: URL(fileURLWithPath: "/synthetic.mp4"), track: 1)
        let pieces = (0..<4_096).map { index in
            Plan.Slice(source: source, start: 0, end: 1, position: Double(index) * 2, duration: 1)
        }
        let other = stride(from: 0, to: pieces.count, by: 3).map { index in
            Plan.Slice(source: source, start: 0, end: 1, position: Double(index) * 2 + 0.25, duration: 1)
        }
        let merged = Plan.stretches(of: [pieces, other])
        XCTAssertEqual(merged.count, pieces.count)
        XCTAssertEqual(Plan.elapsed(at: 1, inMerged: []), 0)
        for index in stride(from: merged.count - 1, through: 0, by: -17) {
            let start = merged[index].position, end = start + merged[index].duration
            for position in [start - 0.25, start, end.nextDown, end, end.nextUp, end + 0.4] {
                XCTAssertEqual(Plan.elapsed(at: position, inMerged: merged), Plan.elapsed(at: position, in: merged))
            }
        }
    }

    private func word(_ text: String, _ start: Double, _ end: Double) -> MeetingTranscriptSegment {
        .init(id: UUID(), start: .init(value: Int64((start * 1000).rounded()), timescale: 1000), end: .init(value: Int64((end * 1000).rounded()), timescale: 1000),
              sourceTrackID: UUID(), speakerID: nil, text: text, revision: 0, status: .final, overlap: .none, completeness: .complete)
    }

    /// Times as the model gave them: the end of a word is right, its beginning can lie anywhere in the pause before it.
    func testAWordIsPlayedFromWhereItsLettersFit() {
        for (text, start, end, position, isAfterPause) in [
            ("Отлично.", 10.8, 14.16, 13.35, true), (" Каждый", 13.18, 14.66, 13.93, true), ("пациент", 5, 5.5, 4.9, false),
            ("и", 5, 5.04, 4.9, false), ("2027-й", 55.12, 56.24, 55.02, false), ("МНО", 7, 7.8, 6.9, false), ("при этом", 3, 9, 2.9, false),
            ("кг", 5, 5.8, 4.9, false), ("%", 5, 5.9, 4.9, false), ("$", 5, 5.9, 4.9, false),
        ] as [(String, Double, Double, Double, Bool)] {
            let word = self.word(text, start, end)
            let found = MeetingSegmentPlaybackPlan.start(of: word, after: self.word("перед", start - 0.4, start - 0.1))
            XCTAssertEqual(found.position, position, accuracy: 0.001, text)
            XCTAssertEqual(found.soundLimit, isAfterPause ? end : nil, text)
        }
        let first = self.word("пациент", 5, 5.5)
        XCTAssertEqual(MeetingSegmentPlaybackPlan.start(of: first, after: nil).soundLimit, 5.5, "Silence may come before the first word")
        XCTAssertEqual(MeetingSegmentPlaybackPlan.start(of: first, after: self.word("перед", 4, 4.6)).soundLimit, 5.5)
    }

    func testOnlySilenceIsPassedOver() async throws {
        func sound(_ voices: [Range<Double>], noise: Float = 0.0005) -> [Float] {
            (0..<48_000).map { frame in
                let time = Double(frame) / 16_000, noise = frame.isMultiple(of: 2) ? noise : -noise
                return voices.contains { $0.contains(time) } ? 0.2 * sin(Float(frame) * 0.2) + noise : noise
            }
        }
        let late = sound([0..<0.5, 1.8..<2.6])
        XCTAssertEqual(MeetingSoundStart.find(in: late, from: 1, to: 2.5), 1.75, accuracy: 0.03)
        XCTAssertEqual(MeetingSoundStart.find(in: late, from: 2, to: 2.5), 2, "It is heard already")
        XCTAssertEqual(MeetingSoundStart.find(in: late, from: 1, to: 1.6), 1, "No sound before the limit")
        XCTAssertEqual(MeetingSoundStart.find(in: sound([1.5..<1.51, 1.8..<2.6]), from: 1, to: 2.5), 1.45, accuracy: 0.03, "Even a short sound is not passed over")
        XCTAssertEqual(MeetingSoundStart.find(in: sound([]), from: 1, to: 2.5), 1)
        XCTAssertEqual(MeetingSoundStart.find(in: sound([0..<3]), from: 1, to: 2.5), 1)
        XCTAssertEqual(MeetingSoundStart.find(in: [], from: 1, to: 2.5), 1)
        XCTAssertEqual(MeetingSoundStart.find(in: late, from: 2, to: 1), 2)

        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingWordPlaybackTests")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sound.caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for (frame, value) in late.enumerated() { channel[frame] = value }
        do { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }
        let found = await MeetingSoundStart.find(in: AVURLAsset(url: url), from: 1.2, to: 2.5)
        XCTAssertEqual(found, 1.75, accuracy: 0.03)
        let reversed = await MeetingSoundStart.find(in: AVURLAsset(url: url), from: 2, to: 1)
        XCTAssertEqual(reversed, 2)
        let missing = await MeetingSoundStart.find(in: AVURLAsset(url: directory.appendingPathComponent("none.caf")), from: 1, to: 2)
        XCTAssertEqual(missing, 1, "Without the sound the word begins where its letters say")
    }

    /// The page has grouped the words into paragraphs. A click does not group them again while they are the same.
    func testAParagraphOfTheShownMeetingIsFoundAtOnce() throws {
        let meeting = PichiMeetingUIFixtures.wordByWord(PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Review", state: .completed)), texts: [Self.spoken, Self.reply]))
        let segments = meeting.transcriptSegments.map(\.id), paragraph = Array(segments.prefix(8))
        let found = try MeetingSegmentPlaybackPlan.segmentRange(in: meeting, segmentIDs: paragraph, shown: meeting)
        XCTAssertEqual(found, try MeetingSegmentPlaybackPlan.segmentRange(in: meeting, segmentIDs: paragraph))
        XCTAssertEqual(found.end, meeting.transcriptSegments[7].end)
        // The first words are no paragraph, which only a new grouping tells.
        XCTAssertNoThrow(try MeetingSegmentPlaybackPlan.segmentRange(in: meeting, segmentIDs: Array(segments.prefix(3)), shown: meeting))

        // A meeting that was stored with other words or names meanwhile is read as a whole.
        var stored = meeting
        stored.transcriptSegments[3].speakerID = stored.speakers[1].id
        XCTAssertThrowsError(try MeetingSegmentPlaybackPlan.segmentRange(in: stored, segmentIDs: paragraph, shown: meeting))
        XCTAssertThrowsError(try MeetingSegmentPlaybackPlan.segmentRange(in: meeting, segmentIDs: paragraph + [UUID()], shown: meeting))
        XCTAssertThrowsError(try MeetingSegmentPlaybackPlan.segmentRange(in: meeting, segmentIDs: Array(segments.prefix(3)), shown: nil))
        XCTAssertEqual(try MeetingSegmentPlaybackPlan.segmentRange(in: meeting, segmentIDs: [segments[4]], shown: meeting), meeting.transcriptSegments[4])
    }

    func testTheSoundBeginsAtTheClickedWord() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingWordPlaybackTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let meeting = try await self.meeting(in: store), segments = meeting.transcriptSegments.map(\.id)
        let first = Array(segments.prefix(8)), second = Array(segments.suffix(2))
        let playback = MeetingSegmentPlayback(store: store)
        defer { playback.stop() }
        var positions: [Double] = []
        let observation = playback.progress.$elapsed.sink { positions.append($0) }
        defer { observation.cancel() }
        func player() throws -> AVPlayer {
            try XCTUnwrap(Mirror(reflecting: playback).children.first { $0.label == "player" }?.value as? AVPlayer)
        }

        playback.play(session: meeting, segmentIDs: first, from: 4.8, isApproximate: false)
        XCTAssertTrue(playback.isLoading)
        try await self.wait { !playback.isLoading }
        XCTAssertNil(playback.errorMessage)
        XCTAssertTrue(playback.progress.isPlaying)
        XCTAssertFalse(playback.isApproximate)
        let firstPlayer = try player()
        try await self.wait { firstPlayer.rate > 0 }
        XCTAssertEqual(firstPlayer.rate, 1, "The first click is heard, not only shown")
        XCTAssertEqual(firstPlayer.currentTime().seconds, 4.8, accuracy: 1)
        XCTAssertEqual(playback.progress.duration, 8, accuracy: 0.05)
        XCTAssertTrue(positions.contains { abs($0 - 4.8) < 0.001 }, "\(positions)")
        XCTAssertFalse(positions.contains { $0 > 0 && $0 < 4.75 }, "Nothing before it was played: \(positions)")

        // The next word of the same paragraph is there at once.
        playback.play(session: meeting, segmentIDs: first, from: 1.8, isApproximate: true)
        XCTAssertFalse(playback.isLoading)
        XCTAssertEqual(playback.progress.elapsed, 1.8)
        XCTAssertTrue(playback.isApproximate)
        let sound = try player()
        try await self.wait { abs(sound.currentTime().seconds - 1.8) < 1 }
        XCTAssertEqual(sound.currentTime().seconds, 1.8, accuracy: 1)

        // Whoever moves the slider knows the place.
        playback.seek(to: 3)
        XCTAssertFalse(playback.isApproximate)

        XCTAssertTrue(playback.setPaused(true))
        XCTAssertFalse(playback.progress.isPlaying)
        XCTAssertFalse(playback.setPaused(true), "There is nothing to pause any more")
        playback.play(session: meeting, segmentIDs: first, from: 5.8, isApproximate: false)
        XCTAssertTrue(playback.progress.isPlaying, "A click on a word plays a paused sound")
        XCTAssertTrue(playback.setPaused(true))
        XCTAssertTrue(playback.setPaused(false))
        XCTAssertTrue(playback.progress.isPlaying)

        // Corrected words and names leave the sound as it is.
        var corrected = meeting
        corrected.transcriptSegments[4].text = "QuickBooks"
        corrected.speakers[0].displayName = "Ada Lovelace"
        playback.stopIfReplaced(in: corrected)
        XCTAssertEqual(playback.activeSegmentID, first.first)

        // Another paragraph has its own time.
        playback.play(session: meeting, segmentIDs: second, from: 8.8, isApproximate: false)
        try await self.wait { !playback.isLoading }
        XCTAssertNil(playback.errorMessage)
        XCTAssertEqual(playback.progress.duration, 1, accuracy: 0.05)
        XCTAssertTrue(positions.contains { abs($0 - 0.3) < 0.001 }, "\(positions.suffix(5))")
        corrected.transcriptSegments = PichiMeetingUIFixtures.wordByWord(PichiMeetingUIFixtures.withTranscript(meeting)).transcriptSegments
        playback.stopIfReplaced(in: corrected)
        XCTAssertNil(playback.activeSegmentID, "The words of another transcript were said at other times")
        XCTAssertFalse(playback.setPaused(false))

        // The Audio button of a paragraph plays it from its beginning, and pauses it.
        playback.toggle(session: meeting, segmentIDs: second)
        try await self.wait { !playback.isLoading }
        XCTAssertTrue(playback.progress.isPlaying)
        XCTAssertLessThan(playback.progress.elapsed, 0.3)
        let button = try player()
        try await self.wait { button.rate > 0 }
        XCTAssertEqual(button.rate, 1)
        playback.toggle(session: meeting, segmentIDs: second)
        XCTAssertFalse(playback.progress.isPlaying)
        XCTAssertFalse(playback.hasEnded, "A pause is not the end")

        // At its end the button offers to play it again.
        playback.seek(to: 0.8)
        playback.toggle(session: meeting, segmentIDs: second)
        try await self.wait { playback.hasEnded }
        XCTAssertFalse(playback.progress.isPlaying)
        XCTAssertEqual(playback.progress.elapsed, playback.progress.duration)
        playback.toggle(session: meeting, segmentIDs: second)
        XCTAssertFalse(playback.hasEnded)
        XCTAssertTrue(playback.progress.isPlaying)
        XCTAssertLessThan(playback.progress.elapsed, 0.3)
        playback.seek(to: 5)
        try await self.wait { playback.hasEnded }
        playback.stop()
        XCTAssertFalse(playback.hasEnded, "A closed player has nothing to repeat")
    }

    /// The picture of the sound comes while it plays, goes with the player, and is there at once the next time.
    func testTheSoundIsShownWithThePlayer() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingWordPlaybackTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory), meeting = try await self.meeting(in: store)
        let playback = MeetingSegmentPlayback(store: store), progress = playback.progress
        defer { playback.stop() }
        let track = try XCTUnwrap(meeting.audioTracks.first?.id), segment = try XCTUnwrap(meeting.transcriptSegments.first?.id)
        func isWhole(_ wave: MeetingSoundWave?) -> Bool { wave?.isComplete ?? false }
        func play() { playback.play(session: meeting, trackID: track, places: [.init(segmentID: segment, start: 0)], from: .init(position: 0)) }

        play()
        XCTAssertNil(progress.wave)
        try await self.wait { isWhole(progress.wave) }
        let wave = try XCTUnwrap(progress.wave)
        XCTAssertTrue(wave.powers.allSatisfy { $0 != nil })
        XCTAssertEqual(wave.duration, progress.duration)
        playback.stop()
        XCTAssertNil(progress.wave)
        // It is there when the sound begins, before anything could have been read again.
        var shown: [MeetingSoundWave?] = []
        let observation = progress.$isPlaying.removeDuplicates().sink { isPlaying in
            if isPlaying { DispatchQueue.main.async { shown.append(progress.wave) } }
        }
        defer { observation.cancel() }
        play()
        try await self.wait { shown.count == 1 }
        XCTAssertEqual(shown, [wave])

        // A paragraph has a picture of its own.
        playback.toggle(session: meeting, segmentIDs: Array(meeting.transcriptSegments.map(\.id).prefix(8)))
        XCTAssertNil(progress.wave)
        try await self.wait { isWhole(progress.wave) }
        XCTAssertEqual(try XCTUnwrap(progress.wave).duration, 8, accuracy: 0.05)
        XCTAssertNotEqual(progress.wave, wave)
        play()
        try await self.wait { isWhole(progress.wave) }
        XCTAssertEqual(progress.wave?.duration, wave.duration, "The recording is another sound than its paragraph")
        try await playback.prepareForPrivateProfileTransition()
        XCTAssertNil(progress.wave)
    }

    /// Deliberately hold a read past cancellation, like a file that does not immediately return its next buffer.
    func testClosingBeforeAProfileChangeJoinsEveryWordLookupAndKeepsItsRecording() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingWordPlaybackTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory), meeting = try await self.meeting(in: store)
        let track = try XCTUnwrap(meeting.audioTracks.first?.id), segment = try XCTUnwrap(meeting.transcriptSegments.first?.id)
        var readers: [CheckedContinuation<Void, Never>] = []
        var cancelled: [Bool] = []
        let playback = MeetingSegmentPlayback(store: store, soundStart: { _, _, start, _ in
            await withCheckedContinuation { readers.append($0) }
            XCTAssertTrue(MeetingAudioReading.isActive(meeting.id), "Compaction cannot replace a file still being read")
            cancelled.append(Task.isCancelled)
            return start
        })
        defer {
            playback.stop()
            for reader in readers { reader.resume() }
        }

        func word(_ position: Double) {
            playback.play(
                session: meeting,
                trackID: track,
                places: [.init(segmentID: segment, start: 0)],
                from: .init(position: position, soundLimit: position + 1)
            )
        }
        word(1)
        try await self.wait { readers.count == 1 }
        word(2)
        try await self.wait { readers.count == 2 }
        guard readers.count == 2 else { return XCTFail("Both word lookups must start") }
        readers.removeFirst().resume()
        try await self.wait { cancelled.count == 1 }
        XCTAssertEqual(cancelled, [true], "A new word supersedes the previous one")
        XCTAssertEqual(playback.progress.elapsed, 2)
        playback.seek(to: 4)
        readers.removeFirst().resume()
        try await self.wait { cancelled.count == 2 }
        XCTAssertEqual(cancelled, [true, true], "Dragging the slider also cancels the lookup")

        word(5)
        try await self.wait { readers.count == 1 }
        guard readers.count == 1 else { return XCTFail("The last word lookup must start") }
        playback.stop()
        XCTAssertNil(playback.player)
        XCTAssertFalse(playback.progress.isPlaying)
        XCTAssertTrue(MeetingAudioReading.isActive(meeting.id))
        var entered = false, finished = false
        let transition = Task { @MainActor in
            entered = true
            try await playback.prepareForPrivateProfileTransition()
            finished = true
        }
        try await self.wait { entered }
        XCTAssertFalse(finished, "The profile transition must join reads even if stop already hid the player")
        readers.removeLast().resume()
        try await transition.value
        XCTAssertTrue(entered && finished)
        XCTAssertEqual(cancelled, [true, true, true])
        XCTAssertFalse(MeetingAudioReading.isActive(meeting.id))
        XCTAssertNil(playback.activeSegmentID)
        XCTAssertNil(playback.progress.wave)
        XCTAssertEqual(playback.progress.elapsed, 0)
    }

    func testOnlyAPlayerThatHasStoppedCountsAsPaused() async throws {
        XCTAssertTrue(MeetingSegmentPlayback.isPaused(.paused, rate: 0))
        XCTAssertFalse(MeetingSegmentPlayback.isPaused(.paused, rate: 1), "It plays already and says so a moment later")
        XCTAssertFalse(MeetingSegmentPlayback.isPaused(.waitingToPlayAtSpecifiedRate, rate: 1))
        XCTAssertFalse(MeetingSegmentPlayback.isPaused(.playing, rate: 1))

        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingWordPlaybackTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let meeting = try await self.meeting(in: store)
        let playback = MeetingSegmentPlayback(store: store)
        defer { playback.stop() }
        playback.play(session: meeting, segmentIDs: Array(meeting.transcriptSegments.map(\.id).prefix(8)), from: 1, isApproximate: false)
        try await self.wait { !playback.isLoading }
        let player = try XCTUnwrap(Mirror(reflecting: playback).children.first { $0.label == "player" }?.value as? AVPlayer)
        try await self.wait { player.timeControlStatus == .playing }
        XCTAssertTrue(playback.progress.isPlaying)
        // As a call or unplugged headphones do.
        player.pause()
        try await self.wait { !playback.progress.isPlaying }
        XCTAssertFalse(playback.progress.isPlaying)
    }

    func testWhoeverTypesBeforeTheSoundIsThereHearsNothing() async throws {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingWordPlaybackTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let meeting = try await self.meeting(in: store)
        let playback = MeetingSegmentPlayback(store: store)
        defer { playback.stop() }
        var hasPlayed = false
        let observation = playback.progress.$isPlaying.sink { hasPlayed = hasPlayed || $0 }
        defer { observation.cancel() }
        playback.play(session: meeting, segmentIDs: Array(meeting.transcriptSegments.map(\.id).prefix(8)), from: 2, isApproximate: false)
        XCTAssertTrue(playback.isLoading)
        XCTAssertFalse(playback.setPaused(false))
        XCTAssertTrue(playback.setPaused(true))
        XCTAssertNil(playback.activeSegmentID)
        XCTAssertTrue(MeetingAudioReading.isActive(meeting.id), "The cancelled load still owns the recording")
        try await playback.prepareForPrivateProfileTransition()
        XCTAssertFalse(MeetingAudioReading.isActive(meeting.id))
        XCTAssertFalse(hasPlayed)
        XCTAssertNil(playback.errorMessage)
    }

    // MARK: - The page

    private func open(isStoredByLine: Bool = false, prepare: (inout MeetingSession) -> Void = { _ in }) async throws -> (model: Model, host: PichiMeetingUIHost) {
        PichiHostedAccessibility.turnOn(for: self)
        var meeting = try await self.meeting(in: MeetingSessionStore.shared, isStoredByLine: isStoredByLine)
        let id = meeting.id
        addTeardownBlock { try? await MeetingSessionStore.shared.delete(id: id) }
        prepare(&meeting)
        let model = Model(meeting)
        let host = PichiMeetingUIHost(Page(model: model), size: NSSize(width: 1000, height: 900))
        await host.settle(timeout: 5) { host.transcript(showing: Self.spoken) != nil && host.transcript(showing: Self.reply) != nil }
        return (model, host)
    }

    func testAClickOnAWordOpensThePlayerThere() async throws {
        let (_, host) = try await self.open()
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: Self.spoken), host.dump())
        let reply = try XCTUnwrap(host.transcript(showing: Self.reply), host.dump()), place = host.frameInWindow(reply)
        XCTAssertNil(host.player)

        host.click(try host.point(of: "books", in: text), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays("Pause playback") }
        XCTAssertTrue(host.playerSays("Pause playback"), "The sound plays\n\(host.dump())")
        let first = try XCTUnwrap(host.playerSecond, host.dump())
        XCTAssertTrue((4...7).contains(first), "\(first)")
        XCTAssertFalse(host.playerSays("Approximate place"), "The word was stored with its time")
        XCTAssertNil(host.correctionField, "One click corrects nothing")
        XCTAssertEqual(host.frameInWindow(reply), place, "The player moves no word")
        XCTAssertEqual(text.chosenRange, (text.string as NSString).range(of: "books"))
        XCTAssertEqual(text.highlightedRanges, [], "The light shows the word being said, and nothing else does")

        host.click(try host.point(of: "Let", in: text), throughApplication: true)
        await host.settle(timeout: 2) { (host.playerSecond ?? 9) < 4 }
        XCTAssertLessThan(try XCTUnwrap(host.playerSecond), 4, "The next click leads elsewhere")

        // Another paragraph takes the same player.
        host.click(try host.point(of: "tomorrow", in: reply), throughApplication: true)
        await host.settle(timeout: 10) { reply.chosenRange != nil && (host.playerSecond ?? 0) >= 8 }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond, host.dump()), 8, "The slider counts from the beginning of the recording")
        XCTAssertEqual(host.descendants(DictionarySelectableTextView.self).compactMap(\.chosenRange).count, 1, "One word is chosen on the page")

        try await host.closePlayer()
    }

    /// Listening and correcting go together: a double click stops the sound, and the corrected words keep their places.
    func testADoubleClickCorrectsTheWordThatWasHeard() async throws {
        let (model, host) = try await self.open()
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: Self.spoken), host.dump())
        let field = try await host.openCorrection(of: "today", in: text)
        XCTAssertEqual(field.stringValue, "today")
        XCTAssertNil(host.player, "The player of the first click is gone")
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }

        host.click(try host.point(of: "queue", in: text), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays("Pause playback") }
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.1)
        host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
        await host.settle(timeout: 2) { host.correctionField != nil }
        XCTAssertEqual(host.correctionField?.stringValue, "queue books", host.dump())
        XCTAssertTrue(host.playerSays("Play recording"), "Whoever types does not listen, and can go on later\n\(host.dump())")
        try host.type("QuickBooks", into: try XCTUnwrap(host.correctionField))
        host.pressReturn()
        let corrected = "Let us start with QuickBooks today please"
        await host.settle(timeout: 5) { host.correctionField == nil && MeetingTranscriptExporter.text(for: model.meeting).contains(corrected) }
        XCTAssertEqual(text.string, corrected, host.dump())
        XCTAssertNotNil(host.player, "A correction leaves the sound as it is")

        host.click(try host.point(of: "please", in: text), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays("Pause playback") && (host.playerSecond ?? 0) >= 6 }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond, host.dump()), 6, "The words after it are where they were\n\(host.dump())")
        XCTAssertFalse(host.playerSays("Approximate place"))
    }

    /// A dictation begins while the reader listens. It would hear the old recording.
    func testADictationPausesTheSoundAndWordsStartNoneMeanwhile() async throws {
        let (_, host) = try await self.open()
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: Self.spoken), host.dump())
        host.click(try host.point(of: "queue", in: text), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays("Pause playback") && (host.playerSecond ?? 0) >= 4 }
        XCTAssertTrue(host.playerSays("Pause playback"), host.dump())

        let asr = AppServices.shared.asr
        asr.configureDictationModeSwitchForTesting(ownedLease: nil, starting: true)
        defer { asr.configureDictationModeSwitchForTesting(ownedLease: nil) }
        await host.settle(timeout: 2) { host.playerSays("Play recording") }
        XCTAssertTrue(host.playerSays("Play recording"), "The sound is paused\n\(host.dump())")
        host.click(try host.point(of: "Let", in: text), throughApplication: true)
        host.press(49, " ")
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.2)
        XCTAssertEqual(text.chosenRange, NSRange(location: 0, length: 3))
        XCTAssertTrue(host.playerSays("Play recording"), host.dump())
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond), 4, "The click led nowhere")

        // Its own button is pressed on purpose.
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(labeled: AppLocalization.text("Play recording"), under: host.view), host.dump()))
        await host.settle(timeout: 2) { host.playerSays("Pause playback") }
        XCTAssertTrue(host.playerSays("Pause playback"), host.dump())

        asr.configureDictationModeSwitchForTesting(ownedLease: nil)
        host.click(try host.point(of: "Let", in: text), throughApplication: true)
        await host.settle(timeout: 2) { (host.playerSecond ?? 9) < 4 }
        XCTAssertLessThan(try XCTUnwrap(host.playerSecond), 4, "After the dictation words lead to their sound again")
    }

    func testAnEstimatedPlaceSaysSo() async throws {
        let (_, host) = try await self.open(isStoredByLine: true)
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: Self.spoken), host.dump())
        host.click(try host.point(of: "please", in: text), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays("Pause playback") }
        XCTAssertTrue(host.playerSays("Approximate place"), host.dump())
        XCTAssertTrue((3...8).contains(try XCTUnwrap(host.playerSecond)))
        // The first word of the line has a time.
        host.click(try host.point(of: "Let", in: text), throughApplication: true)
        await host.settle(timeout: 2) { !host.playerSays("Approximate place") }
        XCTAssertFalse(host.playerSays("Approximate place"), host.dump())
    }

    func testAMeetingWithoutItsSoundIsOnlyCorrected() async throws {
        let (_, host) = try await self.open { $0.retention.audioDeletedAt = Date() }
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: Self.spoken), host.dump())
        XCTAssertEqual(text.toolTip, AppLocalization.text("Double-click a word or drag across a phrase to correct it."))
        host.click(try host.point(of: "start", in: text), throughApplication: true)
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.2)
        XCTAssertNil(host.player, "There is nothing to play")
        XCTAssertNil(host.correctionField)
        XCTAssertEqual(text.chosenRange, (text.string as NSString).range(of: "start"), "The keyboard goes on from the word")
        let field = try await host.openCorrection(of: "start", in: text)
        XCTAssertEqual(field.stringValue, "start")
    }

    /// The meeting still names its sound, but the file is gone. The player says so, and correcting goes on.
    func testALostRecordingIsToldAndTheWordIsStillCorrected() async throws {
        let (model, host) = try await self.open()
        defer { host.close() }
        let directory = try await MeetingSessionStore.shared.sessionDirectory(for: model.meeting.id)
        for chunk in model.meeting.audioTracks.flatMap(\.chunks) {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(chunk.relativeFilePath))
        }
        let reason = "This audio chunk is unavailable. Its recording may have been deleted or its timing could not be verified."
        let text = try XCTUnwrap(host.transcript(showing: Self.spoken), host.dump())
        host.click(try host.point(of: "books", in: text), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays(reason) }
        XCTAssertTrue(host.playerSays(reason), host.dump())
        XCTAssertFalse(host.playerSays("Pause playback"))

        await host.settle(timeout: NSEvent.doubleClickInterval + 0.2)
        let field = try await host.openCorrection(of: "books", in: text)
        XCTAssertEqual(field.stringValue, "books")
        try host.type("records", into: field)
        host.pressReturn()
        await host.settle(timeout: 5) { host.transcript(showing: "Let us start with queue records today please") != nil }
        XCTAssertNotNil(host.transcript(showing: "Let us start with queue records today please"), host.dump())
    }
}
