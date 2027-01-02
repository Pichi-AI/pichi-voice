import Foundation
@testable import PichiVoiceMobile
import SwiftUI
import UIKit
import XCTest

/// The person's words, ready-made dictionaries and loaded files, in a folder and settings of each test.
@MainActor
final class MobileWordDictionaryTests: XCTestCase {
    private var root: URL!
    private var settings: SettingsStore!

    override func setUp() async throws {
        let name = "MobileWordDictionaryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.addTeardownBlock { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: root) }
        self.settings = SettingsStore(defaults: defaults)
        self.root = root
    }

    /// Reads what is saved, as the next launch does.
    private func dictionary() -> MobileWordDictionary {
        .init(folder: self.root.appendingPathComponent("Dictionaries"), settings: self.settings)
    }

    private static let ours = ["companies", "medicine", "office"]

    private static func medicine(of dictionary: MobileWordDictionary) throws -> MobileWordList {
        try XCTUnwrap(dictionary.lists.first { $0.id == "medicine" })
    }

    // MARK: - Own words

    func testOwnWordsAreKeptNewestFirstAndOnlyOnce() throws {
        let dictionary = self.dictionary()
        try dictionary.add("  Pichi Voice ")
        try dictionary.add("Ефремцев")
        XCTAssertEqual(dictionary.words.map(\.replacement), ["Ефремцев", "Pichi Voice"])
        self.assert(.alreadyThere) { try dictionary.add("ефремцев") }
        self.assert(.notAWord) { try dictionary.add("…") }
        self.assert(.notAWord) { try dictionary.add(String(repeating: "а", count: 81)) }

        let id = dictionary.words[1].id
        self.assert(.alreadyThere) { try dictionary.change(id, to: "Ефремцев") }
        try dictionary.change(id, to: "PICHI Voice")
        try dictionary.remove(dictionary.words[0].id)
        XCTAssertEqual(self.dictionary().words.map(\.replacement), ["PICHI Voice"], "Kept for the next launch")
    }

    func testRenamingAWordKeepsHowItIsHeard() throws {
        self.settings.customDictionaryEntries = [.init(triggers: ["пичи"], replacement: "Pichi")]
        let dictionary = self.dictionary()
        try dictionary.change(dictionary.words[0].id, to: "Pichi Voice")
        XCTAssertEqual(try self.corrected("Открой пичи", by: dictionary), "Открой Pichi Voice")
    }

