import AppKit
@testable import FluidVoice_Debug
import CoreMedia
import SwiftUI
import XCTest

/// Pichi: while a saved meeting is listened to, its page marks the word being said and stays with it.
@MainActor
final class MeetingTranscriptListeningTests: XCTestCase {
    private typealias Recording = MeetingWholeRecordingTests

    /// What two people say at once is read in turns, so Ada's sentence stands in two paragraphs.
    private static let ada = "Let us start with", rest = "queue books today please"

    private struct Page: View {
        let meeting: MeetingSession
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }

        var body: some View {
            MeetingResultCanvas(
                session: self.meeting, isQuiescent: true, canUndo: false, notes: self.notes,
                onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
                onEditTranscriptSegments: { _, _ in nil }, onNameUnknownSegment: { _, _ in }, onUndo: { false },
                onRenameSession: { _ in }, onAssignSpeakers: { _ in nil }, onClose: nil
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

    private func open(_ meeting: MeetingSession, showing text: String, height: CGFloat = 900) async -> PichiMeetingUIHost {
        PichiHostedAccessibility.turnOn(for: self)
        addTeardownBlock { try? await MeetingSessionStore.shared.delete(id: meeting.id) }
        let host = PichiMeetingUIHost(Page(meeting: meeting), size: NSSize(width: 1000, height: height))
        await host.settle(timeout: 5) { host.transcript(showing: text) != nil }
        return host
    }

    /// The words that are lit, from top to bottom.
    private func lit(_ host: PichiMeetingUIHost) -> [String] {
        self.lights(host).compactMap { light in
            guard let text = light.text?.view, let word = light.spoken else { return nil }
            return (text.string as NSString).substring(with: word)
        }
    }

    private func lights(_ host: PichiMeetingUIHost) -> [SpokenLightView] {
        host.descendants(SpokenLightView.self).filter { $0.spoken != nil }.sorted { host.frameInWindow($0).minY > host.frameInWindow($1).minY }
    }

    private func wait(_ host: PichiMeetingUIHost, _ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let isMet = await host.settle(timeout: 15, until: condition)
        XCTAssertTrue(isMet, "\(what), lit: \(self.lit(host)), second \(host.playerSecond ?? -1)", file: file, line: line)
    }

    private func press(_ label: String, on host: PichiMeetingUIHost) throws {
        let button = try XCTUnwrap(AccessibilityTree.element(labeled: AppLocalization.text(label), under: host.player ?? host.view), label)
        AccessibilityTree.press(button)
    }

    // MARK: - The page

    func testAllLightsUseTheSameMomentIncludingTheEndOfAnOverlap() {
        let listening = MeetingTranscriptListening()
        func paragraph(_ text: String, until end: Int64) -> MeetingTranscriptListening.Paragraph {
            let word = MeetingTranscriptSegment(
                id: UUID(),
                start: .init(value: 0, timescale: 1),
                end: .init(value: end, timescale: 1),
                sourceTrackID: UUID(),
                speakerID: nil,
                text: text,
                revision: 0,
                status: .final,
                overlap: .none,
                completeness: .complete
            )
            return .init(segments: [word])
        }
        let primary = paragraph("First", until: 4), other = paragraph("Second", until: 2)
        let before = MeetingTranscriptListening.Moment(position: Double(2).nextDown, segment: primary.id, isWholeRecording: true)
        XCTAssertEqual(listening.spoken(in: primary, at: before), NSRange(location: 0, length: 5))
        XCTAssertEqual(listening.spoken(in: other, at: before), NSRange(location: 0, length: 6))
        let boundary = MeetingTranscriptListening.Moment(position: 2, segment: primary.id, isWholeRecording: true)
        XCTAssertNil(listening.spoken(in: other, at: boundary))
        XCTAssertNotNil(listening.spoken(in: primary, at: boundary))
        XCTAssertNil(listening.spoken(in: other, at: .init(position: 1, segment: primary.id, isWholeRecording: false)))
        XCTAssertNil(listening.spoken(in: primary, at: nil))
    }

    func testTheSoundGoesOnThroughBothVoicesAndTheirWordsAreLit() async throws {
        let host = try await self.open(Recording.recording(in: MeetingSessionStore.shared), showing: Self.ada)
        defer { host.close() }
        let ada = try XCTUnwrap(host.transcript(showing: Self.ada), host.dump()), grace = try XCTUnwrap(host.transcript(showing: Recording.grace), host.dump())
        let rest = try XCTUnwrap(host.transcript(showing: Self.rest), host.dump())
        XCTAssertEqual(self.lit(host), [])

        host.click(try host.point(of: "us", in: ada), throughApplication: true)
        await self.wait(host, "The clicked word") { self.lit(host) == ["us"] }
        XCTAssertEqual(ada.highlightedRanges, [], "The light alone shows the word")
        await self.wait(host, "Both speak") { self.lit(host) == ["with", "Agreed"] }

        // A word of the other voice starts there, and Ada is heard and lit as well.
        host.click(try host.point(of: "tomorrow", in: grace), throughApplication: true)
        await self.wait(host, "The word of the other voice") { self.lit(host).count == 2 && self.lit(host).contains("tomorrow") }
        await self.wait(host, "Grace has finished") { self.lit(host) == ["queue"] }

        // The end of a paragraph is not the end of the recording.
        host.click(try host.point(of: "please", in: rest), throughApplication: true)
        await self.wait(host, "The next paragraph") { self.lit(host) == ["See"] }
        XCTAssertTrue(host.playerSays("Pause playback"))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond), 8)

        try self.press("Pause playback", on: host)
        await self.wait(host, "The pause") { host.playerSays("Play recording") }
        let word = self.lit(host)
        await host.settle(timeout: 0.6) { false }
        XCTAssertEqual(self.lit(host), word, "A pause keeps the place")

        try await host.closePlayer()
        await self.wait(host, "The light goes with the player") { self.lit(host) == [] }
    }

