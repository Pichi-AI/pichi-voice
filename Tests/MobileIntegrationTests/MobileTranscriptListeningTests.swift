@preconcurrency import AVFoundation
import CoreMedia
@testable import PichiVoiceMobile
import XCTest

/// Following the sound in the text: the real store, player and text view on a quiet synthetic recording.
@MainActor
final class MobileTranscriptListeningTests: XCTestCase {
    private typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph

    // MARK: - Phrases

    func testAPhraseEndsWithItsSentenceOrAPause() {
        let paragraph = self.paragraph([
            ("Добрый", 0, 0.4), ("день.", 0.5, 0.9), ("»", 0.9, 0.9), ("Начнём", 1.2, 1.5), ("с", 1.6, 1.7), ("планов", 3.0, 3.4), ("на", 3.5, 3.6),
        ])
        let phrases = MobileTranscriptPhrases(paragraph)
        XCTAssertEqual(phrases.phrases.map { self.text($0.place, in: paragraph) }, ["Добрый день.»", "Начнём с", "планов на"])
        XCTAssertEqual(phrases.phrases.map(\.start), [0, 1.2, 3.0])
        for (time, phrase) in [(-1, 0), (0, 0), (1.0, 0), (1.2, 1), (2.8, 1), (3.0, 2), (60, 2)] as [(Double, Int)] {
            XCTAssertEqual(phrases.place(at: time), phrases.phrases[phrase].place, "\(time)")
        }
        // Whichever word is asked for, its own phrase shows.
        for (word, start) in [("Добрый", 0), ("Начнём", 1.2), ("планов", 3.0)] as [(String, Double)] {
            let place = (paragraph.text as NSString).range(of: word), time = phrases.time(of: place)
            XCTAssertEqual(time ?? -9, start - MobileTranscriptPhrases.lead, accuracy: 0.001)
            XCTAssertEqual(time.flatMap(phrases.place).map { NSIntersectionRange($0, place) }, place)
        }
    }

    func testAWordOfALongRowIsGuessedAndACorrectedOneKeepsItsTime() {
        let long = self.paragraph([("Один два три четыре", 10, 20)]), phrases = MobileTranscriptPhrases(long)
        XCTAssertEqual(phrases.time(of: (long.text as NSString).range(of: "Один")) ?? 0, 9.9, accuracy: 0.001)
        XCTAssertEqual(phrases.time(of: (long.text as NSString).range(of: "три")) ?? 0, 10 + 10 * 9.0 / 19 - 0.1, accuracy: 0.001)

        // "при габалин" became one word, so its second row is empty.
        let corrected = self.paragraph([("Прегабалин", 0, 0.4), ("", 0.4, 0.8), ("утром.", 1, 1.4)])
        XCTAssertEqual(MobileTranscriptPhrases(corrected).phrases.map { self.text($0.place, in: corrected) }, [corrected.text])
        XCTAssertEqual(MobileTranscriptPhrases(corrected).time(of: (corrected.text as NSString).range(of: "утром")) ?? 0, 0.9, accuracy: 0.001)
        XCTAssertNil(MobileTranscriptPhrases(self.paragraph([("", 0, 1)])).place(at: 0))
    }

    func testTimeWithoutSoundIsLeftOut() {
        let stretches = [
            MeetingSegmentPlaybackPlan.Stretch(position: 10, elapsed: 0, duration: 5), .init(position: 20, elapsed: 5, duration: 5),
        ]
        for (elapsed, position) in [(0, 10), (4, 14), (5, 20), (7, 22), (10, 25), (11, 25)] as [(Double, Double)] {
            XCTAssertEqual(MeetingSegmentPlaybackPlan.position(at: elapsed, in: stretches), position)
        }
        for (position, elapsed) in [(9, 0), (14, 4), (17, 5), (22, 7), (30, 10)] as [(Double, Double)] {
            XCTAssertEqual(MeetingSegmentPlaybackPlan.elapsed(at: position, in: stretches), elapsed)
        }
        XCTAssertNil(MeetingSegmentPlaybackPlan.position(at: 1, in: []))
        XCTAssertEqual(MeetingSegmentPlaybackPlan.elapsed(at: 1, in: []), 0)
    }

