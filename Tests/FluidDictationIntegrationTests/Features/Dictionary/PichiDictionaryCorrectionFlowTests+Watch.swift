import AppKit
@testable import FluidVoice_Debug
import XCTest

#if DEBUG
/// How the watch of a dictated text survives a slow program, a look elsewhere and a refused write.
extension PichiDictionaryCorrectionFlowTests {
    private func undoRow(_ row: AutomaticDictionaryTrainingSession) async {
        row.undoSavedCorrection()
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while row.isUndoingSavedCorrection, ContinuousClock.now < limit {
            self.clock.advance(.milliseconds(350))
            await Task.yield()
        }
        XCTAssertFalse(row.isUndoingSavedCorrection)
    }

    func testAnUnansweredReadDoesNotFinishAHalfTypedWord() async {
        self.insert("Open Orbidesk now")
        self.edit("Open Orb now", caret: 8)
        self.field.answers = false
        self.tracker.observe(self.field.snapshot())
        await self.finish(.milliseconds(400))
        XCTAssertEqual(self.shown, 0)
        self.field.answers = true
        self.edit("Open Orbit now", caret: 10)
        await self.finish(.milliseconds(2_999))
        XCTAssertEqual(self.shown, 0)
        await self.finish(.milliseconds(1))
        self.assertSaved("Orbit")
    }

    func testALookIntoAnotherProgramDoesNotFinishAHalfTypedWord() async {
        // A short look changes nothing. After a longer one the row of the half word gives way to the whole one.
        for (away, rows) in [(2, 1), (4, 2)] {
            self.tracker.cancel()
            self.panel.dismiss()
            SettingsStore.shared.customDictionaryEntries = []
            let count = self.shown
            self.insert("Open Orbidesk now")
            self.edit("Open Orb now", caret: 8)
            self.field.focused = false
            self.tracker.observe(self.field.snapshot())
            await self.finish(.seconds(away))
            XCTAssertEqual(self.shown, count + rows - 1)
            self.field.focused = true
            self.edit("Open Orbit now", caret: 10)
            await self.finish()
            XCTAssertEqual(self.shown, count + rows)
            XCTAssertEqual(self.entries.map(\.replacement), ["Orbit"])
            XCTAssertEqual(self.panel.presentedSessions.count, 1)
        }
    }

    func testAWordIsKeptWhenTheProgramIsLeftForGood() async {
        self.insert("Open Orbidesk now")
        self.edit("Open Orbit now", caret: 10)
        self.field.focused = false
        self.tracker.observe(self.field.snapshot())
        self.field.answers = false
        self.tracker.observe(self.field.snapshot())
        await self.finish(.seconds(5))
        self.assertSaved("Orbit")
        XCTAssertEqual(self.tracker.endReason, "no_answer")
    }

    func testTheWatchTeachesTheNextWordAfterALookAway() async {
        self.insert("пиччи и чятжпт")
        self.edit("Pichi и чятжпт", caret: 5)
        await self.finish()
        self.field.focused = false
        self.tracker.observe(self.field.snapshot())
        await self.finish(.seconds(60))
        self.field.focused = true
        self.edit("Pichi и ChatGPT")
        await self.finish()
        XCTAssertEqual(self.entries.map(\.replacement), ["Pichi", "ChatGPT"])
        XCTAssertEqual(self.shown, 2)
    }

    func testAProgramThatNeverAnswersEndsTheWatchWithoutLearning() async {
        self.insert("Open Orbidesk now")
        self.edit("Open Orb now", caret: 8)
        self.field.answers = false
        self.tracker.observe(self.field.snapshot())
        await self.finish(.seconds(5))
        XCTAssertEqual(self.tracker.endReason, "no_answer")
        self.field.answers = true
        self.edit("Open Orbit now", caret: 10)
        await self.finish()
        XCTAssertEqual(self.shown, 0)
        XCTAssertTrue(self.entries.isEmpty)
    }

    func testTheNextDictationSeesACorrectionEvenBeforeItsFirstNotification() async {
        self.insert("Open Zarbina now")
        self.field.value = "Open Zorbina now"
        self.field.selection = .init(location: 12, length: 0)
        self.tracker.finishForDictation()
        await self.finish()
        self.assertSaved("Zorbina")
        XCTAssertEqual(self.field.writes, 0)
        XCTAssertEqual(self.tracker.endReason, "next_dictation")
    }

