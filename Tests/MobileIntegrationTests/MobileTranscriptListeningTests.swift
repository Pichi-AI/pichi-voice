@preconcurrency import AVFoundation
import CoreMedia
@testable import PichiVoiceMobile
import XCTest

/// Following the sound in the text: the real store, player and text view on a quiet synthetic recording.
@MainActor
final class MobileTranscriptListeningTests: XCTestCase {
    private typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph

    // MARK: - Words

    func testEachWordIsMarkedWhileItIsSaidAndThroughThePauseAfterIt() {
        let paragraph = self.paragraph([
            ("Добрый", 0, 0.4), ("«день».", 0.5, 0.9), ("—", 0.9, 0.9), ("Начнём", 1.2, 1.5), ("с", 1.6, 1.7), ("5%", 3.0, 3.4),
        ])
        let words = MeetingSpokenWords(paragraph)
        XCTAssertEqual(words.words.map { self.text($0.place, in: paragraph) }, ["Добрый", "день", "Начнём", "с", "5%"])
        for (time, word) in [(-1, "Добрый"), (0.38, "Добрый"), (0.4, "день"), (1.0, "день"), (1.1, "Начнём"), (1.5, "с"), (2.8, "с"), (60, "5%")]
            as [(Double, String)] {
            XCTAssertEqual(words.place(at: time).map { self.text($0, in: paragraph) }, word, "\(time)")
        }
        // Whichever word is asked for, it is the one that shows.
        for word in ["Добрый", "день", "Начнём", "5%"] {
            let place = (paragraph.text as NSString).range(of: word)
            XCTAssertEqual(words.start(of: place).flatMap { words.place(at: $0.position) }, place, word)
        }
        XCTAssertEqual(MeetingSpokenWords.places(of: [paragraph]).map(\.start), [-0.11])
        XCTAssertEqual(MeetingSpokenWords.start(of: paragraph), words.start(of: NSRange()))
    }

    /// The model puts a word anywhere in the pause before it. Nobody waits for it there, and it is not marked there either.
    func testAWordAfterAPauseBeginsWhereItsLettersFit() throws {
        let paragraph = self.paragraph([("Вот", 9.8, 10.0), ("Отлично.", 10.8, 14.16), ("Дальше", 14.3, 14.7)]), words = MeetingSpokenWords(paragraph)
        let start = try XCTUnwrap(words.start(of: (paragraph.text as NSString).range(of: "Отлично")))
        XCTAssertEqual(start.position, 14.16 - 7 * 0.08 - 0.25, accuracy: 0.001)
        XCTAssertEqual(start.soundLimit, 14.16)
        XCTAssertEqual(words.place(at: 12).map { self.text($0, in: paragraph) }, "Вот")
        XCTAssertEqual(words.place(at: 13.4).map { self.text($0, in: paragraph) }, "Отлично")
    }

