import UIKit
import XCTest

/// Listening to a saved recording with the ordinary page, player and touches: the text shows the word being
/// said, a touched word plays from there, and once nothing plays the same touch corrects it.
final class MobileListeningUITests: XCTestCase {
    private let app = XCUIApplication()
    private let wordsID = "F0000000-0000-4000-8000-000000000122"
    private let conversationID = "F0000000-0000-4000-8000-000000000123"
    private let first = "Добрый день, коллеги. Сегодня говорим о планах на январь, а потом о поставках. Вопросы можно задавать сразу."
    private let second = "Поставки идут по графику. Остальное обсудим завтра."
    private let position = "Позиция воспроизведения"

    override func setUpWithError() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Listens to a synthetic recording of an owned simulator")
        #else
        guard ProcessInfo.processInfo.environment["PICHI_LISTENING_FIXTURE_STAGED"] == "1" else {
            throw XCTSkip("Stage the listening set of stage-mobile-ui-fixtures.py")
        }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        #endif
    }

    override func tearDown() {
        self.app.terminate()
        super.tearDown()
    }

    func testAWordPlaysFromThereWhileTheRecordingPlaysAndIsCorrectedAfterwards() {
        for appearance in ["light", "dark"] {
            self.app.terminate()
            self.launch(appearance: appearance)
            self.open(self.wordsID)
            XCTAssertTrue(self.app.staticTexts[self.first].waitForExistence(timeout: 10))

            let correct = self.app.buttons["Исправить"], close = "Закрыть аудиоплеер"
            let audio = self.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "transcript.audio."))
            audio.element(boundBy: 0).tap()
            self.wait("the first paragraph to play on", timeout: 15) { self.seconds >= 4 }
            self.capture("\(appearance)-1-following")

            self.word("Добрый", in: self.first).tap()
            self.wait("the beginning again") { self.seconds <= 2 }
            self.capture("\(appearance)-2-first-phrase")
            XCTAssertFalse(correct.exists)

            self.word("графику", in: self.second).tap()
            self.wait("the other paragraph") { audio.element(boundBy: 1).label == close && audio.element(boundBy: 0).label != close }
            self.capture("\(appearance)-3-other-paragraph")
            XCTAssertFalse(correct.exists)

            self.wait("its end") { self.app.buttons["Воспроизвести запись"].exists }
            self.word("графику", in: self.second).tap()
            XCTAssertTrue(correct.waitForExistence(timeout: 5), "Nothing plays, so the word can be corrected")
            self.capture("\(appearance)-4-correcting")
        }
    }

    /// The sound runs through all paragraphs, the page goes with it, and the slider reaches every moment of the recording.
    func testAConversationPlaysToItsEndAndTheSliderMovesOverAllOfIt() throws {
        self.launch(appearance: "light")
        self.open(self.conversationID)
        XCTAssertTrue(self.phrase(1).waitForExistence(timeout: 10))
        self.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "transcript.audio.")).element(boundBy: 0).tap()
        let play = self.app.buttons["Воспроизвести запись"], pause = self.app.buttons["Приостановить воспроизведение"]
        self.wait("the end of the recording", timeout: 30) { self.seconds == 12 && play.exists }
        XCTAssertTrue(self.isInSight(24), "The page went along")
        XCTAssertFalse(self.isInSight(1))
        let closing = self.activeParagraphs
        XCTAssertEqual(closing.count, 0, "No paragraph plays after the end")
        self.capture("whole-1-end")

        // A finger moves the line. A touch goes where it is, and the line stays where it is let go.
        let slider = self.app.sliders[self.position]
        func place(_ part: CGFloat) -> XCUICoordinate { slider.coordinate(withNormalizedOffset: CGVector(dx: part, dy: 0.5)) }
        place(0.6).press(forDuration: 0.1, thenDragTo: place(0.1))
        self.wait("the page at the slider") { self.seconds <= 3 && self.isInSight(self.seconds * 2 + 1) }
        XCTAssertFalse(self.isInSight(24))
        XCTAssertEqual(closing.count, 1, "The recording goes on from here, so its paragraph can close it")
        play.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        let start = self.seconds
        self.wait("the sound to go on from there") { self.seconds > start }
        pause.tap()
        place(0.75).tap()
        self.wait("the page at the slider again") { self.seconds >= 7 && self.isInSight(self.seconds * 2 + 1) }
        XCTAssertTrue(play.exists, "A paused recording stays paused")
        self.capture("whole-2-slider")
    }

    /// Switching sections keeps the page. Reselecting Recordings closes it. Neither should keep it playing.
    func testLeavingDuringPlaybackStopsListeningAcrossRecordingsAndOnReturn() {
        self.launch(appearance: "dark")
        let words = self.app.staticTexts[self.first]
        self.open(self.wordsID)
        XCTAssertTrue(words.waitForExistence(timeout: 10))
        self.playFromStart()

        self.selectSection("settings", title: "Настройки")
        XCTAssertTrue(self.app.buttons["settings.recording"].waitForExistence(timeout: 5))
        self.assertPlayerClosed()
        self.selectSection("meetings", title: "Записи")
        XCTAssertTrue(words.waitForExistence(timeout: 10), "The same transcript should be restored")
        self.assertPlayerClosed()
        self.capture("switch-1-restored")

        self.playFromStart()
        self.open(self.conversationID)
        XCTAssertTrue(self.phrase(1).waitForExistence(timeout: 10))
        XCTAssertFalse(words.exists)
        self.assertPlayerClosed()
        self.playFromStart()

        self.open(self.wordsID)
        XCTAssertTrue(words.waitForExistence(timeout: 10))
        XCTAssertFalse(self.phrase(1).exists)
        self.assertPlayerClosed()
        self.capture("switch-2-reopened")
        // A hidden player still playing or loading would seek instead of opening the correction menu.
        self.word("Добрый", in: self.first).tap()
        XCTAssertTrue(self.app.buttons["Исправить"].waitForExistence(timeout: 5))
        self.assertPlayerClosed()
    }

    private var activeParagraphs: XCUIElementQuery {
        self.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", "transcript.audio.", "Закрыть аудиоплеер"))
    }

    private func playFromStart() {
        let audio = self.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "transcript.audio.")).firstMatch
        self.wait("the first paragraph to be playable") { audio.exists && audio.isHittable && audio.isEnabled }
        audio.tap()
        let pause = self.app.buttons["Приостановить воспроизведение"]
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        XCTAssertTrue(self.app.sliders[self.position].waitForExistence(timeout: 5))
        let start = self.seconds
        XCTAssertGreaterThanOrEqual(start, 0)
        self.wait("playback to advance before leaving") { self.seconds > start && self.activeParagraphs.count == 1 }
        XCTAssertTrue(pause.exists && pause.isEnabled, "Leave during playback, before the twelve-second clip ends")
    }

    private func assertPlayerClosed() {
        XCTAssertFalse(self.app.sliders[self.position].exists)
        XCTAssertFalse(self.app.buttons["transcript.player.close"].exists)
        XCTAssertFalse(self.app.buttons["Приостановить воспроизведение"].exists)
        XCTAssertFalse(self.app.buttons["Воспроизвести запись"].exists)
        XCTAssertEqual(self.activeParagraphs.count, 0)
    }

    private func phrase(_ number: Int) -> XCUIElement { self.app.staticTexts["Реплика номер \(number)."] }

    private func isInSight(_ number: Int) -> Bool { self.phrase(number).exists && self.phrase(number).isHittable }

    private func launch(appearance: String) {
        self.app.launchEnvironment = ["PICHI_UI_SAVED_MEETING_REVIEW": "1", "PICHI_UI_STILL_LIGHT": "1"]
        // Both recordings are older than the usual week of kept audio.
        self.app.launchArguments = [
            "-MobileSetupVersion", "1", "-MobileMeetingBehaviorVersion", "1", "-PichiInterfaceLanguage", "ru",
            "-ThemePreference", appearance, "-MeetingAudioRetentionPolicy", "never",
        ]
        self.app.launch()
    }

    private func selectSection(_ section: String, title: String) {
        let sidebar = self.app.buttons["navigation.\(section)"], tab = self.app.tabBars.buttons[title]
        self.wait("a visible \(section) control", timeout: 10) {
            (sidebar.exists && sidebar.isHittable) || (tab.exists && tab.isHittable)
        }
        if sidebar.exists, sidebar.isHittable { sidebar.tap() } else { tab.tap() }
    }

    private func open(_ recording: String) {
        self.selectSection("meetings", title: "Записи")
        let row = self.app.buttons["history.session.\(recording)"]
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        self.assertPlayerClosed()
        row.tap()
    }

    private var seconds: Int {
        let parts = (self.app.sliders[self.position].value as? String)?.split(separator: ":").compactMap { Int($0) } ?? []
        return parts.count == 2 ? parts[0] * 60 + parts[1] : -1
    }

    /// A paragraph is one text for assistive technologies, so a word of its first line is found by the font.
    private func word(_ word: String, in text: String) -> XCUICoordinate {
        let font = UIFont.preferredFont(forTextStyle: .body)
        func width(_ text: Substring) -> CGFloat { (String(text) as NSString).size(withAttributes: [.font: font]).width }
        let place = text.range(of: word) ?? text.startIndex..<text.endIndex
        return self.app.staticTexts[text].firstMatch.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: width(text[..<place.lowerBound]) + width(text[place]) / 2, dy: font.lineHeight / 2))
    }

    private func wait(_ what: String, timeout: TimeInterval = 8, until isDone: @escaping () -> Bool) {
        let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in isDone() }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: timeout), .completed, "Waited for \(what)")
    }

    private func capture(_ step: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "listening-\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")-\(step)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