    func testTheFinalReadCannotLearnFromASecureOrUnansweredField() async {
        for secure in [false, true] {
            self.insert("Open Zarbina now")
            self.field.value = "Open Zorbina now"
            self.field.selection = .init(location: 12, length: 0)
            self.field.secure = secure
            self.field.answers = secure
            self.tracker.finishForDictation()
            await self.finish()
            XCTAssertTrue(self.entries.isEmpty)
            XCTAssertEqual(self.shown, 0)
            self.field.answers = true
            self.field.secure = false
        }
    }

    func testTheNextDictationTakesOneMoreLookAtAnUnfinishedWord() async {
        self.insert("Open Orbidesk now")
        self.edit("Open Orb now", caret: 8)
        // The last keys have not been reported yet when recording starts.
        self.field.value = "Open Orbit now"
        self.field.selection = .init(location: 10, length: 0)
        self.tracker.finishForDictation()
        await self.finish(.zero)
        self.assertSaved("Orbit")
        XCTAssertEqual(self.field.writes, 0)
        XCTAssertEqual(self.tracker.endReason, "next_dictation")
    }

    func testTheNextDictationDropsAWordNobodySawFinished() async {
        // One key can have started the recording. More of them are letters the program has not shown yet.
        for (keys, isSaved) in [(1, true), (3, false)] {
            self.tracker.cancel()
            SettingsStore.shared.customDictionaryEntries = []
            let count = self.shown
            self.field.secondsSinceLastInput = 0
            self.field.keysPressed = 10
            self.insert("Open Orbidesk now")
            self.field.keysPressed = 11
            self.edit("Open Orbit now", caret: 10)
            self.field.keysPressed = 11 + keys
            self.tracker.finishForDictation()
            await self.finish(.seconds(5))
            XCTAssertEqual(self.shown, count + (isSaved ? 1 : 0))
            XCTAssertEqual(self.entries.map(\.replacement), isSaved ? ["Orbit"] : [])
        }
    }

    func testSecondWordRevisedAfterSaveReplacesOneRowAndKeepsTheSpokenOrigin() async throws {
        let before = "Orbidesk, Orbidesk."
        let (scene, row) = try await self.open(before)
        self.field.value = before
        self.field.selection = .init(location: before.utf16.count, length: 0)
        self.tracker.beginObservingInsertion(before, targetPID: nil, historyCorrection: row)
        self.edit("Orbit Dsek, Orbidesk.", caret: 10)
        await self.finish()
        self.assertSaved("Orbit Dsek")
        XCTAssertEqual(self.field.value, "Orbit Dsek, Orbit Dsek.")
        self.field.secondsSinceLastInput = 0.1
        self.edit("Orbit Desk, Orbit Dsek.", caret: 10)
        self.field.secondsSinceLastInput = 1
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbit Desk, Orbit Desk.")
        XCTAssertEqual(scene.text, self.field.value)
        XCTAssertEqual(scene.history.entries.first?.sourceFragments.first?.originalRange, (before as NSString).range(of: "Orbidesk"))
        XCTAssertEqual(self.panel.presentedSessions.count, 1)
        let current = try XCTUnwrap(self.panel.presentedSessions.first)
        XCTAssertEqual(current.savedCorrection?.heardText, "Orbidesk")
        XCTAssertEqual(current.savedCorrection?.correctedText, "Orbit Desk")
        XCTAssertEqual(self.entries.map(\.replacement), ["Orbit Desk"])
        XCTAssertEqual(self.entries.first?.triggers, ["Orbidesk"])
        XCTAssertEqual(ASRService.applyCustomDictionary("Orbidesk"), "Orbit Desk")
        await self.undoRow(current)
        XCTAssertTrue(self.entries.isEmpty)
        XCTAssertEqual(self.field.value, "Orbit Desk, Orbidesk.")
        XCTAssertEqual(scene.text, "Orbit Desk, Orbit Desk.")
        XCTAssertEqual(ASRService.applyCustomDictionary("Orbidesk"), "Orbidesk")
        await scene.history.finishPendingWrites()
    }

