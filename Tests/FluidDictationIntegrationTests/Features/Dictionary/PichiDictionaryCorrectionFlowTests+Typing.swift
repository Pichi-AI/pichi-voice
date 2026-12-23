import AppKit
@testable import FluidVoice_Debug
import XCTest

#if DEBUG
/// Whole scenes in front of a field of another program: every key is counted as the Mac counts it, and shown by the program.
extension PichiDictionaryCorrectionFlowTests {
    private struct Scene {
        let history: TranscriptionHistoryStore
        let id: UUID
        @MainActor var text: String? { self.history.entries.first { $0.id == self.id }?.processedText }
    }

    private func open(_ text: String) async throws -> (scene: Scene, row: DictationHistoryCorrectionSession) {
        let defaults = try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil))
        let folder = self.directory.appendingPathComponent(UUID().uuidString)
        let history = TranscriptionHistoryStore(writer: .init(defaults: defaults, url: folder.appendingPathComponent("history.sqlite3")),
            audioStore: DictationAudioHistoryStore(rootDirectory: folder),
            removeDictionaryEvidence: { _ in })
        try await history.waitUntilLoaded()
        let id = UUID()
        history.addEntry(id: id, rawText: text, processedText: text, appName: "Fixture", windowTitle: "Fixture")
        let row = try XCTUnwrap(DictationHistoryCorrectionSession(history: history,
            entryID: id,
            deliveredText: text,
            profile: PrivateProfileStorage.current))
        return (.init(history: history, id: id), row)
    }

    /// Records, then pastes the dictated text into what the field shows. A hint is not part of its text.
    private func dictate(_ text: String, before: String = "", isHint: Bool = false) async throws -> Scene {
        self.tracker.cancel()
        self.panel.dismiss()
        SettingsStore.shared.customDictionaryEntries = []
        self.shown = 0
        self.field.answers = true
        self.field.focused = true
        self.field.keysPressed = 100
        self.field.value = before
        self.field.selection = .init(location: isHint ? 0 : before.utf16.count, length: 0)
        self.tracker.finishForDictation()
        let (scene, row) = try await self.open(text)
        self.field.value = (isHint ? "" : before) + text
        self.field.selection = .init(location: self.field.value.utf16.count, length: 0)
        self.field.secondsSinceLastInput = .infinity
        self.tracker.beginObservingInsertion(text, targetPID: nil, historyCorrection: row)
        return scene
    }

    private func press(shown: Bool = true, _ change: () -> Void = {}) async {
        self.field.keysPressed = (self.field.keysPressed ?? 0) + 1
        self.field.secondsSinceLastInput = 0
        change()
        if shown { self.tracker.observe(self.field.snapshot()) }
        await self.finish(.milliseconds(120))
    }

    private func type(_ text: String) async {
        for character in text {
            await self.press {
                let selection = self.field.selection ?? .init(location: 0, length: 0)
                self.field.value = (self.field.value as NSString).replacingCharacters(in: selection, with: String(character))
                self.field.selection = .init(location: selection.location + String(character).utf16.count, length: 0)
            }
        }
    }

    /// A held key counts once, however many letters it deletes.
    private func hold(_ letters: Int) async {
        self.field.keysPressed = (self.field.keysPressed ?? 0) + 1
        self.field.secondsSinceLastInput = 0
        for _ in 0..<letters {
            let last = NSRange(location: (self.field.selection?.location ?? 0) - 1, length: 1)
            self.field.value = (self.field.value as NSString).replacingCharacters(in: last, with: "")
            self.field.selection = .init(location: last.location, length: 0)
            self.tracker.observe(self.field.snapshot())
            await self.finish(.milliseconds(40))
        }
    }

    private func click(_ selection: NSRange) async {
        self.field.secondsSinceLastInput = 0
        self.field.selection = selection
        self.tracker.observe(self.field.snapshot())
        await self.finish(.milliseconds(120))
    }

    private func retype(_ word: String, as new: String) async {
        await self.click((self.field.value as NSString).range(of: word))
        await self.type(new)
    }

    private func send(showing hint: String = "", byKey: Bool = true) async {
        if !byKey { self.field.keysPressed = (self.field.keysPressed ?? 0) - 1 }
        await self.press {
            self.field.value = hint
            self.field.selection = .init(location: 0, length: 0)
        }
    }

    private func rest(_ time: Duration = .seconds(4)) async {
        self.field.secondsSinceLastInput = .infinity
        await self.finish(time)
        await self.finish(.seconds(1))
    }

    func testAMessageSentAtOnceTeachesItsWordAlsoWhenAHintAppears() async throws {
        // Claude, ChatGPT and Slack give the hint of the empty field as its text, some of them only after the first message.
        for (before, hint) in [("", ""), ("Ask anything\n", "Ask anything\n"), ("", "Message general\n")] {
            let scene = try await self.dictate("Open Zarbina and Zarbina now", before: before, isHint: !before.isEmpty)
            await self.retype("Zarbina", as: "Zorbina")
            await self.send(showing: hint)
            await self.rest()
            self.assertSaved("Zorbina")
            XCTAssertEqual(self.entries.first?.triggers, ["Zarbina"], hint)
            XCTAssertEqual(scene.text, "Open Zorbina and Zorbina now", hint)
            XCTAssertEqual(self.field.value, hint)
            XCTAssertEqual(self.field.writes, 0)
            XCTAssertEqual(self.tracker.endReason, "cleared")
            await scene.history.finishPendingWrites()
        }
    }

    func testAMessageSentWithoutACorrectionTeachesNothing() async throws {
        for (text, before) in [("Zarbina", "Ask anything\n"), ("Zarbina", ""), ("Hello", ""), ("Open Zarbina and Zarbina now", "")] {
            let scene = try await self.dictate(text, before: before, isHint: !before.isEmpty)
            await self.send(showing: "Ask anything\n")
            await self.rest()
            XCTAssertEqual(self.shown, 0, text)
            XCTAssertTrue(self.entries.isEmpty, text)
            XCTAssertEqual(scene.text, text)
            await scene.history.finishPendingWrites()
        }
    }

    func testAWholeDictationTypedAnewIsNotTakenForAHint() async throws {
        let scene = try await self.dictate("Zarbina")
        await self.click(.init(location: 0, length: 7))
        await self.type("Zorbina")
        await self.rest()
        self.assertSaved("Zorbina")
        XCTAssertEqual(scene.text, "Zorbina")
        await scene.history.finishPendingWrites()
    }

    func testHalfAWordIsNotLearnedWhenItsLastKeysWereNeverShown() async throws {
        for ending in ["sent", "closed", "recording"] {
            for unseen in [0, 2] {
                let scene = try await self.dictate("Open Zarbina and Zarbina now")
                await self.retype("Zarbina", as: unseen == 0 ? "Zorbina" : "Zorbi")
                for _ in 0..<unseen { await self.press(shown: false) }
                switch ending {
                case "sent": await self.send(showing: "Ask anything\n")
                case "closed": await self.press(shown: false); self.tracker.observe(.init(value: nil, selection: nil))
                default: await self.press(shown: false); self.tracker.finishForDictation()
                }
                await self.rest()
                XCTAssertEqual(self.entries.map(\.replacement), unseen == 0 ? ["Zorbina"] : [], "\(ending) \(unseen)")
                XCTAssertEqual(self.shown, unseen == 0 ? 1 : 0, "\(ending) \(unseen)")
                XCTAssertEqual(scene.text, unseen == 0 ? "Open Zorbina and Zorbina now" : "Open Zarbina and Zarbina now")
                await scene.history.finishPendingWrites()
            }
        }
    }

    func testAHeldBackspaceTeachesNoRemainderOfTheText() async throws {
        for (dictated, isTyped) in [("Zarbina", false), ("Open the Zarbina", false), ("Open the Zarbina", true)] {
            let scene = try await self.dictate(dictated, before: "Ask anything\n", isHint: true)
            if isTyped { await self.retype("Zarbina", as: "Zorbina") }
            await self.hold(self.field.value.utf16.count - 1)
            self.field.value = "Ask anything\n"
            self.field.selection = .init(location: 0, length: 0)
            self.tracker.observe(self.field.snapshot())
            await self.rest()
            XCTAssertEqual(self.shown, 0, dictated)
            XCTAssertTrue(self.entries.isEmpty, dictated)
            XCTAssertEqual(scene.text, dictated)
            await scene.history.finishPendingWrites()
        }
    }

    func testATypoTakenBackBeforeSendingLeavesTheWholeWord() async throws {
        for byKey in [true, false] {
            let scene = try await self.dictate("Open Zarbina")
            await self.retype("Zarbina", as: "Zorbinaa")
            await self.hold(1)
            // To reach for the mouse takes longer than the next key.
            if !byKey { await self.finish(.milliseconds(700)) }
            await self.send(showing: "Ask anything\n", byKey: byKey)
            await self.rest()
            self.assertSaved("Zorbina")
            XCTAssertEqual(scene.text, "Open Zorbina")
            await scene.history.finishPendingWrites()
        }
    }

    func testAWordThatOnlyLostItsEndIsLearnedWhenItStaysInTheText() async throws {
        for isSent in [true, false] {
            let scene = try await self.dictate("Open Zorbinaa")
            await self.hold(1)
            if isSent { await self.send() }
            await self.rest()
            XCTAssertEqual(self.entries.map(\.replacement), isSent ? [] : ["Zorbina"])
            XCTAssertEqual(scene.text, "Open Zorbina", "The history follows the text in any case")
            await scene.history.finishPendingWrites()
        }
    }

    func testTypingOnAfterTheLastWordTeachesOnlyThatWord() async throws {
        for (dictated, word, typed, after, heard) in [
            ("Open the Zarbina", "Zarbina", "Zorbina", " and then we go", "Zarbina"),
            ("Open the Zarbina", "Zarbina", "Zorbina", ". Then we go", "Zarbina"),
            ("Открой пиччи", "пиччи", "Pichi", " и потом закрой", "пиччи")
        ] {
            let scene = try await self.dictate(dictated)
            await self.retype(word, as: typed + after)
            await self.rest()
            self.assertSaved(typed)
            XCTAssertEqual(self.entries.first?.triggers, [heard], after)
            XCTAssertEqual(scene.text, dictated.replacingOccurrences(of: word, with: typed), after)
            XCTAssertEqual(self.field.value, dictated.replacingOccurrences(of: word, with: typed) + after)
            await scene.history.finishPendingWrites()
        }
    }

    func testNamesOfSeveralWordsAndWithSignsReachTheOtherPlaces() async throws {
        for (heard, name) in [("Node JS", "Node.js"), ("C plus plus", "C++"), ("C sharp", "C#"), ("си шарп", "C#"), ("R and D", "R&D"),
                              ("пичи эй ай", "pichi.ai"), ("пиччи войс", "Pichi Voice"), ("клод код", "Claude Code"),
                              // Only the dot is new.
                              ("pichi ai", "pichi.ai"), ("Nodejs", "Node.js")] {
            let scene = try await self.dictate("Use \(heard) and \(heard) now")
            await self.retype(heard, as: name)
            await self.click(.init(location: self.field.value.utf16.count, length: 0))
            await self.rest()
            let expected = "Use \(name) and \(name) now"
            self.assertSaved(name)
            XCTAssertEqual(self.field.value, expected)
            XCTAssertEqual(scene.text, expected)
            await scene.history.finishPendingWrites()
        }
    }

    func testANameBeforeANumberIsLearnedWithoutTheNumber() async throws {
        let scene = try await self.dictate("Купи айфон 15 завтра")
        await self.retype("айфон 15", as: "iPhone 15")
        await self.click(.init(location: 0, length: 0))
        await self.rest()
        self.assertSaved("iPhone")
        XCTAssertEqual(self.entries.first?.triggers, ["айфон"])
        XCTAssertEqual(scene.text, "Купи iPhone 15 завтра")
        await scene.history.finishPendingWrites()
    }

    /// A busy program shows no key while it prepares its text, and gives the caret after the keys that waited.
    private func read(_ text: String, caret: Int?, keys: Int, pressed: Int) {
        self.field.keysPressed = pressed
        self.field.secondsSinceLastInput = 0
        self.tracker.observe(.init(value: text, selection: caret.map { .init(location: $0, length: 0) }, keys: keys, isRested: false))
    }

    func testABusyProgramNeitherEndsTheWordEarlyNorTeachesHalfOfIt() async throws {
        for (caret, isShown) in [(8, true), (nil, true), (8, false), (nil, false)] {
            let scene = try await self.dictate("Open Zarbina and Zarbina now")
            await self.click(.init(location: 5, length: 7))
            self.read("Open Z and Zarbina now", caret: caret, keys: 101, pressed: 103)
            await self.finish(.milliseconds(300))
            self.read("Open Zorb and Zarbina now", caret: caret.map { $0 + 3 }, keys: 104, pressed: 106)
            await self.finish(.milliseconds(300))
            XCTAssertEqual(self.shown, 0, "The word is still being typed")
            if isShown {
                self.read("Open Zorbina and Zarbina now", caret: 12, keys: 107, pressed: 107)
                await self.finish(.milliseconds(300))
            }
            // Sent before the last letters could be read.
            self.read("", caret: 0, keys: 108, pressed: 108)
            await self.rest()
            XCTAssertEqual(self.shown, isShown ? 1 : 0)
            XCTAssertEqual(self.entries.map(\.replacement), isShown ? ["Zorbina"] : [])
            XCTAssertEqual(scene.text, isShown ? "Open Zorbina and Zorbina now" : "Open Zarbina and Zarbina now")
            await scene.history.finishPendingWrites()
        }
    }

    func testAnArrowKeyOutOfTheWordEndsItOnceTheTextShowsEveryKey() async throws {
        let scene = try await self.dictate("Open Zarbina and Zarbina now")
        await self.retype("Zarbina", as: "Zorbina")
        // Two steps to the right. The first read cannot tell them from letters that are not shown yet.
        self.read("Open Zorbina and Zarbina now", caret: 14, keys: 109, pressed: 109)
        XCTAssertEqual(self.shown, 0)
        await self.finish(.milliseconds(100))
        self.read("Open Zorbina and Zarbina now", caret: 14, keys: 109, pressed: 109)
        await self.finish(.zero)
        self.assertSaved("Zorbina")
        await scene.history.finishPendingWrites()
    }

    func testTheSamePhraseCorrectedAgainIsNotTakenForASentOne() async throws {
        // Dictated over the text that was corrected before, so the field shows that text once more.
        for isPasted in [false, true] {
            let scene = try await self.dictate("Open Zarbina now", before: "Open Zorbina now", isHint: true)
            if isPasted {
                await self.click((self.field.value as NSString).range(of: "Zarbina"))
                await self.press {
                    self.field.value = "Open Zorbina now"
                    self.field.selection = .init(location: 12, length: 0)
                }
            } else {
                await self.retype("Zarbina", as: "Zorbina")
            }
            await self.rest()
            self.assertSaved("Zorbina")
            XCTAssertNotEqual(self.tracker.endReason, "cleared")
            XCTAssertEqual(scene.text, "Open Zorbina now")
            await scene.history.finishPendingWrites()
        }
    }

    func testAnotherEndingTeachesNothingAndStaysInItsPlace() async throws {
        let scene = try await self.dictate("Открой джира, потому что джира упала")
        await self.retype("джира", as: "джиру")
        await self.click(.init(location: 0, length: 0))
        await self.rest()
        XCTAssertEqual(self.shown, 0)
        XCTAssertTrue(self.entries.isEmpty)
        XCTAssertEqual(self.field.value, "Открой джиру, потому что джира упала")
        await scene.history.finishPendingWrites()
    }

    func testTheNextDictationTellsAboutPlacesItLeft() async throws {
        let scene = try await self.dictate("Open Zarbina and Zarbina now")
        await self.retype("Zarbina", as: "Zorbina")
        self.tracker.finishForDictation()
        await self.finish(.zero)
        self.assertSaved("Zorbina")
        XCTAssertEqual(self.field.value, "Open Zorbina and Zarbina now", "A recording has begun. Nobody writes into the field now")
        XCTAssertEqual(self.panel.presentedSessions.first?.repeatFailed, true)
        await scene.history.finishPendingWrites()
    }

    func testAKeyTypedBeforeOurWriteIsConfirmedIsThePersonsOwn() async throws {
        self.field.response = .falseSuccess
        let scene = try await self.dictate("Orbis and Orbis.")
        await self.retype("Orbis", as: "Orbit")
        self.field.secondsSinceLastInput = .infinity
        await self.finish()
        XCTAssertEqual(self.field.writes, 1)
        // The program shows our text only now, and with the next letter of the person in it.
        self.field.response = .applied
        self.field.value = "Orbit and Orbit."
        await self.type("a")
        await self.rest()
        XCTAssertEqual(self.field.value, "Orbita and Orbita.")
        XCTAssertEqual(self.entries.map(\.replacement), ["Orbita"])
        XCTAssertEqual(scene.text, "Orbita and Orbita.")
        XCTAssertEqual(self.panel.presentedSessions.count, 1)
        await scene.history.finishPendingWrites()
    }

    func testAPlaceChangedAloneStillFindsTheOthersLater() async throws {
        let (scene, row) = try await self.open("Use Node JS and Node JS now")
        let first = NSRange(location: 4, length: 7)
        XCTAssertTrue(row.apply(originalDeliveredRange: first, replacement: "Node JSS", replacesAllOccurrences: false))
        XCTAssertEqual(scene.text, "Use Node JSS and Node JS now")
        XCTAssertTrue(row.apply(originalDeliveredRange: first, replacement: "Node.js"))
        XCTAssertEqual(scene.text, "Use Node.js and Node.js now")
        await scene.history.finishPendingWrites()
    }

    func testAnEntryNamedByItsIdKeepsItBesideANewOne() async throws {
        let stored = SettingsStore.CustomDictionaryEntry(triggers: ["orbeat"], replacement: "Orbit")
        let renamed = #"{"id":"\#(stored.id.uuidString)","triggers":["lumma"],"replacement":"Luma"}"#
        let unnamed = #"{"triggers":["orbeat"],"replacement":"Orbit"}"#
        for mode in ["append", "replace"] {
            for items in [[renamed, unnamed], [unnamed, renamed]] {
                SettingsStore.shared.customDictionaryEntries = [stored]
                let response = await DictionaryAPIController().handle(.init(method: "POST",
                    path: "/v1/dictionary/replacements",
                    query: [:],
                    headers: ["content-type": "application/json"],
                    body: Data(#"{"mode":"\#(mode)","entries":[\#(items.joined(separator: ","))]}"#.utf8)))
                XCTAssertEqual(response.status, 200)
                XCTAssertEqual(Set(self.entries.map(\.replacement)), ["Orbit", "Luma"], mode)
                XCTAssertEqual(self.entries.first { $0.replacement == "Luma" }?.id, stored.id, mode)
                XCTAssertEqual(Set(self.entries.map(\.id)).count, 2, mode)
            }
        }
    }

    func testALongTextBeforeTheDictationIsNoHint() async throws {
        let before = String(repeating: "Some words. ", count: 40)
        let scene = try await self.dictate("Open Zarbina now", before: before)
        await self.retype("Zarbina", as: "Zorbina")
        await self.press {
            self.field.value = before
            self.field.selection = .init(location: before.utf16.count, length: 0)
        }
        await self.rest()
        self.assertSaved("Zorbina")
        XCTAssertEqual(self.field.value, before)
        await scene.history.finishPendingWrites()
    }
}
#endif
