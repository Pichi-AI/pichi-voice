import AppKit
@testable import FluidVoice_Debug
import XCTest

#if DEBUG
/// What belongs to a corrected name, however the person writes it over the heard words.
extension PichiDictionaryCorrectionFlowTests {
    /// Backspace, one key for each letter before the caret.
    private func delete(_ letters: Int = 1) async {
        for _ in 0..<letters {
            await self.press {
                let caret = self.field.selection ?? .init(location: 0, length: 0)
                let gone = caret.length > 0 ? caret : NSRange(location: caret.location - 1, length: 1)
                self.field.value = (self.field.value as NSString).replacingCharacters(in: gone, with: "")
                self.field.selection = .init(location: gone.location, length: 0)
            }
        }
    }

    /// Option and Backspace: one key for the word before the caret and the spaces behind it.
    private func deleteWord() async {
        await self.press {
            let text = self.field.value as NSString, caret = self.field.selection?.location ?? 0
            var start = caret
            while start > 0, text.character(at: start - 1) == 32 { start -= 1 }
            while start > 0, text.character(at: start - 1) != 32 { start -= 1 }
            self.field.value = text.replacingCharacters(in: .init(location: start, length: caret - start), with: "")
            self.field.selection = .init(location: start, length: 0)
        }
    }

    private func click(behind word: String) async {
        await self.click(.init(location: NSMaxRange((self.field.value as NSString).range(of: word)), length: 0))
    }

    private func leave() async {
        await self.click(.init(location: self.field.value.utf16.count, length: 0))
        await self.rest()
    }

    func testANameHeardAsSeveralWordsAndDeletedByKeysIsLearnedWhole() async throws {
        for (dictated, heard, letters, typed, name) in [
            ("Открой пи чи и потом пи чи снова", "пи чи", 5, "Pichi", "Pichi"), ("Открой пи чи. Потом пи чи.", "пи чи", 5, "Pichi", "Pichi"),
            ("Use Node JS and Node JS now", "Node JS", 3, ".js", "Node.js"), ("Спроси чат джи пи ти и чат джи пи ти потом", "чат джи пи ти", 13, "ChatGPT", "ChatGPT")
        ] {
            for byWord in [false, true] where letters > 3 || !byWord {
                let scene = try await self.dictate(dictated)
                await self.click(behind: heard)
                if byWord { for _ in heard.split(separator: " ") { await self.deleteWord() } } else { await self.delete(letters) }
                await self.type(typed)
                await self.leave()
                let expected = dictated.replacingOccurrences(of: heard, with: name)
                self.assertSaved(name)
                XCTAssertEqual(self.field.value, expected, "by word: \(byWord)")
                XCTAssertEqual(scene.text, expected, "by word: \(byWord)")
                await scene.history.finishPendingWrites()
            }
        }
    }

    func testANameDeletedFromTheFrontIsLearnedWhole() async throws {
        let scene = try await self.dictate("Открой пи чи сейчас")
        await self.click(.init(location: 7, length: 0))
        for _ in 0..<5 { await self.press { self.field.value = (self.field.value as NSString).replacingCharacters(in: .init(location: 7, length: 1), with: "") } }
        await self.type("Pichi")
        await self.leave()
        self.assertSaved("Pichi")
        XCTAssertEqual(scene.text, "Открой Pichi сейчас")
        await scene.history.finishPendingWrites()
    }

    func testASmallWordWrittenWithTheNameStaysInItsPlace() async throws {
        for order in ["together", "pasted", "name first", "small word first"] {
            let scene = try await self.dictate("Open Zarbina and Zarbina now")
            switch order {
            case "together": await self.retype("Zarbina", as: "the Zorbina")
            case "pasted":
                await self.click(.init(location: 5, length: 7))
                await self.press {
                    self.field.value = "Open the Zorbina and Zarbina now"
                    self.field.selection = .init(location: 16, length: 0)
                }
            case "name first":
                await self.retype("Zarbina", as: "Zorbina")
                await self.click(.init(location: 5, length: 0))
                await self.type("the ")
            default:
                await self.click(.init(location: 5, length: 0))
                await self.type("the ")
                await self.retype("Zarbina", as: "Zorbina")
            }
            await self.leave()
            self.assertSaved("Zorbina")
            XCTAssertEqual(self.entries.first?.triggers, ["Zarbina"], order)
            XCTAssertEqual(self.field.value, "Open the Zorbina and Zorbina now", order)
            if order != "small word first" { XCTAssertEqual(scene.text, "Open the Zorbina and Zorbina now", order) }
            await scene.history.finishPendingWrites()
        }
    }