    func testSendWhileFirstSpellingIsQueuedSavesOnlyTheRevisedPhrase() async {
        self.insert("Orbidesk")
        self.edit("Orbt Desk")
        self.clock.advance(.seconds(3))
        // The old preparation task cannot run until the main actor yields.
        self.edit("Orbit Desk")
        self.edit("")
        await self.finish()
        self.assertSaved("Orbit Desk")
        XCTAssertEqual(self.entries.first?.triggers, ["Orbidesk"])
        XCTAssertEqual(self.field.writes, 0)
    }

    func testRevisingTheLastQueuedCorrectionReusesItsSlotInOrder() async {
        // Fill every slot before the first lookup can complete. The digits
        // distinguish the entries without creating any permanent triggers.
        let suffixes = (0..<31).map { String(format: "%02d", $0) }
        for suffix in suffixes {
            self.insert("Open Zarbina" + suffix + " now")
            self.edit("Open Zorbina" + suffix + " now", caret: 14)
            self.edit("")
        }
        self.insert("Orbidesk")
        self.edit("Orbit Dsek")
        self.clock.advance(.seconds(3))
        self.edit("Orbit Desk")
        self.edit("")
        XCTAssertEqual(self.shown, 0)
        await self.finish()
        let expected = suffixes.map { "Zorbina" + $0 } + ["Orbit Desk"]
        XCTAssertEqual(self.entries.map(\.replacement), expected)
        XCTAssertEqual(self.panel.presentedSessions.compactMap { $0.savedCorrection?.correctedText }, expected)
        XCTAssertEqual(self.entries.flatMap(\.triggers), ["Orbidesk"])
    }

    func testProfileTransitionDiscardsQueuedWordSavesBeforeTheyCanRun() async {
        for word in ["Zorbina", "Zorbino"] {
            self.insert("Zarbina")
            self.edit(word)
            self.edit("")
        }
        await self.tracker.prepareForPrivateProfileTransition()
        await self.finish()
        XCTAssertTrue(self.entries.isEmpty)
        XCTAssertEqual(self.shown, 0)
    }

    func testAFailedRepeatDoesNotEndTheWatch() async throws {
        for response in [CorrectionTestField.Response.rejected, .falseSuccess] {
            self.tracker.cancel()
            self.panel.dismiss()
            SettingsStore.shared.customDictionaryEntries = []
            let writes = self.field.writes
            self.field.response = response
            self.insert("пиччи, пиччи, чятжпт и чятжпт")
            self.edit("Pichi, пиччи, чятжпт и чятжпт", caret: 5)
            await self.finish()
            await self.finish(.seconds(1))
            self.field.response = .applied
            self.edit("Pichi, пиччи, ChatGPT и чятжпт", caret: 21)
            await self.finish()
            XCTAssertEqual(self.entries.map(\.replacement), ["Pichi", "ChatGPT"])
            // One refused write is enough for this text. Both rows say that other places were left.
            XCTAssertEqual(self.field.writes, writes + 1)
            XCTAssertEqual(self.field.value, "Pichi, пиччи, ChatGPT и чятжпт")
            XCTAssertEqual(self.panel.presentedSessions.map(\.repeatFailed), [true, true])
        }
    }

    func testALateRepeatTogetherWithTheNextWordKeepsTheTextMapped() async {
        self.field.response = .falseSuccess
        self.insert("пиччи, пиччи и чятжпт")
        self.edit("Pichi, пиччи и чятжпт", caret: 5)
        await self.finish()
        // One notification brings our replacement and the first letters of the next correction.
        self.edit("Pichi, Pichi и Ch", caret: 17)
        self.edit("Pichi, Pichi и ChatGPT")
        await self.finish()
        await self.finish()
        XCTAssertEqual(self.field.writes, 1)
        XCTAssertEqual(self.entries.map(\.replacement), ["Pichi", "ChatGPT"])
        XCTAssertEqual(self.entries.map(\.triggers), [["пиччи"], ["чятжпт"]])
    }

    func testATextReplacedAcrossTheEdgeOfTheDictationEndsTheWatch() async {
        self.field.response = .falseSuccess
        self.insert("Orbis and Orbis", prefix: "cloud ", suffix: " end")
        self.edit("cloud Orbit and Orbis end", caret: 11)
        await self.finish()
        self.edit("clear text")
        XCTAssertEqual(self.tracker.endReason, "repeat_mapping")
        XCTAssertEqual(self.field.value, "clear text")
        await self.finish()
        XCTAssertEqual(self.field.writes, 1)
    }