    func testAWordOfALongRowIsGuessedAndACorrectedOneKeepsItsTime() {
        let long = self.paragraph([("Один два три четыре", 10, 20)]), words = MeetingSpokenWords(long)
        XCTAssertEqual(words.start(of: (long.text as NSString).range(of: "Один"))?.position ?? 0, 9.9, accuracy: 0.001)
        XCTAssertEqual(words.start(of: (long.text as NSString).range(of: "три"))?.position ?? 0, 10 + 10 * 9.0 / 19 - 0.1, accuracy: 0.001)
        XCTAssertEqual(words.words.map { self.text($0.place, in: long) }, [long.text], "A guess over ten seconds marks no single word")
        let short = self.paragraph([("Один два, три", 10, 10.9)])
        XCTAssertEqual(MeetingSpokenWords(short).words.map { self.text($0.place, in: short) }, ["Один", "два", "три"])

        // "при габалин" became one word, so its second row is empty.
        let corrected = self.paragraph([("Прегабалин", 0, 0.4), ("", 0.4, 0.8), ("утром.", 1, 1.4)])
        XCTAssertEqual(MeetingSpokenWords(corrected).words.map { self.text($0.place, in: corrected) }, ["Прегабалин", "утром"])
        XCTAssertEqual(MeetingSpokenWords(corrected).start(of: (corrected.text as NSString).range(of: "утром"))?.position ?? 0, 0.9, accuracy: 0.001)
        XCTAssertNil(MeetingSpokenWords(self.paragraph([("", 0, 1)])).place(at: 0))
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
        try await page.wait("the word") { page.spoken(0) == "планов" }
        let position = try XCTUnwrap(page.playback.position)
        XCTAssertEqual(position, 3.0, accuracy: 0.8)
        XCTAssertNil(second.spoken)

        first.touch(day)
        try await page.wait("the word before") { page.spoken(0) == "день" }
        XCTAssertTrue(page.playback.progress.isPlaying)
        XCTAssertLessThan(page.playback.position ?? 9, 1.5)
        XCTAssertNil(first.menu)
        XCTAssertNil(first.textView(first.textView, editMenuForTextIn: day, suggestedActions: []), "Selected words are not corrected either")
        try await page.wait("the text to follow the sound") { page.spoken(0) == "Начнём" }

        second.touch(later)
        try await page.wait("the other paragraph") { page.spoken(1) == "завтра" && first.spoken == nil }
        XCTAssertEqual(page.playback.activeSegmentID, page.paragraphs[1].id)
        try await page.wait("its sound") { page.playback.progress.isPlaying }

        page.playback.togglePause()
        XCTAssertEqual(page.spoken(1), "завтра", "A pause keeps the place")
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

    /// Keep the old AVPlayer alive so hiding its controls alone cannot make this pass.
    func testStoppingBetweenRecordingsReleasesSoundAndClearsTheSpokenWord() async throws {
        let page = try await Page(self)
        defer { page.close() }
        let playback = page.playback, other = try await page.anotherRecording()
        let paragraphs = try await MeetingTranscriptExporter.readingParagraphs(for: other)
        let first = try XCTUnwrap(paragraphs.first)
        page.play(0)
        try await page.wait("a playing word on the first page") {
            playback.player?.timeControlStatus == .playing && playback.progress.elapsed > 0.1 && page.views[0].spokenMark.place != nil
        }
        let previous = try XCTUnwrap(playback.player)
        XCTAssertTrue(page.audio.isActive)
        playback.stop()
        XCTAssertEqual(previous.rate, 0)
        XCTAssertNil(previous.currentItem)
        XCTAssertFalse(page.audio.isActive)
        XCTAssertFalse(playback.progress.isPlaying)
        XCTAssertNil(playback.activeSessionID)
        XCTAssertNil(playback.activeSegmentID)
        XCTAssertNil(playback.progress.wave)
        XCTAssertNil(playback.position)
        try await page.wait("the old paragraph to lose its mark") {
            page.views.allSatisfy { $0.spoken == nil && $0.spokenMark.place == nil }
        }

        playback.play(
            session: other,
            trackID: first.firstSegment.sourceTrackID,
            places: MeetingSpokenWords.places(of: paragraphs),
            from: MeetingSpokenWords.start(of: first)
        )
        try await page.wait("the next recording to advance") {
            playback.player?.timeControlStatus == .playing && playback.progress.elapsed > 0.2
        }
        XCTAssertTrue(page.audio.isActive)
        XCTAssertEqual(playback.activeSessionID, other.id)
        XCTAssertEqual(playback.activeSegmentID, first.id)
        XCTAssertEqual(previous.rate, 0)
        XCTAssertTrue(page.views.allSatisfy { $0.spoken == nil && $0.spokenMark.place == nil })

        playback.stop()
        page.play(1)
        try await page.wait("the first page to follow its own sound again") {
            playback.player?.timeControlStatus == .playing && page.views[1].spokenMark.place != nil
        }
        XCTAssertEqual(playback.activeSessionID, page.session.id)
        XCTAssertEqual(playback.activeSegmentID, page.paragraphs[1].id)
        XCTAssertNil(page.views[0].spoken)
    }

    /// The clock on the page counts in steps, and the words between two steps are not lost by a pause.
    func testAPauseKeepsTheWordThatIsMarked() async throws {
        let page = try await Page(self)
        defer { page.close() }
        let playback = page.playback
        page.play(0)
        try await page.wait("the sound") { playback.progress.elapsed > 0.1 }
        for _ in 0..<5 {
            let elapsed = playback.progress.elapsed
            try await page.wait("the sound to be ahead of the clock") { playback.progress.elapsed >= elapsed && (playback.position ?? 0) > playback.progress.elapsed + 0.05 }
            let position = try XCTUnwrap(playback.position)
            playback.togglePause()
            XCTAssertGreaterThanOrEqual(playback.progress.elapsed, position)
            XCTAssertEqual(playback.position, playback.progress.elapsed)
            playback.togglePause()
        }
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
        try await page.wait("the first word") { page.spoken(1) == "Хорошо" }
        try page.views[1].touch(page.place(of: "завтра", in: 1))
        try await page.wait("the end") { page.playback.progress.elapsed > 0 && !page.playback.progress.isPlaying && !page.playback.isLoading }
        try await page.wait("a page where nothing plays") { page.playback.hasEnded }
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
        let player = try XCTUnwrap(playback.player)

        playback.seek(to: 4.4)
        XCTAssertEqual(playback.activeSegmentID, first)
        XCTAssertEqual(playback.progress.elapsed, 4.4, accuracy: 0.001)
        // A seek changes the active paragraph before the text views clear their old marks.
        try await page.wait("the next paragraph") {
            playback.activeSegmentID == second && page.spoken(1) == "Хорошо" && page.spoken(0) == nil
        }
        XCTAssertTrue(playback.progress.isPlaying, "The end of a paragraph is not the end of the recording")
        XCTAssertGreaterThan(player.currentTime().seconds, 4.4)

        playback.togglePause()
        playback.seek(to: 2.3)
        try await page.wait("the word under the slider") { page.spoken(0) == "Начнём" && page.spoken(1) == nil }
        XCTAssertEqual(playback.activeSegmentID, first)
        XCTAssertFalse(playback.progress.isPlaying, "A paused recording stays paused")
        playback.skip(by: 5)
        XCTAssertEqual(playback.progress.elapsed, 7.3, accuracy: 0.001)
        XCTAssertEqual(playback.activeSegmentID, second)
        XCTAssertFalse(playback.hasEnded)
        playback.skip(by: 5)
        XCTAssertEqual(playback.progress.elapsed, playback.progress.duration)
        try await page.wait("the end") { playback.hasEnded }
        XCTAssertNotNil(playback.activeSegmentID, "The player stays for whoever wants to hear a part again")
        playback.togglePause()
        XCTAssertFalse(playback.hasEnded)
        try await page.wait("the beginning again") { playback.progress.elapsed > 0.1 && playback.progress.elapsed < 4 }
        XCTAssertEqual(playback.activeSegmentID, first)
        XCTAssertTrue(playback.progress.isPlaying)

        // Check the wave after the transition. Reading it can take longer than the first paragraph.
        let asset = try XCTUnwrap(page.session.audioTracks.first?.chunks.first?.captureAnalysisAsset)
        try await page.wait("a completed reading of the sound", details: {
            let known = playback.progress.wave?.powers.compactMap { $0 }.count ?? 0
            return "read \(known)/\(MeetingSoundWave.steps), \(asset.encoding.rawValue), \(asset.frameCount ?? -1) frames"
        }) { playback.progress.wave?.isComplete == true }
        let wave = try XCTUnwrap(playback.progress.wave)
        let missing = wave.powers.indices.filter { wave.powers[$0] == nil }
        XCTAssertEqual(wave.powers.count, MeetingSoundWave.steps)
        XCTAssertTrue(missing.isEmpty, "Missing \(missing.count) intervals, beginning with \(missing.prefix(10))")
        XCTAssertEqual(wave.duration, playback.progress.duration)
        playback.stop()
        XCTAssertFalse(playback.isWholeRecording)
    }

    func testThePageKeepsTheWordInSightUntilItIsMovedAway() async throws {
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

    /// Back again while the page has only begun to leave: the word is still in sight then, and has to stay there.
    func testThePageDoesNotLeaveForAPlaceThatIsNoLongerChosen() async throws {
        let page = try await Page(self)
        defer { page.close() }
        page.part()
        page.play(0)
        try await page.wait("the sound") { page.playback.progress.elapsed > 0.1 }
        page.playback.togglePause()
        page.scroll.whenSetOff = { page.playback.seek(to: 4.6) }
        page.playback.seek(to: 6)
        try await page.wait("the page to set off") { page.scroll.whenSetOff == nil }
        try await page.wait("the word before") { page.spoken(0) == "планов" }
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
        try await page.wait("the moment") { page.spoken(0) == "планов" }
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

    /// The light rests on a word, darts to the next one, and does not fly over the text between two lines.
    func testTheLightGoesFromWordToWord() async throws {
        let page = try await Page(self)
        defer { page.close() }
        let view = page.views[0], mark = view.spokenMark
        page.play(0)
        try await page.wait("the sound") { page.playback.progress.elapsed > 0.1 }
        page.playback.togglePause()
        page.playback.seek(to: 0.2)
        try await page.wait("the first word") { page.spoken(0) == "Добрый" }
        let first = try XCTUnwrap(mark.place)
        XCTAssertLessThan(first.width, 100, "One word and not its phrase")
        page.playback.seek(to: 0.7)
        try await page.wait("the next word") { page.spoken(0) == "день" }
        let next = try XCTUnwrap(mark.place)
        XCTAssertEqual(next.minY, first.minY, accuracy: 1)
        XCTAssertGreaterThan(next.minX, first.maxX - 8)
        try await page.wait("the light and its shadows to rest there") {
            mark.subviews.count == 3 && mark.subviews.allSatisfy { ($0.layer.presentation()?.frame ?? .zero).insetBy(dx: -1, dy: -1).contains(next) && $0.alpha > 0 }
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertEqual(mark.place, next, "A new layout keeps the light where it is")

        mark.move(to: next.offsetBy(dx: -next.minX, dy: next.height + 4))
        XCTAssertEqual(mark.subviews.count, 4, "It leaves one line while it comes into the other")
        try await page.wait("the old one to go") { mark.subviews.count == 3 }
        mark.move(to: nil)
        XCTAssertNil(mark.place)
        XCTAssertTrue(mark.subviews.allSatisfy { $0.alpha == 0 })
    }

    /// The silence before a word is passed over, and pausing meanwhile keeps the player quiet.
    func testATouchedWordAfterASilenceIsHeardAtOnce() async throws {
        let page = try await Page(self, silence: 5.5..<6.9)
        defer { page.close() }
        page.play(0)
        try await page.wait("the sound") { page.playback.progress.isPlaying }
        page.playback.togglePause()
        let track = try XCTUnwrap(page.session.audioTracks.first?.id), places = MeetingSpokenWords.places(of: page.paragraphs)
        var shown: [Double] = []
        let changes = page.playback.progress.$elapsed.dropFirst().sink { shown.append($0) }
        defer { changes.cancel() }
        page.playback.play(session: page.session, trackID: track, places: places, from: .init(position: 6, soundLimit: 7.9))
        try await page.wait("the sound of the word") { (page.playback.position ?? 0) > 6.5 }
        XCTAssertEqual(shown.first ?? 0, 6, accuracy: 0.001, "The word shows before its sound is found")
        XCTAssertEqual(shown.first { $0 > 6 } ?? 0, 6.85, accuracy: 0.06)

        page.playback.play(session: page.session, trackID: track, places: places, from: .init(position: 6, soundLimit: 7.9))
        page.playback.togglePause()
        try await page.wait("the place of the word") { page.playback.progress.elapsed > 6.5 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(page.playback.progress.isPlaying)
        XCTAssertEqual(page.playback.player?.rate, 0)
        XCTAssertEqual(page.playback.position ?? 0, 6.85, accuracy: 0.06)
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
        try await page.wait("the word in sight") { page.scroll.bounds.contains(page.views[1].frame) }
        XCTAssertEqual(page.spoken(1), "завтра")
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
    let audio = SilentAudioOwner()
    let words: MobileTranscriptWords
    let views: [MobileTranscriptTextView]
    let following = MobileTranscriptFollowing()
    let scroll = MovedPage()
    private let window: UIWindow
    private weak var previous: UIWindow?
    private let services: AppServices

    var paragraphs: [MeetingTranscriptExporter.DisplayParagraph] { self.words.paragraphs }

    init(_ test: XCTestCase, silence: Range<Double> = 0..<0) async throws {
        let name = "MobileTranscriptListening.\(UUID().uuidString)", root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        test.addTeardownBlock { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        let settings = SettingsStore(defaults: defaults), store = MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings"))
        let dictionary = MobileWordDictionary(folder: root.appendingPathComponent("Dictionaries"), settings: settings)
        self.services = AppServices(store: store, settings: settings, wordDictionary: { dictionary })
        self.session = try await Self.recording(in: store, silence: silence)
        self.words = try await MobileTranscriptWords(
            MeetingTranscriptExporter.readingParagraphs(for: self.session), of: self.session,
            coordinator: self.services.meetingSessionCoordinator, dictionary: dictionary
        ) { _ in }
        let playback = MeetingSegmentPlayback(store: store, audioSession: self.audio), session = self.session, words = self.words
        self.playback = playback
        // XCTest runs teardown in reverse order. Join the detached readers
        // before the earlier block removes the test recording.
        test.addTeardownBlock { @MainActor in try await playback.prepareForPrivateProfileTransition() }
        let following = self.following
        following.follow(playback)
        XCTAssertEqual(words.paragraphs.map(\.text), ["Добрый день. Начнём с планов.", "Хорошо. Остальное завтра."])
        self.views = words.paragraphs.enumerated().map { index, paragraph in
            let view = MobileTranscriptTextView(paragraph, words: words)
            view.follows(playback, on: following) {
                playback.play(session: session, trackID: paragraph.firstSegment.sourceTrackID,
                              places: MeetingSpokenWords.places(of: words.paragraphs), from: $0)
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

    func wait(_ what: String, details: () -> String = { "" }, until isDone: () -> Bool) async throws {
        // The simulator of a busy build machine can need tens of seconds to open a sound file.
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while !isDone(), ContinuousClock.now < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(isDone(), "Waited for \(what) \(details())")
    }

    func anotherRecording() async throws -> MeetingSession {
        try await Self.recording(in: self.services.meetingStore, silence: 0..<0)
    }

    /// Eight seconds of a tone nobody hears.
    private static func recording(in store: any MeetingSessionStoring, silence: Range<Double>) async throws -> MeetingSession {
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
            for frame in 0..<16_000 {
                channel[frame] = silence.contains(Double(second) + Double(frame) / 16_000) ? 0 : 0.001 * sin(Float(frame) * 0.1)
            }
            XCTAssertTrue(writer.enqueue(try MeetingCapturePCMConverter.sampleBuffer(
                buffer: pcm, presentationTime: CMTime(value: Int64(second) * 16_000, timescale: 16_000)
            )))
            _ = await writer.snapshot()
        }
        let finished = await writer.stop()
        XCTAssertEqual(finished.health.droppedSampleCount, 0)
        XCTAssertEqual(finished.chunks.count, 1)
        let chunk = try XCTUnwrap(finished.chunks.first)
        XCTAssertEqual(chunk.finalizationState, .finalized)
        let recorded = try XCTUnwrap(chunk.captureAnalysisAsset)
        XCTAssertEqual(recorded.encoding, .aacLCRecordingV1)
        let rate = try XCTUnwrap(recorded.sampleRate)
        XCTAssertEqual(Double(try XCTUnwrap(recorded.frameCount)), 8 * rate, accuracy: 1)
        XCTAssertEqual(chunk.presentationEnd.seconds - chunk.presentationStart.seconds, 8, accuracy: 1.0 / 16_000)
        session.audioTracks = [finished]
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
            ("Добрый", 0.0, 0.5, 0), ("день.", 0.6, 1.0, 0), ("Начнём", 2.0, 2.4, 0), ("с", 2.5, 2.6, 0), ("планов.", 3.0, 3.6, 0),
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
    private(set) var isActive = false
    func activate() throws { self.isActive = true }
    func deactivate() { self.isActive = false }
}