    func testSmallWordsOfTheNameItselfBelongToIt() async throws {
        for (dictated, heard, name) in [("Звони фон дер лайен завтра", "фон дер лайен", "von der Leyen"), ("Звони фондерляйен завтра", "фондерляйен", "von der Leyen"),
                                        ("Запусти файнтюнинг завтра", "файнтюнинг", "fine tuning")] {
            let scene = try await self.dictate(dictated)
            await self.retype(heard, as: name)
            await self.leave()
            self.assertSaved(name)
            XCTAssertEqual(scene.text, dictated.replacingOccurrences(of: heard, with: name))
            await scene.history.finishPendingWrites()
        }
    }

    func testAFullStopMadeOfTwoSpacesEndsTheName() async throws {
        for isRead in [true, false] {
            let scene = try await self.dictate("Open the Zarbina")
            await self.retype("Zarbina", as: "Zorbina ")
            await self.press(shown: isRead) {
                self.field.value = "Open the Zorbina. "
                self.field.selection = .init(location: 18, length: 0)
            }
            await self.type("Then we go")
            await self.rest()
            self.assertSaved("Zorbina")
            XCTAssertEqual(self.entries.first?.triggers, ["Zarbina"])
            XCTAssertEqual(scene.text, "Open the Zorbina")
            await scene.history.finishPendingWrites()
        }
    }

    func testSignsBesideTheNameDoNotBelongToIt() async throws {
        for (before, after) in [("«", "»"), ("„", "“"), ("", "…"), ("", "\u{2014}then"), ("", "😀"), ("*", "*"), ("‹", "›")] {
            let heard = "Open \(before)пиччи\(after) and \(before)пиччи\(after) now"
            let scene = try await self.dictate(heard)
            await self.retype("пиччи", as: "Pichi")
            await self.leave()
            self.assertSaved("Pichi")
            XCTAssertEqual(self.entries.first?.triggers, ["пиччи"], heard)
            XCTAssertEqual(self.field.value, heard.replacingOccurrences(of: "пиччи", with: "Pichi"))
            XCTAssertEqual(scene.text, self.field.value)
            await scene.history.finishPendingWrites()
        }
    }

    func testANameThatEndsWithASignKeepsItBeforeAComma() async throws {
        let scene = try await self.dictate("Use C sharp and C sharp now")
        await self.click(.init(location: 4, length: 7))
        await self.press {
            self.field.value = "Use C#, and C sharp now"
            self.field.selection = .init(location: 7, length: 0)
        }
        await self.leave()
        self.assertSaved("C#")
        XCTAssertEqual(self.field.value, "Use C#, and C# now")
        XCTAssertEqual(scene.text, "Use C# and C# now")
        await scene.history.finishPendingWrites()
    }

    func testANameThatBeginsWithADotIsNotLearnedWithoutIt() async throws {
        for (heard, name) in [("дот энв", ".env"), ("dot net", ".NET"), ("гит игнор", ".gitignore")] {
            let scene = try await self.dictate("Use \(heard) and \(heard) now")
            await self.retype(heard, as: name)
            await self.leave()
            XCTAssertEqual(self.shown, 0, name)
            XCTAssertTrue(self.entries.isEmpty, name)
            XCTAssertEqual(self.field.value, "Use \(name) and \(heard) now")
            await scene.history.finishPendingWrites()
        }
    }

    func testAWordDeletedFirstCanBeTypedAWhileLater() async throws {
        for isAway in [false, true] {
            let scene = try await self.dictate("Open Zarbina and Zarbina now")
            await self.click(.init(location: 5, length: 7))
            await self.delete()
            if isAway { self.field.focused = false; self.tracker.observe(self.field.snapshot()) }
            await self.rest(.seconds(20))
            self.field.focused = true
            self.tracker.observe(self.field.snapshot())
            await self.type("Zorbina")
            await self.leave()
            self.assertSaved("Zorbina")
            XCTAssertEqual(self.field.value, "Open Zorbina and Zorbina now")
            XCTAssertEqual(scene.text, "Open Zorbina and Zorbina now")
            await scene.history.finishPendingWrites()
        }
    }

    func testAWordTakenOutWithItsSpaceLeavesTheHistoryAsWell() async throws {
        for (dictated, gone) in [("живу в маленькой комнате", " маленькой"), ("this is a quick test", " quick"), ("Please open the door now", " now")] {
            for isSent in [false, true] {
                let scene = try await self.dictate(dictated)
                await self.click((dictated as NSString).range(of: gone))
                await self.delete()
                if isSent { await self.send() }
                await self.rest(.seconds(70))
                XCTAssertEqual(scene.text, dictated.replacingOccurrences(of: gone, with: ""), "sent: \(isSent)")
                XCTAssertTrue(self.entries.isEmpty)
                XCTAssertEqual(self.shown, 0)
                await scene.history.finishPendingWrites()
            }
        }
    }