    // MARK: - The page

    func testATouchedWordPlaysFromThereAndIsCorrectedOnlyWhenNothingPlays() async throws {
        let page = try await Page(self)
        defer { page.close() }
        let first = page.views[0], second = page.views[1]
        let day = try page.place(of: "день", in: 0), plans = try page.place(of: "планов", in: 0), later = try page.place(of: "завтра", in: 1)

        first.touch(day)
        XCTAssertEqual(first.marked, day, "Nothing plays, so the word is there to be corrected")
        XCTAssertNil(first.spoken)
        XCTAssertNil(page.playback.activeSegmentID)
        try await page.wait("the menu") { first.menu != nil }
        first.menu?.contextMenuInteraction?.dismissMenu()
        try await page.wait("the menu to close") { first.menu == nil && first.marked == nil }

        page.play(0)
        first.touch(plans)
        XCTAssertNil(first.marked, "Even a player that still loads makes a touch a move")
        try await page.wait("the sound") { page.playback.progress.isPlaying }
        try await page.wait("the phrase of the word") { page.spoken(0) == "Начнём с планов." }
        let position = try XCTUnwrap(page.playback.position)
        XCTAssertEqual(position, 3.0, accuracy: 0.8)
        XCTAssertNil(second.spoken)

        first.touch(day)
        try await page.wait("the phrase before") { page.spoken(0) == "Добрый день." }
        XCTAssertTrue(page.playback.progress.isPlaying)
        XCTAssertLessThan(page.playback.position ?? 9, 1.5)
        XCTAssertNil(first.menu)
        XCTAssertNil(first.textView(first.textView, editMenuForTextIn: day, suggestedActions: []), "Selected words are not corrected either")
        try await page.wait("the text to follow the sound") { page.spoken(0) == "Начнём с планов." }

        second.touch(later)
        try await page.wait("the other paragraph") { page.spoken(1) == "Остальное завтра." && first.spoken == nil }
        XCTAssertEqual(page.playback.activeSegmentID, page.paragraphs[1].id)
        try await page.wait("its sound") { page.playback.progress.isPlaying }

        page.playback.togglePause()
        XCTAssertEqual(page.spoken(1), "Остальное завтра.", "A pause keeps the place")
        second.touch(later)
        XCTAssertEqual(second.marked, later)
        XCTAssertFalse(page.playback.progress.isPlaying)
        try await page.wait("the menu") { second.menu != nil }
        second.menu?.contextMenuInteraction?.dismissMenu()
        try await page.wait("the menu to close") { second.menu == nil }

        page.playback.stop()
        try await page.wait("the mark to go") { second.spoken == nil }
        XCTAssertNil(page.playback.position)
    }

    func testTheMarkLeavesWhenTheSoundEndsAndAPersonWithoutSightStartsAParagraph() async throws {
        let page = try await Page(self)
        defer { page.close() }
        var opened = 0
        page.views.forEach { $0.opens { opened += 1 } }
        page.play(0)
        try await page.wait("the sound") { page.playback.progress.isPlaying }
        XCTAssertTrue(page.views[1].accessibilityActivate())
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(page.playback.activeSegmentID, page.paragraphs[1].id)
        try await page.wait("the first phrase") { page.spoken(1) == "Хорошо." }
        try page.views[1].touch(page.place(of: "завтра", in: 1))
        try await page.wait("the end") { page.playback.progress.elapsed > 0 && !page.playback.progress.isPlaying && !page.playback.isLoading }
        try await page.wait("the mark to go") { page.views[1].spoken == nil }
        XCTAssertTrue(page.views[1].accessibilityActivate())
        XCTAssertEqual(opened, 1)
    }