    func testUndoReturnsPlacesAfterOtherTypingAndAfterTheWatch() async throws {
        for ending in ["typing", "away", "watch ended", "next dictation"] {
            self.tracker.cancel()
            self.panel.dismiss()
            self.insert("Orbis and ORBIS.")
            self.edit("Orbit and ORBIS.", caret: 5)
            await self.finish()
            XCTAssertEqual(self.field.value, "Orbit and Orbit.")
            let row = try XCTUnwrap(self.panel.presentedSessions.first)
            var tail = ""
            switch ending {
            case "typing": tail = " More"; self.edit("Orbit and Orbit. More")
            case "away":
                self.field.focused = false
                self.tracker.observe(self.field.snapshot())
                self.field.focused = true
            case "watch ended": self.tracker.cancel()
            default: tail = " пиччи"; self.insert("пиччи", prefix: "Orbit and Orbit. ")
            }
            await self.undoRow(row)
            XCTAssertEqual(self.field.value, "Orbit and ORBIS." + tail, ending)
            XCTAssertTrue(row.didUndoSavedCorrection, ending)
            XCTAssertTrue(self.entries.isEmpty, ending)
        }
    }

    func testUndoLeavesAnEditedPlaceAndSaysSo() async throws {
        self.insert("Orbis, Orbis and Orbis.")
        self.edit("Orbit, Orbis and Orbis.", caret: 5)
        await self.finish()
        XCTAssertEqual(self.field.value, "Orbit, Orbit and Orbit.")
        self.edit("Orbit, Orbital and Orbit.", caret: 14)
        self.tracker.cancel()
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        await self.undoRow(row)
        XCTAssertEqual(self.field.value, "Orbit, Orbital and Orbis.")
        XCTAssertFalse(row.didUndoSavedCorrection)
        XCTAssertTrue(row.isUndoIncomplete)
        XCTAssertTrue(self.entries.isEmpty)
        // The person's own word stays. Another click has nothing left to do and repeats no dictionary change.
        await self.undoRow(row)
        XCTAssertEqual(self.field.value, "Orbit, Orbital and Orbis.")
        XCTAssertTrue(row.didUndoSavedCorrection)
    }

    func testUndoWhileTheProgramIsAwayCanBeRepeated() async throws {
        self.insert("Orbis and Orbis.")
        self.edit("Orbit and Orbis.", caret: 5)
        await self.finish()
        self.tracker.cancel()
        self.field.focused = false
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        await self.undoRow(row)
        XCTAssertEqual(self.field.value, "Orbit and Orbit.")
        XCTAssertTrue(row.isUndoIncomplete)
        XCTAssertTrue(row.canUndo)
        self.field.focused = true
        await self.undoRow(row)
        XCTAssertEqual(self.field.value, "Orbit and Orbis.")
        XCTAssertTrue(row.didUndoSavedCorrection)
    }

    func testOrdinaryWordsNeitherOpenTheWindowNorEnterTheDictionary() async {
        for (heard, corrected) in [("home", "Home"), ("Monday", "Tuesday"), ("сегодня", "завтра"), ("files", "documents")] {
            self.tracker.cancel()
            self.insert("Say \(heard) now")
            self.edit("Say \(corrected) now", caret: 4 + corrected.utf16.count)
            await self.finish()
            XCTAssertEqual(self.shown, 0, corrected)
            XCTAssertTrue(self.entries.isEmpty, corrected)
        }
        // A name and an invented word are learned as before.
        self.insert("Say orbidesk now")
        self.edit("Say Orbidesk now", caret: 12)
        await self.finish()
        self.assertSaved("Orbidesk")
    }

    func testAnotherWordOrPersonStaysInItsPlace() async {
        let names = DictionaryKnownWords.tellsRussianNames ? [("Маше", "Пете")] : []
        for (heard, corrected) in [("Monday", "Tuesday"), ("так", "вот"), ("джира", "джиру"), ("John", "Mary")] + names {
            self.insert("\(heard) or \(heard)")
            self.edit("\(corrected) or \(heard)", caret: corrected.utf16.count)
            await self.finish()
            XCTAssertEqual(self.field.value, "\(corrected) or \(heard)")
        }
        XCTAssertEqual(self.field.writes, 0)
        XCTAssertEqual(self.shown, 0)
        XCTAssertTrue(self.entries.isEmpty)
    }