    func testTheHistoryFollowsPlacesWithAnotherCapital() async throws {
        for (dictated, heard, name, expected) in [
            ("Пиччи упал, потому что пиччи старый", "Пиччи", "Pichi", "Pichi упал, потому что Pichi старый"),
            ("Наш сайт пичи точка ай. Пичи точка ай открыт", "пичи точка ай", "pichi.ai", "Наш сайт pichi.ai. Pichi.ai открыт"),
            ("Мой айфон новый. Айфон дорогой", "айфон", "iPhone", "Мой iPhone новый. iPhone дорогой")
        ] {
            let scene = try await self.dictate(dictated)
            await self.retype(heard, as: name)
            await self.leave()
            self.assertSaved(name)
            XCTAssertEqual(self.field.value, expected)
            XCTAssertEqual(scene.text, expected)
            await scene.history.finishPendingWrites()
        }
    }

    func testTwoCorrectionsAfterEachOtherBothReachTheHistory() async throws {
        let scene = try await self.dictate("Пиччи и клод код, потом пиччи и клод код")
        await self.retype("Пиччи", as: "Pichi")
        await self.leave()
        await self.retype("клод код", as: "Claude Code")
        await self.leave()
        XCTAssertEqual(self.field.value, "Pichi и Claude Code, потом Pichi и Claude Code")
        XCTAssertEqual(scene.text, self.field.value)
        await scene.history.finishPendingWrites()
    }

    func testKeysWithoutALetterDoNotLoseAWordSentAtOnce() async throws {
        for reason in ["layout", "another field"] {
            let scene = try await self.dictate("Открой пиччи")
            await self.delete(5)
            if reason == "layout" {
                await self.press()
                self.tracker.layoutChanged()
            } else {
                self.field.focused = false
                self.tracker.observe(self.field.snapshot())
                for _ in 0..<20 { await self.press(shown: false) }
                self.field.focused = true
                self.tracker.observe(self.field.snapshot())
            }
            await self.type("Pichi")
            await self.send()
            await self.rest()
            self.assertSaved("Pichi")
            XCTAssertEqual(scene.text, "Открой Pichi", reason)
            await scene.history.finishPendingWrites()
        }
    }

    func testBackspacesAndLettersOfOneReadAreCountedEach() async throws {
        for (seen, isWhole) in [("Open the Zorbina", true), ("Open the Zorb", false)] {
            let scene = try await self.dictate("Open the Zarbina")
            // Six Backspaces and six letters. The program tells nothing in between.
            self.read("Open the Z", caret: 10, keys: 106, pressed: 106)
            await self.finish(.milliseconds(200))
            self.read(seen, caret: seen.utf16.count, keys: 112, pressed: 112)
            await self.finish(.milliseconds(60))
            await self.send()
            await self.rest()
            XCTAssertEqual(self.entries.map(\.replacement), isWhole ? ["Zorbina"] : [], "Half a word is never learned")
            XCTAssertEqual(scene.text, isWhole ? "Open the Zorbina" : "Open the Zarbina")
            await scene.history.finishPendingWrites()
        }
    }

    func testAProgramSeveralLettersBehindTeachesNoHalfWord() async throws {
        for isShownLater in [false, true] {
            let scene = try await self.dictate("Open the Zarbina")
            // One key for the word and seven letters. The program shows three of them: with the six letters that are gone it looks
            // like eight single keys.
            self.read("Open the Zor", caret: 12, keys: 108, pressed: 108)
            await self.finish(.milliseconds(60))
            if isShownLater {
                self.read("Open the Zorbi", caret: 14, keys: 108, pressed: 108)
                await self.finish(.milliseconds(60))
            }
            await self.send()
            await self.rest()
            XCTAssertTrue(self.entries.isEmpty, "later: \(isShownLater)")
            XCTAssertEqual(scene.text, "Open the Zarbina", "later: \(isShownLater)")
            await scene.history.finishPendingWrites()
        }
    }

    /// Right Option starts a recording without a key press of its own, so none may be missing.
    func testARecordingStartedByAModifierEndsTheWord() async throws {
        for (typed, isBehind, isTakenBack) in [("Zorbina", false, false), ("Zorbin", true, false), ("Zorbinaa", false, true)] {
            let scene = try await self.dictate("Open the Zarbina")
            await self.retype("Zarbina", as: typed)
            if isBehind { await self.press(shown: false) }
            if isTakenBack { await self.delete() }
            self.field.endsWithModifier = true
            self.tracker.finishForDictation()
            await self.rest()
            XCTAssertEqual(self.entries.map(\.replacement), isBehind ? [] : ["Zorbina"], typed)
            XCTAssertEqual(scene.text, isBehind ? "Open the Zarbina" : "Open the Zorbina", typed)
            await scene.history.finishPendingWrites()
        }
    }

    func testTheEndOfALongerNameIsAwaited() async throws {
        let scene = try await self.dictate("Open the orbit disk")
        await self.retype("orbit disk", as: "Orbi Desk and more")
        await self.leave()
        self.assertSaved("Orbi Desk")
        XCTAssertEqual(scene.text, "Open the Orbi Desk")
        await scene.history.finishPendingWrites()
    }
}
#endif