    /// A call or unplugged headphones: the system pauses the player, and a touched word is corrected again.
    func testAPauseByTheSystemEndsListening() async throws {
        let page = try await Page(self)
        defer { page.close() }
        page.play(0)
        try await page.wait("the sound") { page.playback.player?.timeControlStatus == .playing }
        page.playback.player?.pause()
        try await page.wait("the pause") { !page.playback.progress.isPlaying }
        XCTAssertNotNil(page.playback.activeSegmentID, "the player stays where it was")
        let elapsed = page.playback.progress.elapsed
        page.playback.togglePause()
        try await page.wait("the sound again") { page.playback.progress.elapsed > elapsed }
        XCTAssertTrue(page.playback.progress.isPlaying)
    }

    func testTheSoundGoesOnThroughTheParagraphsAndTheSliderCoversTheRecording() async throws {
        let page = try await Page(self)
        defer { page.close() }
        let playback = page.playback, first = page.paragraphs[0].id, second = page.paragraphs[1].id
        page.play(0)
        XCTAssertTrue(playback.isWholeRecording)
        try await page.wait("the sound") { playback.progress.elapsed > 0.1 }
        XCTAssertEqual(playback.progress.duration, 8, accuracy: 0.05)

        playback.seek(to: 4.4)
        XCTAssertEqual(playback.activeSegmentID, first)
        try await page.wait("the next paragraph") { page.spoken(1) == "Хорошо." && page.spoken(0) == nil }
        XCTAssertTrue(playback.progress.isPlaying, "The end of a paragraph is not the end of the recording")
        XCTAssertEqual(playback.activeSegmentID, second)

        playback.togglePause()
        playback.seek(to: 2.3)
        try await page.wait("the phrase under the slider") { page.spoken(0) == "Начнём с планов." && page.spoken(1) == nil }
        XCTAssertEqual(playback.activeSegmentID, first)
        XCTAssertFalse(playback.progress.isPlaying, "A paused recording stays paused")
        playback.skip(by: 5)
        XCTAssertEqual(playback.progress.elapsed, 7.3, accuracy: 0.001)
        XCTAssertEqual(playback.activeSegmentID, second)
        playback.skip(by: 5)
        XCTAssertEqual(playback.progress.elapsed, playback.progress.duration)
        playback.togglePause()
        try await page.wait("the beginning again") { playback.progress.elapsed > 0.1 && playback.progress.elapsed < 4 }
        XCTAssertEqual(playback.activeSegmentID, first)
        XCTAssertTrue(playback.progress.isPlaying)
        playback.stop()
        XCTAssertFalse(playback.isWholeRecording)
    }