    /// One wave for the whole call: what lies under its line is lit, and a paused recording stays paused.
    func testTheWaveShowsTheWordAtItsPlace() async throws {
        let host = try await self.open(Recording.recording(in: MeetingSessionStore.shared), showing: Self.ada)
        defer { host.close() }
        let ada = try XCTUnwrap(host.transcript(showing: Self.ada), host.dump())
        host.click(try host.point(of: "Let", in: ada), throughApplication: true)
        await self.wait(host, "The sound") { host.playerSays("Pause playback") }
        try self.press("Pause playback", on: host)
        await self.wait(host, "The pause") { host.playerSays("Play recording") }

        let wave = try XCTUnwrap(host.centers(ofControlsLabelled: "Recording position").first, host.dump())
        host.click(wave, throughApplication: true)
        await self.wait(host, "The word in the middle of thirteen seconds") { self.lit(host) == ["today"] }
        XCTAssertTrue((6...7).contains(try XCTUnwrap(host.playerSecond)))
        try self.press("Back 5 seconds", on: host)
        // A word so short is said at the end of its long second, so the one before it is still lit.
        await self.wait(host, "Five seconds before") { self.lit(host) == ["Let"] }
        XCTAssertEqual(host.playerSecond, 1)
        XCTAssertTrue(host.playerSays("Play recording"))
    }

    /// A recording that has only one track whose clock ran apart from the words plays by paragraph, as it did.
    func testAParagraphStillPlaysWhereTheWholeRecordingCannot() async throws {
        var meeting = try await Recording.recording(in: MeetingSessionStore.shared, voices: 1)
        meeting.audioTracks[0].clockDrift = .init(cumulativeAbsorbedSeconds: 0, elapsedValidHostSeconds: 100, eligible: true)
        XCTAssertFalse(MeetingSegmentPlaybackPlan.hasWholeRecording(meeting, with: meeting.audioTracks[0].id))
        let host = await self.open(meeting, showing: Self.ada)
        defer { host.close() }
        let ada = try XCTUnwrap(host.transcript(showing: Self.ada), host.dump())
        host.click(try host.point(of: "start", in: ada), throughApplication: true)
        await self.wait(host, "The player") { host.player != nil && !host.playerSays("Loading…") }
        XCTAssertFalse(host.playerSays("Pause playback"), "The whole recording is not offered")
        XCTAssertFalse(host.playerSays("Play recording"))
    }