    /// A tablet has only a few threads for all tasks, and the page after Stop needs one of them.
    func testWaitingForLargeDictionariesLeavesTheThreadsToOtherWork() async throws {
        let index = self.dictionary().everything
        let lock = try XCTUnwrap(Mirror(reflecting: index).descendant("lock") as? NSLock)
        lock.lock()
        var ready = 0, others = 0
        let readers = (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { _ in Task { _ = await index.prepared(); ready += 1 } }
        try await Task.sleep(for: .milliseconds(200))
        let other = Task { await Task.detached(priority: .userInitiated) {}.value; others += 1 }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(ready, 0)
        XCTAssertEqual(others, 1, "Other work waits for the dictionaries")
        lock.unlock()
        await other.value
        for reader in readers { await reader.value }
        XCTAssertEqual(ready, readers.count)
    }

    // MARK: - Recordings

    func testARecordingIsCorrectedByTheDictionaryAsItWasAtItsStart() throws {
        let dictionary = self.dictionary()
        XCTAssertNil(dictionary.correction(), "Without words a recording has nothing to wait for")
        try dictionary.add("Ефремцев")
        let correction = try XCTUnwrap(dictionary.correction())
        try dictionary.add("Ксарелто")
        XCTAssertEqual(
            correction([(["ксорелто"], "ксорелто"), (["Позвони", "Эфремцеву."], "Позвони Эфремцеву.")], "ru"), [nil, ["Позвони", "Ефремцеву."]]
        )
        XCTAssertEqual(try self.corrected("ксорелто", by: dictionary), "Ксарелто")
    }

    func testLiveTextIsCorrectedByTheDictionaryAsItWasAtItsStart() async throws {
        let dictionary = self.dictionary()
        XCTAssertNil(dictionary.liveCorrection(languageCode: "ru"), "Without words live text has nothing to wait for")
        try dictionary.add("Ефремцев")
        let correct = await (try XCTUnwrap(dictionary.liveCorrection(languageCode: "auto"))).value
        try dictionary.add("Ксарелто")
        XCTAssertEqual(correct("Позвони Эфремцеву.", [], false), "Позвони Ефремцеву.")
        XCTAssertEqual(correct("Где ксорелто", [], false), "Где ксорелто")
        // A name alone does not tell the language. The words before it do.
        XCTAssertEqual(correct("Эфремцеву.", [], false), "Эфремцеву.")
        XCTAssertEqual(correct("Эфремцеву.", ["Кому", "позвонить?"], false), "Ефремцеву.")
    }

    func testTheRecordingScreenShowsLiveTextAsTheDictionaryWritesIt() async throws {
        let dictionary = self.dictionary()
        try dictionary.add("GigaAM")
        var session = self.liveSession()
        let speaker = MeetingLiveSpeaker.you
        let first = MeetingLiveUtterance(id: UUID(), speaker: speaker, text: "модель ГИГМ", start: 0, end: 1)
        var heard = MeetingLiveTranscriptSnapshot(revision: 3, utterances: [first])
        heard.partials[speaker] = .init(id: UUID(), text: "и снова GигM.", start: 1, stableUTF16Count: 4)
        let words = MobileLiveWords(for: session, dictionary: dictionary)
        var shown = try await self.written(heard, by: words)
        XCTAssertEqual(shown.utterances.map(\.text), ["модель GigaAM"])
        XCTAssertEqual(shown.partials[speaker]?.text, "и снова GigaAM.")
        XCTAssertEqual(shown.utterances.map(\.id), [first.id])
        XCTAssertEqual(shown.revision, 3)
        // Recognition may still change a turn it has finished.
        heard.utterances[0].text = "модель говорит"
        shown = try await self.written(heard, by: words)
        XCTAssertEqual(shown.utterances.map(\.text), ["модель говорит"])

        // Cleanup has already hidden what is private here.
        session.piiRedactionEnabled = true
        let hidden = await MobileLiveWords(for: session, dictionary: dictionary).written(heard)
        XCTAssertEqual(hidden, heard)
    }

    /// Recognition with word times finishes one word after another, each as a turn of its own.
    func testLiveTextOfSingleWordsIsReadAsOnePhrase() async throws {
        let dictionary = self.dictionary()
        for list in dictionary.lists { try dictionary.setEnabled(list, true) }
        let session = self.liveSession(), finished = try XCTUnwrap(dictionary.correction())
        for (heard, expected) in [
            ("напиши мне в маттер мост сегодня", "напиши мне в Mattermost сегодня"),
            ("завтра Sprint Planning в десять", "завтра Sprint Planning в десять"),
            ("доктор назначил амлодепин и бисапролол", "доктор назначил амлодипин и бисопролол"),
        ] {
            let texts = heard.split(separator: " ").map(String.init), ids = texts.map { _ in UUID() }
            XCTAssertEqual(finished([(texts, heard)], "ru")[0]?.filter { !$0.isEmpty }.joined(separator: " ") ?? heard, expected)
            let words = MobileLiveWords(for: session, dictionary: dictionary)
            // The end of the phrase is a draft first, then its words are finished one by one.
            for count in 1...texts.count {
                var snapshot = MeetingLiveTranscriptSnapshot(revision: UInt64(count))
                snapshot.utterances = (0..<count).map { .init(id: ids[$0], speaker: .you, text: texts[$0], start: Double($0), end: Double($0 + 1)) }
                if count < texts.count {
                    snapshot.partials[.you] = .init(id: UUID(), text: texts[count...].joined(separator: " "), start: Double(count), stableUTF16Count: 1)
                }
                let shown = try await self.written(snapshot, by: words)
                let text = shown.utterances.map(\.text) + [shown.partials[.you]?.text].compactMap { $0 }
                XCTAssertEqual(text.joined(separator: " "), expected, "\(count) finished words")
                XCTAssertFalse(text.contains(""), "A word that joined the one before it leaves no empty row")
                XCTAssertTrue(Set(shown.utterances.map(\.id)).isSubset(of: ids))
            }
        }
    }

    /// Drafts come twice a second. On a slow device those that waited must not pile up behind the newest one.
    func testLiveTextThatIsNoLongerTheNewestIsNotLookedAt() async throws {
        let dictionary = self.dictionary()
        try dictionary.add("GigaAM")
        let words = MobileLiveWords(for: self.liveSession(), dictionary: dictionary)
        let heard = MeetingLiveTranscriptSnapshot(revision: 1, utterances: [.init(id: UUID(), speaker: .you, text: "модель ГИГМ", start: 0, end: 1)])
        let late = Task { () -> MeetingLiveTranscriptSnapshot? in
            while !Task.isCancelled { await Task.yield() }
            return await words.written(heard)
        }
        late.cancel()
        let skipped = await late.value
        XCTAssertNil(skipped)
        let newest = try await self.written(heard, by: words)
        XCTAssertEqual(newest.utterances.map(\.text), ["модель GigaAM"])
    }

    /// The list draws only a text with another number than the one before.
    func testTheWrittenTextFollowsTheHeardOneOnTheRecordingPage() {
        func number(_ revision: UInt64, _ isWritten: Bool) -> UInt64 {
            MobileLiveTranscript.numbered(.init(revision: revision), isWritten: isWritten).revision
        }
        let numbers = [number(1, false), number(1, true), number(2, false), number(2, true)]
        XCTAssertEqual(numbers, Set(numbers).sorted())
    }

    func testANewRecordingPageHasItsWordsAtOnceAndThenTheDictionarysSpelling() async throws {
        let dictionary = self.dictionary()
        try dictionary.add("GigaAM")
        var heard = MeetingLiveTranscriptSnapshot(revision: 1, utterances: [.init(id: UUID(), speaker: .you, text: "модель ГИГМ", start: 0, end: 1)])
        heard.endsRecording = true
        let ended = heard
        var written: MobileStoppedText.Written?
        let stopReading = AccessiblePage.startReading()
        defer { stopReading() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil }
        let session = self.liveSession()
        window.rootViewController = UIHostingController(rootView: AdaptiveAppTheme(accent: .purple) {
            MobileLiveTranscript(session: session, snapshot: ended, pending: .init(),
                                 hasAllWords: { written = $0 }, dictionary: { dictionary })
                // The window of a test counts as one in the background, where the list is not drawn.
                .environment(\.scenePhase, .active)
        })
        window.makeKeyAndVisible()
        // Every text that the page draws, from its first picture on.
        var drawn: [String] = []
        let deadline = ContinuousClock.now + .seconds(10)
        while drawn.last != "GigaAM", ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            if let table = self.captions(in: window) {
                let text = table.numberOfRows(inSection: 0) == 0 ? "" : ["GigaAM", "ГИГМ"].first { AccessiblePage.shows($0, in: table) } ?? "?"
                if drawn.last != text { drawn.append(text) }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(drawn.last, "GigaAM")
        XCTAssertEqual(written?.heard, ended)
        XCTAssertEqual(written?.text.utterances.map(\.text), ["модель GigaAM"], "Told with the words that the page shows")
        XCTAssertFalse(drawn.drop { $0.isEmpty }.contains(""), "The page lost its words: \(drawn)")
    }

    private func captions(in view: UIView) -> UITableView? {
        (view as? UITableView) ?? view.subviews.lazy.compactMap(self.captions(in:)).first
    }

    private func written(_ heard: MeetingLiveTranscriptSnapshot, by words: MobileLiveWords) async throws -> MeetingLiveTranscriptSnapshot {
        let written = await words.written(heard)
        return try XCTUnwrap(written)
    }

    private func liveSession() -> MeetingSession {
        MeetingSession(
            configuration: .init(
                mode: .inRoom, title: "Synthetic", languageCode: "ru", microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic")
            ),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
    }

    /// The owner's limit for one update of live text is 0.2 seconds, on the oldest tablet too and with every list on.
    /// Words that no list knows take the longest, and this build is many times slower than the one people get. A paragraph
    /// is read as a whole and has up to about eighty words before its last sentence ends.
    func testLiveTextIsCorrectedAtOnce() async throws {
        let dictionary = self.dictionary()
        for list in dictionary.lists { try dictionary.setEnabled(list, true) }
        let correct = await (try XCTUnwrap(dictionary.liveCorrection(languageCode: "ru"))).value
        let heard = "Доктор назначил амлодепин и бисапролол утром а вечером глебенкламид после еды ".split(separator: " ")
        var slowest: UInt64 = 0
        for count in 1...100 {
            let draft = (0..<count).map { heard[$0 % heard.count] }.joined(separator: " ")
            // Only the work of this thread counts, not what else the computer does.
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), corrected = correct(draft, [], true)
            slowest = max(slowest, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
            if count == 100 { XCTAssertTrue(corrected.hasPrefix("Доктор назначил амлодипин и бисопролол утром"), corrected) }
        }
        print("Live text of 100 words: \(Double(slowest) / 1e9) s")
        XCTAssertLessThan(Double(slowest) / 1e9, 0.2)
    }

    /// After a launch no file has been read yet. A long recording ends when its dictionary may be another one or gone.
    func testARecordingKeepsTheWordsOfAFileThatIsReplacedOrRemovedMeanwhile() async throws {
        let file = self.root.appendingPathComponent("Проект.txt"), heard = "Эфремцеву ксорелто"
        try Data("Ефремцев".utf8).write(to: file)
        _ = try await self.dictionary().load(file)

        let replacing = self.dictionary(), first = try XCTUnwrap(replacing.correction())
        try Data("Ксарелто".utf8).write(to: file)
        _ = try await replacing.load(file)
        XCTAssertEqual(first([([heard], heard)], "ru"), [["Ефремцеву ксорелто"]])
        XCTAssertEqual(try self.corrected(heard, by: replacing), "Эфремцеву Ксарелто")

        let removing = self.dictionary(), second = try XCTUnwrap(removing.correction())
        try removing.remove(XCTUnwrap(removing.lists.last))
        XCTAssertEqual(second([([heard], heard)], "ru"), [["Эфремцеву Ксарелто"]])
        XCTAssertNil(removing.correction())
    }

    func testTheWordsTellRussianWhenTheModelChoseTheLanguage() {
        for (text, languageCode, isRussian) in [
            ("Назначили амлодипин на месяц", "auto", true), ("We should call him today", "auto", false),
            ("Використовуємо цей засіб щодня", "auto", false), ("", "auto", false), ("Назначили", "en", false), ("Used", "ru", true),
            // Ukrainian shares most of these words with Russian.
            ("Лікар призначив еналаприл та аспірин на ніч", "auto", false), ("Скільки коштує еналаприл в аптеках", "auto", false),
            ("Мені сьогодні лікар виписав новий рецепт на еналаприл, треба зайти в аптеку", "auto", false),
            ("Он живёт на улице Лесі Українки, дом пять, и ждёт врача с утра до вечера", "auto", true),
        ] { XCTAssertEqual(MobileWordDictionary.isRussian(text, languageCode: languageCode), isRussian, "\(languageCode): \(text)") }
    }

    /// The only word of an answer is often the very one that recognition got wrong.
    func testAShortAnswerIsInTheLanguageOfItsRecording() throws {
        let dictionary = self.dictionary()
        try dictionary.add("Омепразол")
        let correction = try XCTUnwrap(dictionary.correction())
        let answer = (rows: ["Омепрозол."], text: "Омепрозол."), question = (rows: ["Что", "принимаете?"], text: "Что принимаете?")
        XCTAssertEqual(correction([question, answer], "auto"), [nil, ["Омепразол."]])
        XCTAssertEqual(correction([answer], "auto"), [nil], "Nothing here tells the language")
        // A talk may begin in another language.
        let greeting = (rows: ["Shall we start?"], text: "Shall we start?")
        XCTAssertEqual(correction(Array(repeating: greeting, count: 60) + [question, answer], "auto").last, ["Омепразол."])
    }

    // MARK: - Ready-made dictionaries and files

    func testMedicineIsReadyAndWaitsToBeTurnedOn() async throws {
        let dictionary = self.dictionary()
        let medicine = try Self.medicine(of: dictionary)
        XCTAssertEqual(dictionary.lists.map(\.id), Self.ours)
        XCTAssertFalse(dictionary.lists.contains(where: \.isLoaded))
        XCTAssertNil(dictionary.correction())
        await dictionary.count()
        XCTAssertGreaterThan(try XCTUnwrap(dictionary.counts["medicine"]), 2000)

        try dictionary.setEnabled(medicine, true)
        XCTAssertEqual(try self.corrected("Назначили амлодепин", by: self.dictionary()), "Назначили амлодипин", "On after the next launch too")
        try dictionary.setEnabled(medicine, false)
        XCTAssertNil(dictionary.correction())
        try dictionary.remove(medicine)
        XCTAssertEqual(dictionary.lists.map(\.id), Self.ours, "Ours can only be turned off")
    }

    func testOurDictionariesWorkTogether() async throws {
        let dictionary = self.dictionary()
        for list in dictionary.lists { try dictionary.setEnabled(list, true) }
        XCTAssertEqual(
            try self.corrected("Кинь в слак, что омепрозол есть на озоне", by: dictionary), "Кинь в Slack, что омепразол есть на Ozon"
        )
        await dictionary.count()
        for list in Self.ours { XCTAssertGreaterThan(try XCTUnwrap(dictionary.counts[list]), 700, list) }
        XCTAssertEqual(Set(dictionary.lists.map(\.title)).count, 3)
        XCTAssertFalse(dictionary.lists.contains { $0.title.contains("dictionary.") }, "Every one of ours has a name")
    }

    /// "mymeet.ai" holds no "AI", and "Webinar.ru" is no "вебинар".
    func testOurNamesDoNotChangeEachOther() async throws {
        let dictionary = self.dictionary()
        var lines: [String] = []
        for list in dictionary.lists {
            try dictionary.setEnabled(list, true)
            lines += await dictionary.words(of: list).map { "Это \($0)." }
        }
        let corrected = try self.corrected(lines.joined(separator: "\n"), by: dictionary).components(separatedBy: "\n")
        XCTAssertEqual(corrected.count, lines.count)
        XCTAssertEqual(zip(lines, corrected).filter { $0 != $1 }.map { "\($0) \($1)" }, [])
    }

    func testTheWordsOfADictionaryAreShownInAlphabeticalOrder() async throws {
        let dictionary = self.dictionary()
        let words = try await dictionary.words(of: Self.medicine(of: dictionary))
        await dictionary.count()
        XCTAssertEqual(words.count, dictionary.counts["medicine"], "The number beside the dictionary is what its page shows")
        let result = await MobileWordListPage.Search(words).find("")
        let letters = try XCTUnwrap(result?.letters)
        // On an English phone "Й" is an "И" with a mark, so their words stand mixed in one list and apart under the letters.
        XCTAssertEqual(letters.map(\.words), letters.map { letter in words.filter(Set(letter.words).contains) })
        XCTAssertEqual(letters.reduce(0) { $0 + $1.words.count }, words.count)
        XCTAssertEqual(letters.first?.id, "А")
        XCTAssertEqual(Set(letters.map(\.id)).count, letters.count, "Every letter once")

        let file = self.root.appendingPathComponent("Команда.txt")
        try Data("Ёлкин\nабрамов\nЕфремцев\nPichi".utf8).write(to: file)
        let (list, _) = try await dictionary.load(file)
        let loaded = await MobileWordListPage.Source(list, in: dictionary).search(in: dictionary).find("")
        let team = try XCTUnwrap(loaded?.letters)
        XCTAssertEqual(team.filter { $0.id != "P" }, [.init(id: "А", words: ["абрамов"]), .init(id: "Е", words: ["Ёлкин", "Ефремцев"])])
        XCTAssertEqual(team.filter { $0.id == "P" }.flatMap(\.words), ["Pichi"])
    }

    func testNamesThatBeginWithADigitOrASignStandTogether() async throws {
        let result = await MobileWordListPage.Search(["1С", "2ГИС", "Ozon", ".NET", "абрамов"]).find("")
        let letters = try XCTUnwrap(result?.letters)
        XCTAssertEqual(letters, [.init(id: "#", words: ["1С", "2ГИС", ".NET"]), .init(id: "O", words: ["Ozon"]), .init(id: "А", words: ["абрамов"])])
        let dictionary = self.dictionary()
        for name in ["companies", "office"] {
            let list = try XCTUnwrap(dictionary.lists.first { $0.id == name })
            let loaded = await MobileWordListPage.Source(list, in: dictionary).search(in: dictionary).find("")
            let shown = try XCTUnwrap(loaded?.letters).map(\.id)
            XCTAssertEqual(shown.first, "#", name)
            XCTAssertTrue(shown.dropFirst().allSatisfy { $0.count == 1 && $0.first?.isLetter == true }, name)
        }
    }

    func testWordsAreFoundByAnyPartOfThem() async throws {
        let dictionary = self.dictionary()
        let search = try await MobileWordListPage.Source(Self.medicine(of: dictionary), in: dictionary).search(in: dictionary)
        let prefix = await search.find(" нольп ")
        XCTAssertEqual(prefix?.letters, [.init(id: "Н", words: ["Нольпаза"])])
        let part = await search.find("ФЛОЗИН")
        XCTAssertTrue(try XCTUnwrap(part).letters.flatMap(\.words).contains("дапаглифлозин"))
        let none = await search.find("ъъъ")
        XCTAssertEqual(none, MobileWordListPage.Matches())
    }

    func testWordSearchKeepsExactGroupsAndSpellingAheadOfSuggestions() async {
        let search = MobileWordListPage.Search(["1С", "Ёлкин", "Ельцов", "D’Artagnan", ".NET", "O'Neil"])
        let all = await search.find(" \n ")
        XCTAssertEqual(all?.letters.map(\.id), ["#", "Е", "D", "O"])
        XCTAssertEqual(all?.letters.first?.words, ["1С", ".NET"])
        XCTAssertEqual(all?.similar, [])

        let exact = await search.find(" еЛ ")
        XCTAssertEqual(exact?.letters, [.init(id: "Е", words: ["Ёлкин", "Ельцов"])])
        XCTAssertEqual(exact?.similar, [])
        let straight = await search.find("d'art")
        XCTAssertEqual(straight?.letters, [.init(id: "D", words: ["D’Artagnan"])])
        let curly = await search.find("O’N")
        XCTAssertEqual(curly?.letters, [.init(id: "O", words: ["O'Neil"])])
        let decomposed = await MobileWordListPage.Search(["Е\u{308}жевика"]).find("еж")
        XCTAssertEqual(decomposed?.letters, [.init(id: "Е", words: ["Е\u{308}жевика"])])
        XCTAssertEqual(decomposed?.similar, [])
        let typo = await MobileWordListPage.Search(["ǰules"]).find("J\u{30C}ulxs")
        XCTAssertEqual(typo?.similar, ["ǰules"])
        let empty = await MobileWordListPage.Search([]).find("пример")
        XCTAssertEqual(empty, MobileWordListPage.Matches())
    }

    func testOnlyAFailedSubstringSearchShowsUpToFiveWordsInIndexOrder() async {
        let words = ["Photogram", "Photogrem", "Photogrim", "Photogrom", "Photogrum", "Photogrym"]
        let search = MobileWordListPage.Search(words)
        let query = "photogrxm"
        let positions = DictionarySpellingIndex(words).suggestions(for: query, limit: 5)
        XCTAssertEqual(positions.count, 5)
        let typo = await search.find("  " + query + "\n")
        XCTAssertEqual(typo?.letters, [])
        XCTAssertEqual(typo?.similar, positions.map { words[$0] })

        let prefix = await search.find("photogra")
        XCTAssertEqual(prefix?.letters, [.init(id: "P", words: ["Photogram"])])
        XCTAssertEqual(prefix?.similar, [])
        let failed = await search.find("ъъъъъъъъъ")
        XCTAssertEqual(failed, MobileWordListPage.Matches())
        let again = await search.find(query)
        XCTAssertEqual(again, typo)
    }

    func testCancelledWordSearchReturnsNoResultAndTheNextQueryStillWorks() async {
        let search = MobileWordListPage.Search(["Sunflower"])
        let task = Task { @MainActor in await search.find("sunflouer") }
        task.cancel()
        let cancelled = await task.value
        XCTAssertNil(cancelled)
        let next = await search.find("sunflouer")
        XCTAssertEqual(next?.similar, ["Sunflower"])
    }

    func testUnavailableListCanBeReadAgainWithoutChangingItsIdentity() async throws {
        let file = self.root.appendingPathComponent("Temporary.csv")
        let dictionary = self.dictionary()
        try Data("Sunflower".utf8).write(to: file)
        let (list, _) = try await dictionary.load(file)
        let stored = self.root.appendingPathComponent("Dictionaries").appendingPathComponent(list.id)
        let reopened = self.dictionary()
        let source = MobileWordListPage.Source(list, in: reopened)
        let held = self.root.appendingPathComponent("held")
        try FileManager.default.moveItem(at: stored, to: held)
        let first = await source.search(in: reopened)
        let unavailable = await first.find("Sun")
        XCTAssertEqual(unavailable, MobileWordListPage.Matches())
        try FileManager.default.moveItem(at: held, to: stored)
        XCTAssertEqual(source, MobileWordListPage.Source(list, in: reopened))
        let next = await source.search(in: reopened)
        XCTAssertFalse(first === next)
        let available = await next.find("Sun")
        XCTAssertEqual(available?.letters.flatMap(\.words), ["Sunflower"])
    }

    func testPageSearchFollowsSameNameFileReplacementWithoutChangingTheDictionary() async throws {
        let dictionary = self.dictionary(), file = self.root.appendingPathComponent("Plants.txt")
        try Data("Sunflower\nDaisy".utf8).write(to: file)
        let (list, _) = try await dictionary.load(file)
        try dictionary.setEnabled(list, false)
        let source = MobileWordListPage.Source(list, in: dictionary)
        let search = await source.search(in: dictionary)
        let typo = await search.find("sunflouer")
        XCTAssertEqual(typo?.similar, ["Sunflower"])
        XCTAssertEqual(source, MobileWordListPage.Source(list, in: dictionary))
        XCTAssertFalse(dictionary.enabled.contains(list.id))
        XCTAssertTrue(dictionary.words.isEmpty)
        XCTAssertNil(dictionary.correction())

        try Data("Moonflower\nDaisy".utf8).write(to: file)
        let replacement = try await dictionary.load(file)
        XCTAssertEqual(list, replacement.list)
        let changed = MobileWordListPage.Source(list, in: dictionary)
        XCTAssertNotEqual(changed, source)
        let reloaded = await changed.search(in: dictionary)
        let current = await reloaded.find("moonflouer")
        XCTAssertEqual(current?.similar, ["Moonflower"])
        let previous = await reloaded.find("sunflouer")
        XCTAssertFalse(try XCTUnwrap(previous).similar.contains("Sunflower"))

        try dictionary.remove(replacement.list)
        let removed = MobileWordListPage.Source(list, in: dictionary)
        XCTAssertNotEqual(removed, changed)
        let missing = await removed.search(in: dictionary).find("moonflouer")
        XCTAssertEqual(missing, MobileWordListPage.Matches())
        XCTAssertTrue(self.dictionary().words.isEmpty)
    }

    func testAFileIsLoadedOnReplacedByItsNextVersionAndRemoved() async throws {
        let dictionary = self.dictionary(), file = self.root.appendingPathComponent("Наш проект.txt")
        try Data("Ефремцев\nPichi Voice".utf8).write(to: file)
        let (list, count) = try await dictionary.load(file)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(list.title, "Наш проект")
        XCTAssertEqual(dictionary.lists.map(\.id), Self.ours + [list.id])
        XCTAssertTrue(dictionary.enabled.contains(list.id))
        XCTAssertEqual(dictionary.counts[list.id], 2)
        XCTAssertEqual(try self.corrected("Эфремцеву", by: self.dictionary()), "Ефремцеву")

        try Data("Ксарелто".utf8).write(to: file)
        let next = try await dictionary.load(file)
        XCTAssertEqual(next.list, list)
        XCTAssertEqual(dictionary.lists.count, Self.ours.count + 1)
        XCTAssertEqual(try self.corrected("Эфремцеву ксорелто", by: dictionary), "Эфремцеву Ксарелто")

        try dictionary.remove(list)
        XCTAssertEqual(dictionary.lists.map(\.id), Self.ours)
        XCTAssertEqual(self.dictionary().lists.map(\.id), Self.ours)
        XCTAssertNil(dictionary.correction())
    }

    func testALoadedFileNeverTakesThePlaceOfOurs() async throws {
        let dictionary = self.dictionary(), file = self.root.appendingPathComponent("medicine.csv")
        try Data("word\nКсарелто".utf8).write(to: file)
        let (list, _) = try await dictionary.load(file)
        XCTAssertEqual(Set(dictionary.lists.map(\.id)), Set(Self.ours + [list.id]))
        XCTAssertEqual(dictionary.enabled, [list.id])
    }

    func testAWrongFileChangesNothing() async throws {
        let dictionary = self.dictionary()
        for (name, data, failure) in [
            ("photo.csv", Data([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]), WordDictionaryFile.Failure.unreadable),
            ("empty.csv", Data("word\n".utf8), .noWords),
            ("huge.csv", Data(repeating: 97, count: WordDictionaryFile.maximumBytes + 1), .tooLarge),
        ] {
            let file = self.root.appendingPathComponent(name)
            try data.write(to: file)
            do {
                _ = try await dictionary.load(file)
                XCTFail("\(name) must be refused")
            } catch { XCTAssertEqual(error as? WordDictionaryFile.Failure, failure, name) }
        }
        XCTAssertEqual(dictionary.lists.map(\.id), Self.ours)
        XCTAssertEqual(self.dictionary().lists.map(\.id), Self.ours)
        XCTAssertNil(dictionary.correction())
    }

    /// Commas are quoted in our own format, which makes a file at the limit too large to be read again.
    func testAFileThatWouldNotBeReadAgainIsRefused() async throws {
        let dictionary = self.dictionary(), file = self.root.appendingPathComponent("Большой.tsv")
        let variants = (0..<3).map { "\($0), " + String(repeating: "а", count: 74) }.joined(separator: "|")
        var text = "word\theard_as\n", index = 0
        while text.utf8.count < WordDictionaryFile.maximumBytes - 1000 {
            text += "слово\(index)\t\(variants)\n"
            index += 1
        }
        try Data(text.utf8).write(to: file)
        do {
            _ = try await dictionary.load(file)
            XCTFail("A dictionary without words")
        } catch { XCTAssertEqual(error as? WordDictionaryFile.Failure, .tooLarge) }
        XCTAssertEqual(dictionary.lists.map(\.id), Self.ours)
    }

    func testAnotherProfileDoesNotWaitForAFileThatIsNotHereYet() async throws {
        let dictionary = self.dictionary(), file = self.root.appendingPathComponent("Далеко.txt")
        try Data("Ефремцев".utf8).write(to: file)
        // Someone else writes the file for as long as it takes, as a slow download does.
        let isBusy = self.expectation(description: "The file is taken"), isDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: nil) { _ in
                isBusy.fulfill()
                isDone.wait()
            }
        }
        await self.fulfillment(of: [isBusy], timeout: 10)
        defer { isDone.signal() }
        let loading = Task { try await dictionary.load(file) }
        try await Task.sleep(nanoseconds: 200_000_000)
        await dictionary.prepareForProfileTransition()
        do {
            _ = try await loading.value
            XCTFail("The file belongs to the profile that was closed")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(dictionary.lists.map(\.id), Self.ours)
    }

    func testTheRefusalSaysWhatToChange() {
        for (error, reason) in [
            (WordDictionaryFile.Failure.tooLarge, "tooLarge"), (.tooManyWords, "tooLarge"), (.unreadable, "unreadable"), (.noWords, "unreadable"),
        ] { XCTAssertEqual(MobileWordDictionarySettings.reason(error), "dictionary.load.\(reason)") }
        XCTAssertEqual(MobileWordDictionarySettings.reason(CocoaError(.fileReadNoPermission)), "dictionary.load.unreadable")
    }

    // MARK: - Learning

    func testACorrectionTeachesAWordAndUndoForgetsIt() async throws {
        let dictionary = self.dictionary()
        let lesson = await self.learn("пичи", "Pichi", in: dictionary)
        XCTAssertEqual(lesson?.words, ["Pichi"])
        XCTAssertEqual(try self.corrected("Открой пичи", by: self.dictionary()), "Открой Pichi")
        try dictionary.undo(XCTUnwrap(lesson))
        XCTAssertTrue(self.dictionary().words.isEmpty)
    }

    func testUndoKeepsWhatThePersonDidSince() async throws {
        let dictionary = self.dictionary()
        let lesson = await self.learn("пичи", "Pichi", in: dictionary)
        try dictionary.add("Ефремцев")
        try dictionary.undo(XCTUnwrap(lesson))
        XCTAssertEqual(self.dictionary().words.map(\.replacement), ["Ефремцев"])

        let next = await self.learn("пичи", "Pichi", in: dictionary)
        try dictionary.change(dictionary.words[0].id, to: "Pichi Voice")
        try dictionary.undo(XCTUnwrap(next))
        XCTAssertEqual(dictionary.words.map(\.replacement), ["Pichi Voice", "Ефремцев"], "A word the person has changed is theirs")
    }

    func testUndoGivesAWordBackTheFormItHad() async throws {
        self.settings.customDictionaryEntries = [.init(triggers: ["пичи"], replacement: "Pichi")]
        let dictionary = self.dictionary(), before = dictionary.words
        let lesson = await self.learn("пиччи", "Pichi", in: dictionary)
        XCTAssertEqual(dictionary.words.map(\.triggers), [["пичи", "пиччи"]])
        try dictionary.add("Ефремцев")
        try dictionary.undo(XCTUnwrap(lesson))
        XCTAssertEqual(dictionary.words.map(\.replacement), ["Ефремцев", "Pichi"])
        XCTAssertEqual(dictionary.words.last, before.first)
    }

    func testAnOrdinaryWordIsNotRewrittenInOtherRecordings() async throws {
        let dictionary = MobileWordDictionary(folder: self.root, settings: self.settings, checkSpelling: { _, _ in false })
        _ = await self.learn("печи", "Pichi", in: dictionary)
        XCTAssertEqual(dictionary.words.map(\.replacement), ["Pichi"])
        XCTAssertEqual(try self.corrected("Сижу у печи", by: dictionary), "Сижу у печи")
    }

    /// The spelling checker of iOS accepts any word with a capital inside, so "GigaAM" was once taken for an ordinary word and
    /// nothing was saved. The mishearings are those of GigaAM v3 in synthetic speech.
    func testANameWithACapitalInsideIsLearnedWithTheRealSpellingChecker() async throws {
        for heard in Self.spellings {
            self.settings.customDictionaryEntries = []
            let dictionary = self.dictionary(), learned = await self.learn(heard, "GigaAM", in: dictionary)
            // The installed English dictionaries can accept either short Latin spelling. Check the result
            // of this correction against the saved data without asking the system a second time.
            let savedNameOnly = ["GIGM", "GGM"].contains(heard) && learned?.outcome == .savedWithout(heard: heard)
            try self.checkSavedName(heard, in: dictionary, lesson: learned, keepSpelling: !savedNameOnly)
        }
    }

    private static let spellings = ["ГИГМ", "GIGM", "GигM", "ГигM", "GGM", "ГГМ", "ГигаM"]

    func testOnlyUnknownSpellingsBecomeExplicitRulesForACoinedName() async throws {
        for ordinary in [false, true] {
            for heard in Self.spellings {
                self.settings.customDictionaryEntries = []
                var checked = false
                let dictionary = MobileWordDictionary(folder: self.root.appendingPathComponent("Dictionaries"), settings: self.settings) { word, language in
                    if word == heard.lowercased(), language == "ru" { checked = true }
                    return ordinary || word == heard
                }
                let learned = await self.learn(heard, "GigaAM", in: dictionary)
                let latin = ["GIGM", "GGM"].contains(heard)
                if latin { XCTAssertTrue(checked, heard) }
                try self.checkSavedName(heard, in: dictionary, lesson: learned, keepSpelling: !ordinary || !latin)
            }
        }
    }

    private func checkSavedName(
        _ heard: String, in dictionary: MobileWordDictionary, lesson: MobileWordDictionary.Lesson?, keepSpelling: Bool
    ) throws {
        let lesson = try XCTUnwrap(lesson, heard)
        XCTAssertEqual(lesson.words, ["GigaAM"], heard)
        XCTAssertEqual(lesson.outcome, keepSpelling ? .saved : .savedWithout(heard: heard), heard)
        let reopened = self.dictionary()
        XCTAssertEqual(reopened.words, dictionary.words, heard)
        XCTAssertEqual(reopened.words.map(\.triggers), [keepSpelling ? [heard] : []], heard)
        XCTAssertEqual(try self.corrected("Сегодня \(heard) пишет текст", by: reopened), "Сегодня GigaAM пишет текст", heard)
        let speech = "В МГУ и ГМК считают гигабайты, а Гагик купил гамак"
        XCTAssertEqual(try self.corrected(speech, by: reopened), speech, heard)
        dictionary.undo(lesson)
        XCTAssertTrue(self.dictionary().words.isEmpty, heard)
    }

    func testANameAddedByHandIsWrittenRightInTheTextAndWhileItIsBeingSaid() async throws {
        let dictionary = self.dictionary()
        try dictionary.add("GigaAM")
        let live = await (try XCTUnwrap(dictionary.liveCorrection(languageCode: "ru"))).value
        for heard in Self.spellings {
            XCTAssertEqual(try self.corrected("Сегодня \(heard) пишет текст", by: dictionary), "Сегодня GigaAM пишет текст")
            XCTAssertEqual(live("Сегодня \(heard) пишет", [], false), "Сегодня GigaAM пишет")
        }
        let speech = "В МГУ и ГМК считают гигабайты, а Гагик купил гамак"
        XCTAssertEqual(try self.corrected(speech, by: dictionary), speech)
    }

    /// The checker accepts the first spelling as an ordinary word, then reports it unknown.
    /// Neither changing the second place nor undoing it should forget the first.
    func testRepeatedCorrectionSurvivesAChangeOfSpellingCheckerAnswer() async throws {
        var ordinary = true
        let dictionary = MobileWordDictionary(folder: self.root, settings: self.settings, checkSpelling: { _, _ in ordinary })
        let session = UUID(), row = UUID()
        func correct(_ shown: String, at offset: Int, to written: String) async throws -> MobileWordDictionary.Step {
            let lesson = await dictionary.learn(
                .init(heard: "печи", shown: shown, written: written), in: .init(recording: session, row: row, offset: offset), languageCode: "ru", isRussian: true
            )
            let step = MobileWordDictionary.Step(correction: UUID(), lesson: try XCTUnwrap(lesson), rows: [row])
            dictionary.remember(step, of: session)
            return step
        }
        let first = try await correct("печи", at: 7, to: "Pichi")
        XCTAssertTrue(dictionary.words.isEmpty)
        ordinary = false
        let second = try await correct("печи", at: 21, to: "Pichi")
        let entry = try XCTUnwrap(dictionary.words.first)
        XCTAssertTrue(entry.triggers.isEmpty)
        let revised = try await correct("Pichi", at: 21, to: "печку")
        XCTAssertEqual(self.dictionary().words, [entry])
        try dictionary.undo(revised, of: session)
        try dictionary.undo(second, of: session)
        XCTAssertEqual(self.dictionary().words, [entry])
        try dictionary.undo(first, of: session)
        XCTAssertTrue(self.dictionary().words.isEmpty)
    }

    func testUndoInEitherRecordingKeepsOnlyTheRulesStillConfirmed() async throws {
        for manual in [false, true] {
            for second in ["Пичи", "Пиччи"] {
                for reverse in [false, true] {
                    let dictionary = self.dictionary(), row = UUID()
                    if manual { try dictionary.add("Pichi") }
                    let initial = dictionary.words
                    let records = [(UUID(), "Пичи"), (UUID(), second)]
                    var steps: [MobileWordDictionary.Step] = []
                    for (session, heard) in records {
                        let lesson = await dictionary.learn(
                            .init(heard: heard, shown: heard, written: "Pichi"), in: .init(recording: session, row: row, offset: 0), languageCode: "ru", isRussian: true
                        )
                        let step = MobileWordDictionary.Step(correction: UUID(), lesson: try XCTUnwrap(lesson), rows: [row])
                        dictionary.remember(step, of: session)
                        steps.append(step)
                    }
                    let first = reverse ? 1 : 0, last = 1 - first
                    try dictionary.undo(steps[first], of: records[first].0)
                    XCTAssertEqual(self.dictionary().words.map(\.triggers), [[records[last].1]])
                    try dictionary.undo(steps[last], of: records[last].0)
                    XCTAssertEqual(self.dictionary().words, initial)
                    if let word = initial.first { try dictionary.remove(word.id) }
                }
            }
        }
    }

    func testUndoOfAPhraseRetainsOnlyTheIndependentlyConfirmedParts() async throws {
        let phrase = ("рамашка и лютек", "«Ромашка» и «Лютик».")
        let surname = ("Иван Ефремов, директор", "Иван Эфремов, директор")
        let cases = [
            (phrase, ("рамашка", "Ромашка"), "Ромашка", "рамашка"),
            (phrase, ("лютек", "Лютик"), "Лютик", "лютек"),
            (surname, ("Ефремов", "Эфремов"), "Эфремов", "Ефремов"),
            (surname, ("Ефремову", "Эфремову"), "Эфремов", "Ефремов"),
            (surname, ("ефремов", "эфремов"), "Эфремов", "ефремов"),
            (("Пичи и Пиччи", "Pichi и Pichi"), ("Пиччи", "Pichi"), "Pichi", "Пиччи"),
        ]
        for (whole, single, spelling, trigger) in cases {
            for first in [0, 1] {
                let dictionary = MobileWordDictionary(folder: self.root, settings: self.settings, checkSpelling: { _, _ in false })
                let recordings = [UUID(), UUID()]
                var steps: [MobileWordDictionary.Step] = []
                var initial: [MobileWordDictionary.Entry] = []
                for (id, edit) in zip(recordings, [whole, single]) {
                    let lesson = await dictionary.learn(
                        .init(heard: edit.0, shown: edit.0, written: edit.1), in: .init(recording: id, row: UUID(), offset: 0), languageCode: "ru", isRussian: true
                    )
                    if steps.isEmpty { initial = dictionary.words }
                    let step = MobileWordDictionary.Step(correction: UUID(), lesson: try XCTUnwrap(lesson))
                    dictionary.remember(step, of: id)
                    steps.append(step)
                }
                XCTAssertFalse(initial.isEmpty)
                try dictionary.undo(steps[first], of: recordings[first])
                let restored = self.dictionary().words
                if first == 0 {
                    XCTAssertEqual(restored.map(\.replacement), [spelling])
                    XCTAssertEqual(restored.map(\.triggers), [[trigger]])
                } else {
                    XCTAssertEqual(restored, initial)
                }
                try dictionary.undo(steps[1 - first], of: recordings[1 - first])
                XCTAssertTrue(self.dictionary().words.isEmpty)
            }
        }
    }

    func testPhraseReconfirmsEarlierRuleAndAddsAnotherForTheSameManualWord() async throws {
        let dictionary = MobileWordDictionary(folder: self.root, settings: self.settings, checkSpelling: { _, _ in false })
        try dictionary.add("Pichi")
        let baseline = dictionary.words
        let first = UUID(), second = UUID()
        func apply(_ heard: String, _ written: String, to id: UUID) async throws -> MobileWordDictionary.Step {
            let lesson = await dictionary.learn(
                .init(heard: heard, shown: heard, written: written), in: .init(recording: id, row: UUID(), offset: 0), languageCode: "ru", isRussian: true
            )
            let step = MobileWordDictionary.Step(correction: UUID(), lesson: try XCTUnwrap(lesson))
            dictionary.remember(step, of: id)
            return step
        }
        let word = try await apply("Пичи", "Pichi", to: first)
        let phrase = try await apply("Пичи и Пиччи", "Pichi и Pichi", to: second)
        XCTAssertEqual(self.dictionary().words.map(\.triggers), [["Пичи", "Пиччи"]])
        try dictionary.undo(word, of: first)
        XCTAssertEqual(self.dictionary().words.map(\.triggers), [["Пичи", "Пиччи"]])
        try dictionary.undo(phrase, of: second)
        XCTAssertEqual(self.dictionary().words, baseline)
    }

    func testOverlappingSavesKeepOnlyAConfirmedRuleAfterFailureOrUndo() async throws {
        enum Order: CaseIterable { case firstFails, bothFail, secondThenFailure, secondThenUndo }
        for manual in [true, false] {
            for order in Order.allCases {
                let dictionary = self.dictionary(), sessions = [UUID(), UUID()]
                if manual { try dictionary.add("Pichi") }
                let initial = dictionary.words
                var steps: [MobileWordDictionary.Step] = []
                for session in sessions {
                    let place = MobileWordDictionary.Place(recording: session, row: UUID(), offset: 0)
                    let lesson = await dictionary.learn(.init(heard: "Пичи", shown: "Пичи", written: "Pichi"), in: place, languageCode: "ru", isRussian: true)
                    steps.append(.init(correction: UUID(), lesson: try XCTUnwrap(lesson)))
                }
                if order == .secondThenFailure || order == .secondThenUndo { dictionary.remember(steps[1], of: sessions[1]) }
                if order == .secondThenUndo {
                    dictionary.remember(steps[0], of: sessions[0])
                    try dictionary.undo(steps[0], of: sessions[0])
                } else {
                    dictionary.undo(try XCTUnwrap(steps[0].lesson))
                }
                if order == .bothFail {
                    dictionary.undo(try XCTUnwrap(steps[1].lesson))
                } else {
                    if order == .firstFails { dictionary.remember(steps[1], of: sessions[1]) }
                    XCTAssertEqual(self.dictionary().words.map(\.triggers), [["Пичи"]])
                    try dictionary.undo(steps[1], of: sessions[1])
                }
                XCTAssertEqual(self.dictionary().words, initial)
                if let word = initial.first { try dictionary.remove(word.id) }
            }
        }
    }

    func testAConfirmationOutsideTheUndoLimitStillCounts() async throws {
        for first in [0, 1] {
            let dictionary = self.dictionary(), sessions = [UUID(), UUID()]
            var steps: [MobileWordDictionary.Step] = []
            for session in sessions {
                let lesson = await dictionary.learn(
                    .init(heard: "Пичи", shown: "Пичи", written: "Pichi"), in: .init(recording: session, row: UUID(), offset: 0), languageCode: "ru", isRussian: true
                )
                let step = MobileWordDictionary.Step(correction: UUID(), lesson: try XCTUnwrap(lesson))
                dictionary.remember(step, of: session)
                steps.append(step)
            }
            for _ in 0..<MeetingSessionCoordinator.correctionUndoStackCap {
                dictionary.remember(.init(correction: UUID()), of: sessions[first])
            }
            try dictionary.undo(steps[1 - first], of: sessions[1 - first])
            XCTAssertEqual(self.dictionary().words.map(\.triggers), [["Пичи"]])
            try dictionary.remove(XCTUnwrap(dictionary.words.first).id)
        }
    }

    func testOffersADictionaryThatIsOffAndKnowsTheWord() async throws {
        let dictionary = self.dictionary()
        let offered = await dictionary.listToOffer(for: "ксарелто")
        XCTAssertEqual(offered?.id, "medicine")
        let unknown = await dictionary.listToOffer(for: "Ефремцев")
        XCTAssertNil(unknown)
        try dictionary.setEnabled(XCTUnwrap(offered), true)
        let again = await dictionary.listToOffer(for: "ксарелто")
        XCTAssertNil(again)
    }

    // MARK: - Helpers

    private func learn(_ heard: String, _ written: String, in dictionary: MobileWordDictionary) async -> MobileWordDictionary.Lesson? {
        await dictionary.learn(.init(heard: heard, shown: heard, written: written), in: nil, languageCode: "ru", isRussian: true)
    }

    private func corrected(_ text: String, by dictionary: MobileWordDictionary) throws -> String {
        try XCTUnwrap(dictionary.correction())([([text], text)], "ru")[0]?.joined() ?? text
    }

    private func assert(_ failure: MobileWordDictionary.Failure, line: UInt = #line, _ work: () throws -> Void) {
        XCTAssertThrowsError(try work(), line: line) { XCTAssertEqual($0 as? MobileWordDictionary.Failure, failure, line: line) }
    }
}
