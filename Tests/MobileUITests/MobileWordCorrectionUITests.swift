import UIKit
import XCTest

/// Words corrected right in a saved transcript, and the page that keeps them. The ordinary page, menu,
/// keyboard, store and dictionary all run. Each test puts back what it changed.
final class MobileWordCorrectionUITests: XCTestCase {
    private let app = XCUIApplication()
    private let texts = [
        "Назначили ксорелту, по двадцать миллиграммов в день.",
        "Эликвиз он пил раньше, а ксорелту принимает уже месяц.",
        "Пришлите в пичи результаты анализов.",
        "Метморфин оставляем, а омепрозол пока отменим.",
    ]

    override func setUpWithError() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Words are corrected in a synthetic recording of an owned simulator")
        #else
        guard ProcessInfo.processInfo.environment["PICHI_WORD_CORRECTION_FIXTURE_STAGED"] == "1" else {
            throw XCTSkip("Stage WordCorrectionMeeting.json with stage-mobile-ui-fixtures.py --set word-correction")
        }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        #endif
    }

    override func tearDown() {
        self.app.terminate()
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    func testAWordIsChosenTypedRememberedAndTakenBack() {
        // Another test of this install may already have corrected a word, which ends the hint.
        self.launch(arguments: ["-MobileTranscriptWordHintSeen", "NO"])
        self.openRecording()
        XCTAssertTrue(self.app.staticTexts[self.wordHint].exists)
        self.capture("01-recording")

        // One tap on the word, one on the right spelling. The dictionary it comes from is still off.
        let word = self.tapWord("Эликвиз", in: self.texts[1])
        self.capture("02-menu")
        for item in ["Эликвис", "Исправить"] { XCTAssertFalse(self.app.buttons[item].frame.contains(word), "The menu leaves the word in sight") }
        self.app.buttons["Эликвис"].tap()
        XCTAssertTrue(self.paragraph("Эликвис он пил раньше, а ксорелту принимает уже месяц.").waitForExistence(timeout: 5))
        XCTAssertTrue(self.app.staticTexts["Сохранено в словарь"].waitForExistence(timeout: 5))
        self.capture("03-saved")

        // It turns on right here and corrects the rest of the recording.
        self.app.buttons["transcript.notice.enable"].tap()
        XCTAssertTrue(self.paragraph("Метморфин оставляем, а омепразол пока отменим.").waitForExistence(timeout: 10))
        XCTAssertTrue(self.app.staticTexts["Включён словарь «Медицина»"].waitForExistence(timeout: 5))
        self.capture("04-dictionary-on")

        // Now it also has suggestions, and one choice corrects every place.
        self.tapWord("ксорелту", in: self.texts[0])
        XCTAssertTrue(self.app.buttons["Ксарелто"].waitForExistence(timeout: 5))
        self.capture("05-suggestions")
        self.app.buttons["Ксарелто"].tap()
        XCTAssertTrue(self.paragraph("Назначили Ксарелто, по двадцать миллиграммов в день.").waitForExistence(timeout: 5))
        XCTAssertTrue(self.paragraph("Эликвис он пил раньше, а Ксарелто принимает уже месяц.").waitForExistence(timeout: 5))
        XCTAssertTrue(self.app.staticTexts["Сохранено в словарь · 2 места"].waitForExistence(timeout: 5))
        self.capture("06-every-place")
        let hasKeyboard = UIDevice.current.userInterfaceIdiom == .pad
        if hasKeyboard { self.undoWithTheKeyboard { self.paragraph(self.texts[0]).exists } } else { self.app.buttons["transcript.notice.undo"].tap() }
        XCTAssertTrue(self.paragraph(self.texts[0]).waitForExistence(timeout: 5))

        // A word of one's own is typed in its place.
        self.tapWord("пичи", in: self.texts[2])
        self.app.buttons["Исправить"].tap()
        XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5))
        self.app.typeText("Pichi Voice")
        self.capture("07-typing")
        self.app.typeText("\n")
        let typed = "Пришлите в Pichi Voice результаты анализов."
        XCTAssertTrue(self.paragraph(typed).waitForExistence(timeout: 5))
        XCTAssertTrue(self.app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        self.capture("08-typed")
        if hasKeyboard { self.undoTypingInTheTitle() }
        XCTAssertTrue(self.paragraph(typed).waitForExistence(timeout: 5))

        // Kept after a restart, together with what was heard.
        self.app.terminate()
        self.launch()
        self.openRecording(waitingFor: typed)
        for (index, corrected, heard, text) in [
            (2, "Pichi", "пичи", typed), (1, "Эликвис", "Эликвиз", "Эликвис он пил раньше, а ксорелту принимает уже месяц."),
            (3, "омепразол", "омепрозол", "Метморфин оставляем, а омепразол пока отменим."),
        ] {
            self.tapWord(corrected, in: text)
            if index == 2 { self.capture("09-return") }
            self.app.buttons["Вернуть «\(heard)»"].tap()
            XCTAssertTrue(self.paragraph(self.texts[index]).waitForExistence(timeout: 5))
        }
        self.clearDictionary()
    }

    /// Such a touch does nothing more, and a word selected as anywhere else is corrected the same way.
    func testATouchOutsideOnlyEndsWhatWasOpen() {
        self.launch()
        self.openRecording()
        let correct = self.app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Исправить")).firstMatch
        self.tapWord("пичи", in: self.texts[2])
        correct.tap()
        XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5))
        self.app.typeText("Pichi")
        self.place(of: "ксорелту", in: self.texts[0]).tap()
        XCTAssertTrue(self.paragraph("Пришлите в Pichi результаты анализов.").waitForExistence(timeout: 5), "The touch saves the word")
        XCTAssertTrue(self.app.staticTexts[self.wordHint].waitForNonExistence(timeout: 5),
                      "A first correction shows the gesture is known")
        XCTAssertFalse(correct.waitForExistence(timeout: 2), "The same touch opens no menu")
        XCTAssertFalse(self.app.keyboards.firstMatch.exists)
        self.capture("40-after-touch-outside")
        self.app.buttons["transcript.notice.undo"].tap()
        XCTAssertTrue(self.paragraph(self.texts[2]).waitForExistence(timeout: 5))

        self.place(of: "результаты", in: self.texts[2]).press(forDuration: 1)
        XCTAssertTrue(correct.waitForExistence(timeout: 5), "What is selected can be corrected")
        self.capture("41-selected")
        correct.tap()
        XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5))
        self.app.typeText("\n")
        XCTAssertTrue(self.app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(self.paragraph(self.texts[2]).exists, "Nothing typed, nothing changed")

        self.tapWord("Эликвиз", in: self.texts[1])
        self.place(of: "анализов", in: self.texts[2]).tap()
        XCTAssertTrue(correct.waitForNonExistence(timeout: 5))
        XCTAssertFalse(correct.waitForExistence(timeout: 2), "A touch outside a menu only closes it")
    }

    func testTheDictionaryPageKeepsWordsAndDictionaries() {
        for (language, appearance, open, title, medicine, companies, office, exists, delete) in [
            ("ru", "dark", "Настройки", "Словарь", "Медицина", "Компании и бренды РФ", "Офисный сленг", "Уже есть в словаре", "Удалить"),
            (
                "en", "light", "Settings", "Dictionary", "Medicine (Russian)", "Companies and Brands (Russia)", "Office Slang (Russian)",
                "Already in Dictionary", "Delete"
            ),
        ] {
            self.app.terminate()
            self.launch(language: language, appearance: appearance)
            self.openSection("settings", title: open)
            let row = self.app.buttons["settings.dictionary"]
            for _ in 0..<4 where !(row.exists && row.isHittable) { app.collectionViews.firstMatch.swipeUp() }
            self.capture("10-settings-\(language)")
            row.tap()
            XCTAssertTrue(self.app.navigationBars[title].waitForExistence(timeout: 5))
            XCTAssertTrue(self.app.switches["dictionary.list.medicine"].waitForExistence(timeout: 5))
            self.capture("11-dictionary-\(language)")

            // The row opens the words, the switch in it stays as it was.
            let isOn = self.app.switches["dictionary.list.medicine"].value as? String
            self.app.buttons["dictionary.words.medicine"].tap()
            XCTAssertTrue(self.app.navigationBars[medicine].waitForExistence(timeout: 5))
            XCTAssertTrue(self.app.staticTexts["абакавир"].waitForExistence(timeout: 10))
            self.capture("14-medicine-\(language)")
            let search = self.app.searchFields.firstMatch
            search.tap()
            search.typeText("нольп")
            XCTAssertTrue(self.app.staticTexts["Нольпаза"].waitForExistence(timeout: 5))
            XCTAssertFalse(self.app.staticTexts["абакавир"].exists)
            self.capture("15-medicine-found-\(language)")
            self.app.navigationBars.buttons[title].firstMatch.tap()
            XCTAssertTrue(self.app.switches["dictionary.list.medicine"].waitForExistence(timeout: 5))
            XCTAssertEqual(self.app.switches["dictionary.list.medicine"].value as? String, isOn)
            for (list, name) in [("companies", companies), ("office", office)] {
                self.app.buttons["dictionary.words.\(list)"].tap()
                XCTAssertTrue(self.app.navigationBars[name].waitForExistence(timeout: 5))
                XCTAssertTrue(self.app.staticTexts["1С"].waitForExistence(timeout: 10))
                self.capture("16-\(list)-\(language)")
                self.app.navigationBars.buttons[title].firstMatch.tap()
                XCTAssertTrue(self.app.switches["dictionary.list.\(list)"].waitForExistence(timeout: 5))
            }

            // Words follow one another: Return keeps one and opens the next.
            self.app.buttons["dictionary.add"].tap()
            let field = self.app.textFields["dictionary.word"]
            for word in ["Ефремцев", "Pichi Voice"] {
                self.type(word + "\n", into: field)
                XCTAssertTrue(self.app.buttons[word].waitForExistence(timeout: 5))
            }
            self.type("ефремцев\n", into: field)
            XCTAssertTrue(self.app.staticTexts[exists].waitForExistence(timeout: 5))
            self.capture("12-words-\(language)")
            self.type(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "\n", into: field)
            XCTAssertTrue(field.waitForNonExistence(timeout: 5), "Nothing typed, nothing added")

            self.app.buttons["Ефремцев"].tap()
            self.type("а\n", into: field)
            XCTAssertTrue(self.app.buttons["Ефремцева"].waitForExistence(timeout: 5))
            for word in ["Ефремцева", "Pichi Voice"] {
                self.app.buttons[word].swipeLeft()
                if self.app.buttons[delete].waitForExistence(timeout: 2) { self.app.buttons[delete].tap() }
                XCTAssertTrue(self.app.buttons[word].waitForNonExistence(timeout: 5))
            }

            self.app.buttons["dictionary.load"].tap()
            let cancel = self.app.buttons.matching(NSPredicate(format: "label IN %@", ["Отменить", "Cancel"])).firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout: 10), "The system page of files opens")
            self.capture("13-files-\(language)")
        }
    }

    func testDictionarySearchShowsReadOnlySimilarWordsOnlyAfterAMiss() {
        for (language, appearance, settings, dictionary, title, noMatches) in [
            ("ru", "dark", "Настройки", "Словарь", "Похожие слова", "Подходящих слов нет."),
            ("en", "light", "Settings", "Dictionary", "Similar words", "No matching words."),
        ] {
            self.app.terminate()
            self.launch(language: language, appearance: appearance)
            self.openSection("settings", title: settings)
            let row = self.app.buttons["settings.dictionary"]
            for _ in 0..<4 where !(row.exists && row.isHittable) { self.app.collectionViews.firstMatch.swipeUp() }
            row.tap()
            let medicine = self.app.switches["dictionary.list.medicine"]
            XCTAssertTrue(medicine.waitForExistence(timeout: 5))
            let enabled = medicine.value as? String
            let own = self.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "dictionary.word."))
            let wordCount = own.count
            self.app.buttons["dictionary.words.medicine"].tap()
            XCTAssertTrue(self.app.staticTexts["абакавир"].waitForExistence(timeout: 10))

            let search = self.app.searchFields.firstMatch
            let heading = self.app.descendants(matching: .any)["dictionary.words.similar"].firstMatch
            let suggestion = self.app.staticTexts["dictionary.words.similar.0"]
            let exact = self.app.staticTexts["Нольпаза"]
            search.tap()
            search.typeText("нольпаз")
            XCTAssertTrue(exact.waitForExistence(timeout: 5))
            XCTAssertFalse(heading.exists)
            search.typeText("у")
            XCTAssertTrue(suggestion.waitForExistence(timeout: 5))
            XCTAssertTrue(heading.waitForExistence(timeout: 5))
            XCTAssertEqual(heading.label.lowercased(), title.lowercased())
            XCTAssertEqual(suggestion.label, "Нольпаза")
            XCTAssertFalse(self.app.staticTexts[noMatches].exists)
            XCTAssertFalse(self.app.buttons["dictionary.words.similar.0"].exists)
            self.capture("17-similar-\(language)")

            search.typeText("ъъъъ")
            XCTAssertTrue(self.app.staticTexts[noMatches].waitForExistence(timeout: 5))
            XCTAssertFalse(heading.exists)
            search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
            XCTAssertTrue(suggestion.waitForNonExistence(timeout: 5))
            XCTAssertTrue(exact.waitForExistence(timeout: 5))
            XCTAssertFalse(heading.exists)
            search.typeText("у")
            XCTAssertTrue(suggestion.waitForExistence(timeout: 5))
            suggestion.tap()
            XCTAssertEqual(search.value as? String, "нольпазу")
            XCTAssertEqual(suggestion.label, "Нольпаза")
            self.app.navigationBars.buttons[dictionary].firstMatch.tap()
            XCTAssertTrue(medicine.waitForExistence(timeout: 5))
            XCTAssertEqual(medicine.value as? String, enabled)
            XCTAssertEqual(own.count, wordCount)
        }
    }

    func testHoldingTheNoticeLeavesTimeToUndo() {
        self.launch(usesRealTimer: true)
        self.openRecording()
        self.capture("40-before-press")
        self.tapWord("Эликвиз", in: self.texts[1])
        self.capture("41-before-choice")
        self.app.buttons["Эликвис"].tap()
        let message = self.app.staticTexts["Сохранено в словарь"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        // The normal ten seconds elapse while the finger is down. Do not pause here to review a screenshot.
        message.press(forDuration: 11)
        let undo = self.app.buttons["transcript.notice.undo"]
        XCTAssertTrue(undo.isHittable)
        undo.tap()
        XCTAssertTrue(self.paragraph(self.texts[1]).waitForExistence(timeout: 5))
        self.capture("42-after-undo")
    }

    /// A large text size and a low window leave the word, its menu and the line in sight.
    func testCorrectionFitsLargeTextAndLandscape() {
        for (step, size, orientation) in [
            ("20-large-text", "UICTContentSizeCategoryAccessibilityL", UIDeviceOrientation.portrait),
            ("30-landscape", "UICTContentSizeCategoryL", .landscapeLeft),
        ] {
            self.app.terminate()
            XCUIDevice.shared.orientation = orientation
            self.launch(appearance: "light", arguments: ["-UIPreferredContentSizeCategoryName", size])
            self.openRecording()
            let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: .init(rawValue: size)))
            self.capture("\(step)-recording")
            self.tapWord("Эликвиз", in: self.texts[1], font: font)
            self.capture("\(step)-menu")
            self.app.buttons["Исправить"].tap()
            XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 5))
            self.app.typeText("Эликвис")
            self.capture("\(step)-typing")
            self.app.typeText("\n")
            XCTAssertTrue(self.app.descendants(matching: .any)["transcript.notice"].firstMatch.waitForExistence(timeout: 5))
            if orientation == .portrait { XCTAssertTrue(self.app.buttons["transcript.notice.close"].isHittable) }
            self.capture("\(step)-notice")
            self.app.buttons["transcript.notice.undo"].tap()
            XCTAssertTrue(self.paragraph(self.texts[1]).waitForExistence(timeout: 5))
        }
    }

    // MARK: - Helpers

    private let wordHint = "Имена и слова распознаны автоматически, поэтому возможны ошибки. Нажмите на любое, чтобы исправить."

    private func launch(language: String = "ru", appearance: String = "dark", arguments: [String] = [], usesRealTimer: Bool = false) {
        self.app.launchEnvironment["PICHI_UI_SAVED_MEETING_REVIEW"] = "1"
        if !usesRealTimer, ProcessInfo.processInfo.environment["PICHI_SETUP_STEP_REVIEW_DIRECTORY"] != nil {
            self.app.launchEnvironment["PICHI_REVIEW_WORD_NOTICES"] = "1"
        }
        self.app.launchArguments = [
            "-MobileSetupVersion", "1", "-MobileMeetingBehaviorVersion", "1", "-PichiInterfaceLanguage", language,
            "-ThemePreference", appearance, "-MeetingPIIRedactionEnabled", "NO", "-MeetingPIIRedactionRequested", "NO",
        ] + arguments
        self.app.launch()
    }

    private func openSection(_ identifier: String, title: String) {
        let sidebar = self.app.buttons["navigation.\(identifier)"], tab = self.app.tabBars.buttons[title]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10) || tab.waitForExistence(timeout: 10))
        if sidebar.exists, sidebar.isHittable { sidebar.tap() } else { tab.tap() }
    }

    private func openRecording(waitingFor text: String? = nil) {
        self.openSection("meetings", title: "Записи")
        let recording = self.app.buttons["history.session.F0000000-0000-4000-8000-000000000301"]
        XCTAssertTrue(recording.waitForExistence(timeout: 15))
        recording.tap()
        XCTAssertTrue(self.paragraph(text ?? self.texts[0]).waitForExistence(timeout: 10))
    }

    private func paragraph(_ text: String) -> XCUIElement { self.app.staticTexts[text].firstMatch }

    /// The test tool connects a keyboard for every press and may type before the app has heard of it, so a lost press is repeated.
    /// The wait is long enough for a slow one: a second press would take back what was done before.
    private func undoWithTheKeyboard(until isUndone: @escaping () -> Bool) {
        for _ in 0..<10 where !isUndone() {
            self.app.typeKey("z", modifierFlags: .command)
            _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in isUndone() }, object: nil)], timeout: 8)
        }
    }

    /// While another text is open, the keyboard undoes what is typed there and not the correction under it.
    private func undoTypingInTheTitle() {
        self.app.buttons["transcript.more"].tap()
        self.app.buttons["Переименовать"].tap()
        let title = self.app.textViews["transcript.edit.text"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        let before = title.value as? String
        title.typeText("1")
        XCTAssertNotEqual(title.value as? String, before)
        self.undoWithTheKeyboard { title.value as? String == before }
        XCTAssertEqual(title.value as? String, before)
        self.app.buttons["Отмена"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
    }

    /// A paragraph is one text for assistive technologies, so a word of its first line is found by the font.
    private func place(of word: String, in text: String, font: UIFont = .preferredFont(forTextStyle: .body)) -> XCUICoordinate {
        func width(_ text: Substring) -> CGFloat { (String(text) as NSString).size(withAttributes: [.font: font]).width }
        guard let place = text.range(of: word) else {
            XCTFail("\(word) is not in \(text)")
            return self.app.coordinate(withNormalizedOffset: .zero)
        }
        return self.paragraph(text).coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: width(text[..<place.lowerBound]) + width(text[place]) / 2, dy: font.lineHeight / 2))
    }

    @discardableResult
    private func tapWord(_ word: String, in text: String, font: UIFont = .preferredFont(forTextStyle: .body)) -> CGPoint {
        let paragraph = paragraph(text), scroll = self.app.scrollViews["meeting.transcript"].firstMatch
        // Bars cover both ends of the page, so the line is brought closer to the middle.
        let height = self.app.windows.firstMatch.frame.height
        for _ in 0..<8 {
            let distance = paragraph.exists ? paragraph.frame.minY + font.lineHeight / 2 - height / 2 : height
            guard abs(distance) > height / 5 else { break }
            let before = paragraph.exists ? paragraph.frame.minY : nil
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: distance > 0 ? 0.7 : 0.3))
            let end = start.withOffset(CGVector(dx: 0, dy: -max(-height / 3, min(height / 3, distance))))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.1)
            // The text ends here and moves no further.
            if let before, abs(paragraph.frame.minY - before) < 1 { break }
        }
        let point = self.place(of: word, in: text, font: font)
        point.tap()
        XCTAssertTrue(self.app.buttons["Исправить"].waitForExistence(timeout: 5), "The menu opens at \(word)")
        return point.screenPoint
    }

    private func type(_ text: String, into field: XCUIElement) {
        let isReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hasKeyboardFocus == true"), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [isReady], timeout: 10), .completed, "The row takes the keyboard by itself")
        field.typeText(text)
    }

    private func clearDictionary() {
        self.openSection("settings", title: "Настройки")
        let row = self.app.buttons["settings.dictionary"]
        for _ in 0..<4 where !(row.exists && row.isHittable) { app.collectionViews.firstMatch.swipeUp() }
        row.tap()
        let medicine = self.app.switches["dictionary.list.medicine"]
        XCTAssertTrue(medicine.waitForExistence(timeout: 5))
        self.capture("10-learned")
        if medicine.value as? String == "1" { medicine.switches.firstMatch.tap() }
        let words = self.app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "dictionary.word."))
        while words.firstMatch.exists {
            let count = words.count
            words.firstMatch.swipeLeft()
            if self.app.buttons["Удалить"].waitForExistence(timeout: 2) { self.app.buttons["Удалить"].tap() }
            let isGone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in words.count < count }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [isGone], timeout: 5), .completed)
        }
    }

    private func capture(_ step: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        attachment.name = "word-correction-\(device)-\(step)"
        attachment.lifetime = .keepAlways
        add(attachment)
        reviewNativeScreenshotIfRequested(
            step,
            namePrefix: "word-correction-\(device)",
            revision: ProcessInfo.processInfo.environment["PICHI_TEST_REVISION"] ?? "working-tree"
        )
    }
}