    func testTheLightGoesWhileItsWordsAreCorrected() async throws {
        let host = try await self.open(Recording.recording(in: MeetingSessionStore.shared), showing: Self.ada)
        defer { host.close() }
        let ada = try XCTUnwrap(host.transcript(showing: Self.ada), host.dump())
        let rest = try XCTUnwrap(host.transcript(showing: Self.rest), host.dump())
        host.click(try host.point(of: "queue", in: rest), throughApplication: true)
        await self.wait(host, "The word") { self.lit(host).contains("queue") }
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.2) { false }
        let field = try await host.openCorrection(of: "start", in: ada)
        XCTAssertEqual(field.stringValue, "start")
        await self.wait(host, "No light") { self.lit(host) == [] }
        XCTAssertTrue(host.playerSays("Play recording"), "Whoever types does not listen, and can go on later")
    }

    // MARK: - A long call

    /// Sixty sentences of a second each fill three pages.
    private func longCall() async throws -> MeetingSession {
        let store = MeetingSessionStore.shared
        var session = MeetingSession(configuration: .init(
            mode: .inRoom, title: "Synthetic long call", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"),
            audioStorageMode: .retainedFiles), timebase: PichiMeetingUIFixtures.timebase)
        session.profileOwnership = .guest
        try await store.create(session)
        let writer = try MeetingAudioChunkWriter(
            track: .init(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
                         timebase: PichiMeetingUIFixtures.timebase, health: .waiting, chunks: []),
            sessionDirectory: try await store.sessionDirectory(for: session.id), chunkDuration: 60, eventHandler: { _ in })
        for second in 0..<60 {
            let sound = try MeetingCapturePCMConverter.sampleBuffer(
                buffer: PichiMeetingUIFixtures.quietBuffer(seconds: 1), presentationTime: CMTime(value: CMTimeValue(second), timescale: 1))
            while !writer.enqueue(sound) { try await Task.sleep(for: .milliseconds(5)) }
        }
        session.audioTracks = await [writer.stop()]
        session.state = .completed
        session.endedAt = session.startedAt.addingTimeInterval(60)
        session = PichiMeetingUIFixtures.withTranscript(session, texts: (0..<60).map(self.sentence))
        for index in session.transcriptSegments.indices {
            session.transcriptSegments[index].start = .init(value: Int64(index) * 1000, timescale: 1000)
            session.transcriptSegments[index].end = .init(value: Int64(index) * 1000 + 900, timescale: 1000)
            session.transcriptSegments[index].nativeTiming = .init(start: Double(index), end: Double(index) + 0.9)
            session.transcriptSegments[index].sourceTrackID = session.audioTracks[0].id
            session.transcriptSegments[index].speakerID = session.speakers[index % 2].id
        }
        try await store.save(session)
        return session
    }

    private func sentence(_ index: Int) -> String { "Sentence number \(index)." }

    private func inSight(_ index: Int, on host: PichiMeetingUIHost) -> Bool {
        guard let text = host.transcript(showing: self.sentence(index)), let clip = text.enclosingScrollView?.contentView else { return false }
        return clip.bounds.contains(text.convert(text.bounds, to: clip))
    }

    private func isLit(_ index: Int, on host: PichiMeetingUIHost) -> Bool {
        self.lights(host).contains { $0.text?.view?.string == self.sentence(index) }
    }

    /// As a hand on the trackpad does.
    private func scroll(_ scroll: NSScrollView, to place: CGFloat) {
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.setBoundsOrigin(NSPoint(x: scroll.contentView.bounds.minX, y: place))
        scroll.reflectScrolledClipView(scroll.contentView)
        center.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    func testThePageFollowsTheVoiceUntilTheReaderMovesItAway() async throws {
        let host = try await self.open(self.longCall(), showing: self.sentence(0), height: 700)
        defer { host.close() }
        let first = try XCTUnwrap(host.transcript(showing: self.sentence(0)), host.dump()), page = try XCTUnwrap(first.enclosingScrollView)
        host.click(try host.point(of: "Sentence", in: first), throughApplication: true)
        await self.wait(host, "The sound") { host.playerSays("Pause playback") }
        for _ in 0..<3 { try self.press("Forward 5 seconds", on: host) }
        await self.wait(host, "The page comes along") { (15...17).contains { self.isLit($0, on: host) && self.inSight($0, on: host) } }
        XCTAssertGreaterThan(page.contentView.bounds.minY, 0)

        await host.settle(timeout: 0.6) { false }
        self.scroll(page, to: 0)
        await host.settle(timeout: 0.9) { false }
        XCTAssertEqual(page.contentView.bounds.minY, 0, "Someone who reads elsewhere is left there")
        await host.settle(timeout: 0.9) { false }
        XCTAssertEqual(page.contentView.bounds.minY, 0)

        try self.press("Back 5 seconds", on: host)
        await self.wait(host, "A chosen moment brings the page back") { (10...16).contains { self.isLit($0, on: host) && self.inSight($0, on: host) } }
        await self.wait(host, "And it follows again") { page.contentView.bounds.minY > 0 }
    }

    func testThePagesTurnWithTheVoiceAndNotBackForTheReader() async throws {
        let host = try await self.open(self.longCall(), showing: self.sentence(0), height: 700)
        defer { host.close() }
        let first = try XCTUnwrap(host.transcript(showing: self.sentence(0)), host.dump())
        XCTAssertNil(host.transcript(showing: self.sentence(26)), "It is on the next page")
        host.click(try host.point(of: "Sentence", in: first), throughApplication: true)
        await self.wait(host, "The sound") { host.playerSays("Pause playback") }
        for _ in 0..<4 { try self.press("Forward 5 seconds", on: host) }
        await self.wait(host, "The last sentences of the page") { (20...23).contains { self.isLit($0, on: host) } }
        await self.wait(host, "The next page") { (24...30).contains { self.isLit($0, on: host) && self.inSight($0, on: host) } }

        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element("meeting-transcript-page-back", under: host.view), host.dump()))
        await self.wait(host, "The page before") { host.transcript(showing: self.sentence(0)) != nil }
        await host.settle(timeout: 0.9) { false }
        await host.settle(timeout: 0.9) { false }
        XCTAssertNotNil(host.transcript(showing: self.sentence(0)), "The reader has turned back and stays there")
        XCTAssertEqual(self.lit(host), [])
        let visible = host.descendants(SpokenLightView.self)
        let listening = try XCTUnwrap(visible.compactMap(\.listening).first)
        XCTAssertFalse(listening.isFollowing)
        XCTAssertTrue(listening.cachedParagraphIDs.isSubset(of: Set(visible.compactMap { $0.paragraph?.id })),
                      "The hidden page must not collect word ranges while playback continues")

        try self.press("Forward 5 seconds", on: host)
        await self.wait(host, "The page of the chosen moment") { (28...45).contains { self.isLit($0, on: host) && self.inSight($0, on: host) } }

        // A reused row must reveal the selected line even if no later playback tick arrives.
        let beforeSeek = Set(host.descendants(SpokenLightView.self).map(ObjectIdentifier.init))
        try self.press("Pause playback", on: host)
        await self.wait(host, "Paused") { host.playerSays("Play recording") }
        for _ in 0..<6 { try self.press("Back 5 seconds", on: host) }
        await self.wait(host, "A word on the first page is lit again") { (0...16).contains { self.isLit($0, on: host) && self.inSight($0, on: host) } }
        let afterSeek = Set(host.descendants(SpokenLightView.self).map(ObjectIdentifier.init))
        XCTAssertFalse(afterSeek.isDisjoint(with: beforeSeek))
        XCTAssertTrue(host.playerSays("Play recording"))
    }

    // MARK: - The light

    private struct Light {
        let host: PichiMeetingUIHost
        let view: SpokenLightView
        let text: DictionarySelectableTextView
        let words: NSString
    }

    private struct Lines: View {
        let paragraph: MeetingTranscriptExporter.DisplayParagraph
        @StateObject private var listening = MeetingTranscriptListening()
        @StateObject private var words = TranscriptTextReference()
        @State private var status: TranscriptCorrectionStatus?

        var body: some View {
            CorrectableTranscriptText(text: self.paragraph.text, identity: "lines", status: self.$status, showsOffer: false) { _, _ in nil }
                .environment(\.transcriptTextReference, self.words)
                .background { MeetingSpokenLight(listening: self.listening, paragraph: self.paragraph, start: { 0 }).behind(self.words) }
                .padding(20)
        }
    }

    private func light(dark: Bool = false) async throws -> Light {
        var segment = MeetingTranscriptSegment(
            id: UUID(), start: .init(value: 0, timescale: 1000), end: .init(value: 8000, timescale: 1000), sourceTrackID: UUID(), speakerID: nil,
            text: Recording.ada, revision: 0, status: .final, overlap: .none, completeness: .complete)
        segment.nativeTiming = .init(start: 0, end: 8)
        let host = PichiMeetingUIHost(Lines(paragraph: .init(segments: [segment])), size: NSSize(width: 220, height: 200), dark: dark)
        await host.settle(timeout: 5) { host.descendants(SpokenLightView.self).first?.bounds.isEmpty == false && host.transcript(showing: Recording.ada) != nil }
        let view = try XCTUnwrap(host.descendants(SpokenLightView.self).first, host.dump())
        view.isMotionReduced = { false }
        return try Light(host: host, view: view, text: XCTUnwrap(host.transcript(showing: Recording.ada)), words: Recording.ada as NSString)
    }

    private func layers(of view: SpokenLightView) -> [CALayer] { view.layer?.sublayers?.last?.sublayers ?? [] }

    func testTheLightRestsOnAWordAndDartsToTheNextOne() async throws {
        let light = try await self.light(), view = light.view
        defer { light.host.close() }
        view.show(light.words.range(of: "Let"), animated: true)
        let first = try XCTUnwrap(view.place)
        XCTAssertLessThan(first.width, 60, "One word and not its line")
        // The light lies under the word where the text draws it.
        let word = light.text.convert(try XCTUnwrap(light.text.boxes(of: light.words.range(of: "Let")).first), to: view)
        XCTAssertTrue(first.contains(word.insetBy(dx: 1, dy: 1)), "\(first) \(word)")

        view.show(light.words.range(of: "us"), animated: true)
        let next = try XCTUnwrap(view.place)
        XCTAssertEqual(next.minY, first.minY, accuracy: 1)
        XCTAssertGreaterThan(next.minX, first.maxX - 8)
        XCTAssertEqual(self.layers(of: view).count, 3, "Within a line nothing is left behind")
        XCTAssertTrue(self.layers(of: view).allSatisfy { $0.animation(forKey: "position") != nil && $0.frame == next && $0.opacity > 0 })
        await self.wait(light.host, "It comes to rest") { self.layers(of: view).allSatisfy { $0.animationKeys()?.isEmpty != false } }

        // The next line.
        let below = try XCTUnwrap(["queue", "books", "today", "please"].first {
            (light.text.boxes(of: light.words.range(of: $0)).first?.minY ?? 0) > word.height / 2
        })
        view.show(light.words.range(of: below), animated: true)
        XCTAssertGreaterThan(try XCTUnwrap(view.place).minY, next.minY + 5)
        XCTAssertEqual(self.layers(of: view).count, 4, "It leaves one line while it comes into the other")
        await self.wait(light.host, "The old one goes") { self.layers(of: view).count == 3 }

        view.show(nil, animated: true)
        XCTAssertNil(view.place)
        XCTAssertNil(view.spoken)
        XCTAssertTrue(self.layers(of: view).allSatisfy { $0.opacity == 0 })
    }

    func testAReusedLightDropsThePreviousParagraphAndSliceImmediately() async throws {
        let light = try await self.light(), view = light.view
        defer { light.host.close() }
        let paragraph = try XCTUnwrap(view.paragraph)
        let lines = try XCTUnwrap(view.layer?.sublayers?.first as? CAShapeLayer)
        view.show(light.words.range(of: "Let"), animated: true)
        view.set(paragraph, from: { 0 })
        XCTAssertNotNil(view.place, "Repainting the same text keeps its light")
        view.show(light.words.range(of: "please"), animated: true)
        XCTAssertGreaterThan(self.layers(of: view).count, 3)
        view.set(paragraph, from: { 4 })
        XCTAssertNil(view.spoken)
        XCTAssertNil(view.place)
        XCTAssertEqual(self.layers(of: view).count, 3)
        XCTAssertTrue(self.layers(of: view).allSatisfy { $0.opacity == 0 && $0.animationKeys()?.isEmpty != false })

        view.show(NSRange(location: 4, length: light.words.length), animated: true)
        XCTAssertNotNil(lines.path)
        var next = paragraph.firstSegment
        next.id = UUID()
        view.set(.init(segments: [next]), from: { 4 })
        XCTAssertNil(view.spoken)
        XCTAssertNil(lines.path)
        XCTAssertEqual(lines.opacity, 0)
        XCTAssertTrue(lines.animationKeys()?.isEmpty != false)
    }

    func testReducedMotionShowsTheLightWithoutMovement() async throws {
        let light = try await self.light(dark: true), view = light.view
        defer { light.host.close() }
        view.isMotionReduced = { true }
        view.show(light.words.range(of: "Let"), animated: true)
        view.show(light.words.range(of: "please"), animated: true)
        XCTAssertEqual(self.layers(of: view).count, 3)
        XCTAssertTrue(self.layers(of: view).allSatisfy { $0.animation(forKey: "position") == nil && $0.animation(forKey: "bounds") == nil && $0.frame == view.place })
    }

    /// A piece whose words have no times is lit as a whole, line by line.
    func testSeveralLinesAreLitWithoutTheMovingLight() async throws {
        let light = try await self.light(), view = light.view
        defer { light.host.close() }
        view.show(NSRange(location: 0, length: light.words.length), animated: false)
        XCTAssertNil(view.place)
        let lines = try XCTUnwrap(view.layer?.sublayers?.first as? CAShapeLayer)
        XCTAssertEqual(lines.opacity, 1)
        XCTAssertGreaterThan(try XCTUnwrap(lines.path).boundingBox.height, 30)
        view.show(light.words.range(of: "us"), animated: false)
        XCTAssertEqual(lines.opacity, 0)
        XCTAssertNotNil(view.place)
        view.show(NSRange(location: 0, length: light.words.length + 5), animated: false)
        XCTAssertNil(view.spoken, "Words of another page")
    }

    func testTheStepBetweenTwoLines() {
        let word = CGRect(x: 100, y: 10, width: 40, height: 20)
        XCTAssertGreaterThan(SpokenLight.step(from: nil, to: word) ?? 0, 0, "It comes in from the side it reads from")
        XCTAssertNil(SpokenLight.step(from: word, to: word.offsetBy(dx: 50, dy: 0)))
        let down = SpokenLight.step(from: word, to: word.offsetBy(dx: -90, dy: 24)), up = SpokenLight.step(from: word, to: word.offsetBy(dx: 0, dy: -24))
        XCTAssertGreaterThan(down ?? 0, 0)
        XCTAssertLessThan(up ?? 0, 0)
    }
}