    func testThePageKeepsThePhraseInSightUntilItIsMovedAway() async throws {
        let page = try await Page(self)
        defer { page.close() }
        func isInSight(_ paragraph: Int) -> Bool { page.scroll.bounds.contains(page.views[paragraph].frame) }
        page.part()
        page.play(0)
        try await page.wait("the sound") { page.playback.progress.elapsed > 0.1 }
        XCTAssertTrue(isInSight(0))
        page.playback.seek(to: 4.6)
        try await page.wait("the page to follow") { isInSight(1) }

        page.playback.seek(to: 3.6)
        try await page.wait("the page to come back") { isInSight(0) }
        page.drag(to: 1500)
        try await page.wait("the person to have moved the page") { !page.following.isFollowing }
        page.scroll.isHeld = false
        try await page.wait("the next paragraph") { page.spoken(1) != nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(page.scroll.contentOffset.y, 1500, "Someone who reads elsewhere is left there")
        page.playback.skip(by: 0.2)
        try await page.wait("a chosen moment to bring the page back") { isInSight(1) && page.following.isFollowing }
    }

    /// Back again while the page has only begun to leave: the phrase is still in sight then, and has to stay there.
    func testThePageDoesNotLeaveForAPlaceThatIsNoLongerChosen() async throws {
        let page = try await Page(self)
        defer { page.close() }
        page.part()
        page.play(0)
        try await page.wait("the sound") { page.playback.progress.elapsed > 0.1 }
        page.playback.togglePause()
        page.scroll.whenSetOff = { page.playback.seek(to: 3.6) }
        page.playback.seek(to: 6)
        try await page.wait("the page to set off") { page.scroll.whenSetOff == nil }
        try await page.wait("the phrase before") { page.spoken(0) == "Начнём с планов." }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(page.scroll.bounds.contains(page.views[0].frame), "The page is at \(page.scroll.contentOffset.y)")
    }

    func testWhatIsReadDuringAPauseOrTypedIntoIsNotLeftForTheVoice() async throws {
        let page = try await Page(self)
        defer { page.close() }
        page.part()
        page.play(0)
        try await page.wait("the sound") { page.playback.progress.elapsed > 0.1 }
        page.playback.togglePause()
        page.playback.seek(to: 4.4)
        try await page.wait("the moment") { page.spoken(0) == "Начнём с планов." }
        page.drag(to: 1500)
        XCTAssertFalse(page.following.isFollowing)
        page.scroll.isHeld = false
        page.playback.togglePause()
        try await page.wait("the next paragraph") { page.spoken(1) != nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(page.scroll.contentOffset.y, 1500)

        // Paused, so a slow machine does not reach the next paragraph before the page has come to rest.
        if page.playback.progress.isPlaying { page.playback.togglePause() }
        page.playback.seek(to: 4.4)
        try await page.wait("the page to come back") { page.scroll.bounds.contains(page.views[0].frame) }
        // It still moves for a moment after that; how long is not what is asked here.
        page.scroll.setContentOffset(.zero, animated: false)
        page.following.isHeld = true
        page.playback.togglePause()
        try await page.wait("the next paragraph again") { page.spoken(1) != nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(page.scroll.contentOffset.y, 0, "A field that is typed into stays")
    }

    func testParagraphsThatChangeWhileTheSoundGoesOnAreFollowed() async throws {
        let page = try await Page(self)
        defer { page.close() }
        let playback = page.playback, first = page.paragraphs[0].id, second = page.paragraphs[1].id
        page.play(0)
        try await page.wait("the sound") { playback.progress.elapsed > 0.1 }
        playback.togglePause()
        playback.seek(to: 3)
        XCTAssertEqual(playback.activeSegmentID, first)
        playback.show(places: [.init(segmentID: first, start: 0), .init(segmentID: second, start: 2)], of: MeetingSessionID())
        XCTAssertEqual(playback.activeSegmentID, first, "Another recording")
        playback.show(places: [.init(segmentID: first, start: 0), .init(segmentID: second, start: 2)], of: page.session.id)
        XCTAssertEqual(playback.activeSegmentID, second)
        XCTAssertEqual(playback.progress.elapsed, 3, accuracy: 0.001)
    }

    /// A long page holds only the paragraphs near the screen.
    func testAParagraphThatIsNotOnThePageYetIsBrought() async throws {
        let page = try await Page(self)
        defer { page.close() }
        var brought: [MeetingTranscriptSegmentID] = []
        page.following.bring = { brought.append($0) }
        page.part()
        page.views[1].removeFromSuperview()
        page.play(0)
        try await page.wait("the sound") { page.playback.progress.elapsed > 0.1 }
        page.playback.togglePause()
        page.playback.seek(to: 7.2)
        try await page.wait("the call for the paragraph") { !brought.isEmpty }
        XCTAssertEqual(brought, [page.paragraphs[1].id])
        page.scroll.addSubview(page.views[1])
        page.views[1].follows(page.playback, on: page.following) { _ in }
        page.views[1].setNeedsLayout()
        try await page.wait("the phrase in sight") { page.scroll.bounds.contains(page.views[1].frame) }
        XCTAssertEqual(page.spoken(1), "Остальное завтра.")
        XCTAssertEqual(brought.count, 1)
    }

    // MARK: - Helpers

    private func paragraph(_ rows: [(text: String, start: Double, end: Double)]) -> Paragraph {
        Paragraph(segments: rows.map { Self.row($0.text, $0.start, $0.end, track: UUID(), speaker: nil) })
    }

    private func text(_ place: NSRange, in paragraph: Paragraph) -> String { (paragraph.text as NSString).substring(with: place) }

    fileprivate static func row(_ text: String, _ start: Double, _ end: Double, track: UUID, speaker: UUID?) -> MeetingTranscriptSegment {
        var row = MeetingTranscriptSegment(
            id: UUID(), start: .init(value: Int64(start * 1000), timescale: 1000), end: .init(value: Int64(end * 1000), timescale: 1000),
            sourceTrackID: track, speakerID: speaker, text: text, revision: 0, status: .final, overlap: .none, completeness: .complete
        )
        if speaker != nil { row.attributionState = .assigned }
        return row
    }
}

/// Two paragraphs of a saved recording with sound, in a window of their own.
@MainActor
private final class Page {
    let session: MeetingSession
    let playback: MeetingSegmentPlayback
    let words: MobileTranscriptWords
    let views: [MobileTranscriptTextView]
    let following = MobileTranscriptFollowing()
    let scroll = MovedPage()
    private let window: UIWindow
    private weak var previous: UIWindow?
    private let services: AppServices

    var paragraphs: [MeetingTranscriptExporter.DisplayParagraph] { self.words.paragraphs }

    init(_ test: XCTestCase) async throws {
        let name = "MobileTranscriptListening.\(UUID().uuidString)", root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        test.addTeardownBlock { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        let settings = SettingsStore(defaults: defaults), store = MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings"))
        let dictionary = MobileWordDictionary(folder: root.appendingPathComponent("Dictionaries"), settings: settings)
        self.services = AppServices(store: store, settings: settings, wordDictionary: { dictionary })
        self.session = try await Self.recording(in: store)
        self.words = try await MobileTranscriptWords(
            MeetingTranscriptExporter.readingParagraphs(for: self.session), of: self.session,
            coordinator: self.services.meetingSessionCoordinator, dictionary: dictionary
        ) { _ in }
        let playback = MeetingSegmentPlayback(store: store, audioSession: SilentAudioOwner()), session = self.session, words = self.words
        self.playback = playback
        let following = self.following
        following.follow(playback)
        XCTAssertEqual(words.paragraphs.map(\.text), ["Добрый день. Начнём с планов.", "Хорошо. Остальное завтра."])
        self.views = words.paragraphs.enumerated().map { index, paragraph in
            let view = MobileTranscriptTextView(paragraph, words: words)
            view.follows(playback, on: following) {
                playback.play(session: session, trackID: paragraph.firstSegment.sourceTrackID,
                              places: MobileTranscriptPhrases.places(of: words.paragraphs), from: $0)
            }
            view.show(paragraph, in: .init(font: .systemFont(ofSize: 17), spacing: 4, radius: 6, text: .black, accent: .purple))
            view.frame = CGRect(x: 20, y: 160 + CGFloat(index) * 200, width: 300, height: view.height(for: 300))
            return view
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        self.previous = scene.windows.first(where: \.isKeyWindow)
        self.window = UIWindow(windowScene: scene)
        self.window.rootViewController = UIViewController()
        self.window.makeKeyAndVisible()
        self.scroll.frame = self.window.bounds
        self.scroll.contentInsetAdjustmentBehavior = .never
        self.scroll.contentSize = CGSize(width: 340, height: 6000)
        self.window.rootViewController?.view.addSubview(self.scroll)
        self.views.forEach { self.scroll.addSubview($0) }
        self.window.layoutIfNeeded()
    }

    /// The button beside the time of a paragraph.
    func play(_ paragraph: Int) { self.views[paragraph].listen(from: NSRange()) }

    /// A finger also stops the page where its own movement has brought it.
    func drag(to place: CGFloat) {
        self.scroll.isHeld = true
        self.scroll.setContentOffset(CGPoint(x: 0, y: place), animated: false)
    }

    /// Moves a paragraph out of the screen the second one is on.
    func part() { self.views[1].frame.origin.y = 3000 }

    func close() {
        self.playback.stop()
        self.window.isHidden = true
        self.window.rootViewController = nil
        self.previous?.makeKey()
    }

    func place(of word: String, in paragraph: Int) throws -> NSRange {
        let text = self.paragraphs[paragraph].text
        return try NSRange(XCTUnwrap(text.range(of: word)), in: text)
    }

    func spoken(_ paragraph: Int) -> String? {
        self.views[paragraph].spoken.map { (self.paragraphs[paragraph].text as NSString).substring(with: $0) }
    }

    func wait(_ what: String, until isDone: () -> Bool) async throws {
        for _ in 0..<500 where !isDone() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(isDone(), "Waited for \(what)")
    }

    /// Eight seconds of a tone nobody hears.
    private static func recording(in store: MeetingSessionStore) async throws -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(configuration: .init(
            mode: .inRoom, title: "Synthetic listening", languageCode: "ru",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic"), audioStorageMode: .retainedFiles
        ), timebase: timebase)
        try await store.create(session)
        let track = MeetingAudioTrack(
            id: UUID(), kind: .microphone, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic", format: nil,
            timebase: timebase, health: .waiting, chunks: []
        )
        let writer = try await MeetingAudioChunkWriter(
            track: track, sessionDirectory: store.sessionDirectory(for: session.id), chunkDuration: 60, eventHandler: { _ in }
        )
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        for second in 0..<8 {
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            pcm.frameLength = 16_000
            let channel = try XCTUnwrap(pcm.floatChannelData?[0])
            for frame in 0..<16_000 { channel[frame] = 0.001 * sin(Float(frame) * 0.1) }
            XCTAssertTrue(writer.enqueue(try MeetingCapturePCMConverter.sampleBuffer(
                buffer: pcm, presentationTime: CMTime(value: Int64(second) * 16_000, timescale: 16_000)
            )))
            _ = await writer.snapshot()
        }
        session.audioTracks = [await writer.stop()]
        session.speakerLabelsEnabled = true
        session.speakers = ["Анна", "Борис"].map { name in
            var person = MeetingSessionSpeaker(
                id: UUID(), displayName: name, diarizationClusterID: name, trackKind: .microphone, isLocalUser: false, identityCandidates: []
            )
            person.usesCustomDisplayName = true
            return person
        }
        let speakers = session.speakers.map(\.id)
        session.transcriptSegments = [
            ("Добрый", 0.0, 0.5, 0), ("день.", 0.6, 1.0, 0), ("Начнём", 2.0, 2.4, 0), ("с", 2.5, 2.6, 0), ("планов.", 3.0, 5.0, 0),
            ("Хорошо.", 5.2, 5.8, 1), ("Остальное", 6.4, 6.9, 1), ("завтра.", 7.0, 7.9, 1),
        ].map { MobileTranscriptListeningTests.row($0.0, $0.1, $0.2, track: track.id, speaker: speakers[$0.3]) }
        session.state = .completed
        session.transcriptIsComplete = true
        session.endedAt = session.startedAt.addingTimeInterval(8)
        try await store.save(session)
        let saved = try await store.load(id: session.id)
        return try XCTUnwrap(saved)
    }
}

/// A page as if under a finger.
private final class MovedPage: UIScrollView {
    var isHeld = false
    override var isTracking: Bool { self.isHeld }
    /// Runs once, as the page begins to move by itself.
    var whenSetOff: (() -> Void)?

    override func setContentOffset(_ place: CGPoint, animated: Bool) {
        super.setContentOffset(place, animated: animated)
        guard animated, let whenSetOff else { return }
        self.whenSetOff = nil
        whenSetOff()
    }
}

@MainActor
private final class SilentAudioOwner: MeetingPlaybackAudioSessionControlling {
    func activate() throws {}
    func deactivate() {}
}