    func testParagraphsOfAWebEditorAreWatched() async {
        // The editor shows the empty line as one break and reports its caret one unit short.
        let dictated = "Open Orbidesk\n\nnow “soon”…"
        self.field.value = "Open Orbidesk\nnow \"soon\"..."
        self.field.selection = .init(location: self.field.value.utf16.count - 1, length: 0)
        self.tracker.beginObservingInsertion(dictated, targetPID: nil)
        self.edit("Open Orbit\nnow \"soon\"...", caret: 10)
        await self.finish()
        self.assertSaved("Orbit")
    }

    /// The first word is corrected in a formatted editor whose caret offsets leave out the line breaks.
    private func correctInRichEditor(_ paragraphs: [String]) async -> RichEditor {
        let editor = RichEditor(paragraphs, caret: paragraphs.joined().utf16.count)
        self.field.rich = editor
        self.tracker.beginObservingInsertion(paragraphs.joined(separator: "\n\n"), targetPID: nil)
        editor.selection = .init(location: 0, length: 8)
        editor.insert("Orbit")
        self.tracker.observe(self.field.snapshot())
        await self.finish()
        return editor
    }

    func testParagraphsOfAFormattedEditorRepeatTheCorrectionAndItsUndo() async throws {
        let editor = await self.correctInRichEditor(["Orbidesk one", "now Orbidesk and Orbidesk"])
        self.assertSaved("Orbit")
        XCTAssertEqual(editor.paragraphs, ["Orbit one", "now Orbit and Orbit"])
        XCTAssertEqual(editor.selection, NSRange(location: 5, length: 0))
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        XCTAssertFalse(row.repeatFailed)
        await self.undoRow(row)
        XCTAssertEqual(editor.paragraphs, ["Orbit one", "now Orbidesk and Orbidesk"])
        XCTAssertTrue(row.didUndoSavedCorrection)
        XCTAssertEqual(self.field.writes, 2)
    }

    func testAWriteThatEndedHalfwayWarnsAndUndoesOnlyItsOwnPlaces() async throws {
        var isIdle = true
        self.field.canType = { isIdle }
        let paragraphs = ["Orbidesk one", "now Orbidesk and Orbidesk"], editor = RichEditor(paragraphs, caret: 37)
        self.field.rich = editor
        editor.onType = { _ in isIdle = false }
        self.tracker.beginObservingInsertion(paragraphs.joined(separator: "\n\n"), targetPID: nil)
        editor.selection = .init(location: 0, length: 8)
        editor.insert("Orbit")
        self.tracker.observe(self.field.snapshot())
        await self.finish()
        self.assertSaved("Orbit")
        XCTAssertEqual(editor.paragraphs, ["Orbit one", "now Orbidesk and Orbit"])
        XCTAssertEqual(self.field.writes, 1, "The person has gone on, so nothing is written again")
        let row = try XCTUnwrap(self.panel.presentedSessions.first)
        XCTAssertTrue(row.repeatFailed)
        XCTAssertTrue(row.hasRepeats)
        isIdle = true
        editor.onType = nil
        await self.undoRow(row)
        XCTAssertEqual(editor.paragraphs, ["Orbit one", "now Orbidesk and Orbidesk"])
        XCTAssertTrue(row.didUndoSavedCorrection)
    }

    func testAHeldKeyDoesNotUseUpTheAttemptsOfAFormattedEditor() async {
        self.field.canType = { false }
        let editor = await self.correctInRichEditor(["Orbidesk one", "now Orbidesk"])
        for _ in 0..<40 { await self.finish(.milliseconds(250)) }
        XCTAssertEqual(editor.paragraphs, ["Orbit one", "now Orbidesk"])
        XCTAssertLessThan(self.field.writes, DictionaryCorrectionRepeats.maximumWrites / 2)
        self.field.canType = { true }
        await self.finish()
        XCTAssertEqual(editor.paragraphs, ["Orbit one", "now Orbit"])
    }

    func testAPlainFieldWithAnInexactCaretIsNotWritten() async {
        self.field.value = "Orbidesk one\nnow Orbidesk"
        self.field.selection = .init(location: self.field.value.utf16.count - 1, length: 0)
        self.tracker.beginObservingInsertion("Orbidesk one\n\nnow Orbidesk", targetPID: nil)
        self.edit("Orbit one\nnow Orbidesk", caret: 5)
        await self.finish()
        self.assertSaved("Orbit")
        XCTAssertEqual(self.field.value, "Orbit one\nnow Orbidesk")
        XCTAssertEqual(self.field.writes, 0)
    }

    func testAnUncertainPlaceOfTheDictationIsNotWatched() {
        typealias Anchor = DictionaryCorrectionAnchor
        XCTAssertEqual(Anchor.range(of: "Open\n\nnow", value: "Open\nnow", caret: 7), .init(location: 0, length: 8))
        XCTAssertEqual(Anchor.range(of: "Open - now", value: "so Open \u{2013} now", caret: 13), .init(location: 3, length: 10))
        XCTAssertNil(Anchor.range(of: "now", value: "now\nnow", caret: 5))
        XCTAssertNil(Anchor.range(of: "Open\n\nnow", value: "Open\nnow and much later text", caret: 28))
        XCTAssertNil(Anchor.range(of: "Open now", value: "Open\nthen now", caret: 13))
    }

    func testLateSelectionIsAlwaysPutBack() throws {
        let text = "Orbit and Orbis.", caret = NSRange(location: 5, length: 0)
        let scope = NSRange(location: 0, length: text.utf16.count)
        let first = try XCTUnwrap(DictionaryCorrectionReplacementPlan.unfinishedRanges(of: "Orbis", replacement: "Orbit", in: text, scope: scope).first)
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: text, range: first, replacement: "Orbit", scope: scope, matchingCaseVariants: true))
        // The program applies the selection, but answers neither that call nor the next reads in time.
        for (selectAnswers, silentReads) in [(false, 0), (false, 2), (true, 1), (true, 3)] {
            var selection = caret, silent = 0, sent = 0
            _ = plan.writeOnce(scope: scope, before: caret, after: caret, access: (true, false), read: {
                if silent > 0 { silent -= 1; return .init(value: nil, selection: nil, isAnswered: false) }
                return .init(value: text, selection: selection)
            }, select: { range in
                selection = range
                guard range == scope else { return true }
                silent = silentReads
                return selectAnswers
            }, send: { _, _ in sent += 1; return true })
            XCTAssertEqual(selection, caret, "\(selectAnswers) \(silentReads)")
            XCTAssertEqual(sent, 0)
        }
    }

    func testALateSelectionNeverMovesANewCaret() throws {
        let text = "Orbit and Orbis.", caret = NSRange(location: 5, length: 0), moved = NSRange(location: 8, length: 0)
        let scope = NSRange(location: 0, length: text.utf16.count)
        let first = try XCTUnwrap(DictionaryCorrectionReplacementPlan.unfinishedRanges(of: "Orbis", replacement: "Orbit", in: text, scope: scope).first)
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: text, range: first, replacement: "Orbit", scope: scope, matchingCaseVariants: true))
        var selection = caret
        _ = plan.writeOnce(scope: scope, before: caret, after: caret, access: (true, false), read: {
            .init(value: text, selection: selection)
        }, select: { _ in selection = moved; return false }, send: { _, _ in XCTFail(); return true })
        XCTAssertEqual(selection, moved)
    }

    func testAWholeValueWaitsForTheFieldAndReturnsTheCaret() throws {
        let text = "Orbit and Orbis.", caret = NSRange(location: 5, length: 0)
        let scope = NSRange(location: 0, length: text.utf16.count)
        let first = try XCTUnwrap(DictionaryCorrectionReplacementPlan.unfinishedRanges(of: "Orbis", replacement: "Orbit", in: text, scope: scope).first)
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: text, range: first, replacement: "Orbit", scope: scope, matchingCaseVariants: true))
        var value = text, selection = caret, reads = 0
        _ = plan.writeOnce(scope: scope, before: caret, after: caret, access: (false, true), read: {
            reads += 1
            if reads == 4 { value = "Orbit and Orbit."; selection = .init(location: 16, length: 0) }
            return .init(value: value, selection: selection)
        }, select: { selection = $0; return true }, send: { _, isSelected in XCTAssertFalse(isSelected); return true })
        XCTAssertEqual(value, "Orbit and Orbit.")
        XCTAssertEqual(selection, caret)
    }
}
#endif
