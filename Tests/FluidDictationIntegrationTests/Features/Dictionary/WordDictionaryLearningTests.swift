@testable import FluidVoice_Debug
import XCTest

final class WordDictionaryLearningTests: XCTestCase {
    private typealias Entry = SettingsStore.CustomDictionaryEntry

    private let list: [WordDictionaryFile.Word] = [.init(text: "дапаглифлозин"), .init(text: "омепразол"), .init(text: "Ксарелто")]

    /// Own words written as "word" or "word < mishearing, mishearing".
    private func entries(_ lines: [String]) -> [Entry] {
        lines.map { line in
            let parts = line.components(separatedBy: " < ")
            return Entry(triggers: parts.count > 1 ? parts[1].components(separatedBy: ", ") : [], replacement: parts[0])
        }
    }

    private func lines(_ entries: [Entry]) -> [String] {
        entries.map { $0.triggers.isEmpty ? $0.replacement : $0.replacement + " < " + $0.triggers.joined(separator: ", ") }
    }

    private func dictionary(_ entries: [Entry]) -> WordDictionaryCorrector {
        WordDictionaryCorrector(words: [], before: WordDictionaryCorrector(words: self.list)).replacingOwn(entries)
    }

    /// Names are not ordinary words. Latin words count as unknown here, as a spelling checker without them would say.
    private static func isOrdinary(_ word: String) -> Bool {
        word.allSatisfy(\.isNumber) || WordDictionaryCorrector.kind(word) == .word
    }

    @discardableResult
    private func learn(
        _ heard: String,
        _ written: String,
        shown: String? = nil,
        startsSentence: Bool = false,
        own: [String] = [],
        _ expected: [String],
        words: [String]? = nil,
        line: UInt = #line
    ) -> [Entry] {
        let entries = self.entries(own)
        let result = WordDictionaryLearning.learn(
            .init(heard: heard, shown: shown ?? heard, written: written, startsSentence: startsSentence),
            into: entries, from: self.dictionary(entries), isOrdinary: Self.isOrdinary
        )
        XCTAssertEqual(self.lines(result.entries), expected, line: line)
        if let words { XCTAssertEqual(result.words, words, line: line) }
        return result.entries
    }

    func testAMishearingIsRememberedWithTheRightWord() {
        self.learn("Ефремов", "Эфремов", ["Эфремов < Ефремов"], words: ["Эфремов"])
        self.learn("пичи", "Pichi", ["Pichi < пичи"])
        self.learn("ноут джс", "Node.js", ["Node.js < ноут джс"])
        self.learn("ома премазол", "омепразол", ["омепразол < ома премазол"])
    }

    func testTheRememberedWordIsCorrectedInItsOtherForms() {
        let own = self.learn("Ефремову", "Эфремову", ["Эфремову < Ефремову"])
        XCTAssertEqual(self.dictionary(own).corrected("Звонили Ефремову и Ефремов ответил."), "Звонили Эфремову и Эфремов ответил.")
    }

    func testAWrittenFormTeachesTheListedWord() {
        let listed = self.learn("дапоглифлазина", "дапаглифлозина", ["дапаглифлозин < дапоглифлазин"], words: ["дапаглифлозин"])
        XCTAssertEqual(self.dictionary(listed).corrected("Нет дапоглифлазина, пьёт дапоглифлазин."), "Нет дапаглифлозина, пьёт дапаглифлозин.")
        let own = self.learn("Ефремовым", "Эфремовым", own: ["Эфремов"], ["Эфремов < Ефремов"])
        XCTAssertEqual(self.dictionary(own).corrected("Встреча с Ефремовым, звонил Ефремову."), "Встреча с Эфремовым, звонил Эфремову.")
        self.learn("эфремову", "Эфремову", own: ["эфремов"], ["Эфремов < эфремов"])
        // Said in another case, so the two only look like a pair.
        self.learn("Ефремовоми", "Эфремовами", own: ["Эфремов"], ["Эфремов"], words: [])
    }

    func testASurnameIsNoFormOfAFirstName() {
        let own = self.learn("Раманов", "Романов", own: ["Роман"], ["Романов < Раманов", "Роман"])
        XCTAssertEqual(self.dictionary(own).corrected("Пришёл Раманов, нет Раманова."), "Пришёл Романов, нет Романова.")
        self.learn("Романо", "Романов", own: ["Роман"], ["Романов < Романо", "Роман"])
    }

    /// What GigaAM v3 wrote for "GigaAM" in synthetic Russian speech (macOS voice Milena, 2026-12-30): capitals and letters of
    /// both alphabets, another way almost every time.
    static let heardForGigaAM = ["ГИГМ", "GIGM", "GигM", "ГигM", "ГигМ", "ГГМ", "GGM", "GГМ", "ГIГМ", "ГигаM", "GigM"]

    func testANameWithACapitalInsideIsLearnedFromWhateverWasWrittenForIt() {
        for heard in Self.heardForGigaAM {
            // The iPhone's spelling checker calls every word with a capital inside or with letters of two alphabets an ordinary one.
            for isOrdinary in [Self.isOrdinary, { $0.dropFirst().contains(where: \.isUppercase) || WordSounds.respelled($0.lowercased()) != nil }] {
                for own in [[], ["GigaAM"]] {
                    let entries = self.entries(own)
                    let result = WordDictionaryLearning.learn(
                        .init(heard: heard, shown: heard, written: "GigaAM"), into: entries, from: self.dictionary(entries), isOrdinary: isOrdinary
                    )
                    XCTAssertEqual(self.lines(result.entries), ["GigaAM < \(heard)"])
                    XCTAssertEqual(result.words, ["GigaAM"])
                }
            }
        }
    }

    func testSeveralMishearingsOfANameBelongToOneWord() {
        let first = self.learn("ГИГМ", "GigaAM", ["GigaAM < ГИГМ"]), second = self.learn("Гигами", "GigaAM", own: self.lines(first), ["GigaAM < ГИГМ, Гигами"])
        XCTAssertEqual(self.dictionary(second).corrected("Модель ГИГМ и модель Гигами."), "Модель GigaAM и модель GigaAM.")
    }

    /// The word itself is worth keeping, but what was heard for it may be right elsewhere.
    func testAnotherAbbreviationIsNoMishearingOfAName() {
        for heard in ["МГУ", "ГМ", "ГАИ", "GPT", "TABLE", "га"] { self.learn(heard, "GigaAM", ["GigaAM"], words: ["GigaAM"]) }
        self.learn("GGM", "GGML", ["GGML"])
        self.learn("ДЕТСКИЙ", "DeTSKy", ["DeTSKy"])
    }

    func testANameIsReplacedOnlyByOneThatSoundsTheSame() {
        self.learn("Данил", "Даниил", ["Даниил < Данил"])
        self.learn("Филиппов", "Филипов", ["Филипов < Филиппов"])
        self.learn("Клод", "Claude", ["Claude < Клод"])
        for (heard, written) in [
            ("Елена", "Алёна"), ("Алина", "Алёна"), ("Анна", "Инна"), ("Евгений", "Евгения"), ("Захаров", "Сахаров"), ("Кристина", "Христина"),
            ("Анна", "Pichi"),
        ] {
            let own = self.learn(heard, written, [written], words: [written])
            XCTAssertEqual(self.dictionary(own).corrected("Звонила \(heard) Петрова."), "Звонила \(heard) Петрова.")
        }
    }

    func testAnOwnWordStaysNextToASimilarOne() {
        self.learn("Хасанов", "Гасанов", own: ["Хасанов", "Гасанов"], ["Хасанов", "Гасанов"], words: [])
        self.learn("Анна", "Инна", own: ["Анна"], ["Инна", "Анна"])
    }

    func testAnOrdinaryWordIsNeverReplacedEverywhere() {
        self.learn("печи", "Pichi", ["Pichi"], words: ["Pichi"])
        self.learn("кот", "код", [], words: [])
        self.learn("двадцать", "20", [])
        // The list knows the word already.
        self.learn("печи", "омепразол", [])
    }

    func testAKnownWordIsNoMishearing() {
        self.learn("омепразол", "эзомепразол", ["эзомепразол"])
        self.learn("Эфремов", "Ефименков", own: ["Эфремов"], ["Ефименков", "Эфремов"])
    }

    func testAbbreviationsAndOtherWordingsAreNotReplacedEverywhere() {
        self.learn("ЕКГ", "ЭКГ", ["ЭКГ"])
        self.learn("Бурмалдов", "Pichi", ["Pichi < Бурмалдов"])
        self.learn("Бурмалдов", "Эфремов", ["Эфремов"])
    }

    func testAWordOfAnotherCaseIsNoPairToRemember() {
        self.learn("Эфренцев", "Ефремцева", ["Ефремцева"], words: ["Ефремцева"])
        self.learn("Дапоглифлазин", "дапаглифлозина", own: ["Pichi"], ["Pichi"], words: [])
        self.learn("Кардиоплекс", "Кардиоплекса", ["Кардиоплекса"])
        self.learn("Раманов", "Романов", ["Романов < Раманов"])
        self.learn("Ефремава", "Эфремова", ["Эфремова < Ефремава"])
    }

    func testPunctuationIsNoPartOfAWord() {
        self.learn("Иван Ефремов, директор", "Иван Эфремов, директор", ["Эфремов < Ефремов"], words: ["Эфремов"])
        self.learn("Ефремов.", "«Эфремов».", ["Эфремов < Ефремов"])
        self.learn("да, конечно", "да конечно", [], words: [])
        self.learn("дотнет", ".NET", [".NET < дотнет"])
        self.learn("кокэнролл", "Rock 'n' Roll", ["Rock 'n' Roll < кокэнролл"])
        let own = self.learn("Ефремов", "Ефремов", shown: "«Эфремов»", own: ["Эфремов < Ефремов"], ["Ефремов", "Эфремов"], words: [])
        XCTAssertEqual(self.dictionary(own).corrected("Ефремов"), "Ефремов")
        // A word is put back even when a comma is typed after it or was heard there.
        self.learn("Ефремов", "Ефремов,", shown: "Эфремов", own: ["Эфремов < Ефремов"], ["Ефремов", "Эфремов"], words: [])
        self.learn("Ефремов,", "Ефремов", shown: "Эфремов", own: ["Эфремов < Ефремов"], ["Ефремов", "Эфремов"], words: [])
        self.learn("Ефремов", "Ефремов,", shown: "Ефремов вчера", own: ["Эфремов < Ефремов"], ["Ефремов", "Эфремов"], words: [])
        // What was opened inside is closed.
        self.learn("ооорамашка", "ООО «Ромашка»,", ["ООО «Ромашка» < ооорамашка"])
        self.learn("ооорамашка", "ООО \"Ромашка\".", ["ООО \"Ромашка\" < ооорамашка"])
        self.learn("о о о рамашка", "ООО «Ромашка»,", ["Ромашка < рамашка", "ООО"])
        self.learn("ай би эм раша", "(IBM (Russia))", ["IBM (Russia) < ай би эм раша"])
        self.learn("рамашка и лютек", "«Ромашка» и «Лютик».", ["Лютик < лютек", "Ромашка < рамашка"])
        self.learn("рамашка ооо", "«Ромашка-ООО»,", ["Ромашка-ООО < рамашка ооо"])
        self.learn("рамашка трейт", "\"Ромашка\" (трейд) плюс", ["трейд < трейт", "Ромашка < рамашка"])
    }

    /// Whoever adds a dose or a company form to a word teaches only the word.
    func testWordsTypedBesideTheRightOneAreNotLearned() {
        let own = self.learn("ксорелто", "Ксарелто 20 мг", ["Ксарелто < ксорелто"], words: ["Ксарелто"])
        XCTAssertEqual(self.dictionary(own).corrected("Пьёт ксорелто 15 мг."), "Пьёт Ксарелто 15 мг.")
        self.learn("рамашка", "ООО «Ромашка»", ["Ромашка < рамашка"])
        self.learn("Иван Ефремов", "Иван Олегович Эфремов", ["Эфремов < Ефремов"])
        self.learn("Ефремцев", "Олег Ефремцев", [], words: [])
        // Written as two words, it is still one word that was heard, and another alphabet cannot be compared.
        self.learn("аквамарис", "Аква Марис", ["Аква Марис < аквамарис"])
        self.learn("чатжпт", "Chat GPT", ["Chat GPT < чатжпт"])
        self.learn("бурмалдов", "компания Эфремов", ["компания Эфремов"])
    }

    /// Words of another alphabet are compared by sound. What stands beside the name is of this place only.
    func testWordsTypedBesideANameInAnotherAlphabetAreNotLearned() {
        let own = self.learn("пичи", "ООО Pichi", ["Pichi < пичи"], words: ["Pichi"])
        XCTAssertEqual(self.dictionary(own).corrected("Открой пичи."), "Открой Pichi.")
        self.learn("пичи", "Pichi Voice", ["Pichi < пичи"])
        self.learn("клод", "Claude Code", ["Claude < клод"])
        self.learn("макбук", "MacBook Pro 14", ["MacBook < макбук"])
        self.learn("опен эй ай", "компания OpenAI", ["OpenAI < опен эй ай"])
        self.learn("чат джипити", "сервис ChatGPT и", ["ChatGPT < чат джипити"])
        self.learn("айфон пятнадцать", "iPhone 15 Pro", ["iPhone 15 < айфон пятнадцать"])
        self.learn("Pichy", "программа Пичи", ["Пичи < Pichy"])
    }

    /// Learned by halves, it would become "пул request" elsewhere.
    func testATermWithAnOrdinaryWordIsLearnedAsAWhole() {
        let own = self.learn("открой пул реквест", "открой pull request", ["pull request < пул реквест"], words: ["pull request"])
        XCTAssertEqual(self.dictionary(own).corrected("Новый пул реквест, а реквест старый"), "Новый pull request, а реквест старый")
        self.learn("клод код", "Claude Code", ["Claude Code < клод код"])
        self.learn("майкрософт тимс", "Microsoft Teams", ["Teams < тимс", "Microsoft < майкрософт"])
        // Two names that stand side by side are no term.
        self.learn("мак, виндовс", "Mac, Windows", ["Windows < виндовс", "Mac"])
        self.learn("айфон про, айпад", "iPhone Pro, iPad", ["iPad < айпад", "iPhone Pro < айфон про"])
    }

    /// Whatever else is typed, erased or moved in the same selection, each word is learned with what was heard for it.
    func testEveryHeardWordIsMatchedWithTheOneWrittenForIt() {
        self.learn("при габалин", "принимает прегабалин", ["прегабалин < при габалин"])
        self.learn("при габалин ома премазол", "прегабалин, омепразол", ["омепразол < ома премазол", "прегабалин < при габалин"])
        self.learn("ома премазол двадцать миллиграмм", "омепразол 20 мг", ["омепразол < ома премазол"])
        self.learn("аквамарис спрей", "спрей Аква Марис", ["Аква Марис < аквамарис"])
        self.learn("рамашка и лютек", "Ромашка, Лютик", ["Лютик < лютек", "Ромашка < рамашка"])
        self.learn("иван питров", "Иван Петрович Петров", ["Петров < питров", "Иван < иван"])
        self.learn("опен эй ай и клод", "OpenAI и Claude", ["Claude < клод", "OpenAI < опен эй ай"])
        self.learn("пичи войс", "Pichi Voice 2", ["Voice < войс", "Pichi < пичи"])
        self.learn("утром эль карнитин", "утром L-карнитин", ["L-карнитин < эль карнитин"])
        self.learn("бэ 12", "B12", ["B12 < бэ 12"])
    }

    func testUnitsAndShorteningsStayOutOfTheList() {
        self.learn("миллиграмм", "мг", [], words: [])
        self.learn("т д", "т.д.", [], words: [])
        self.learn("карнитин эль", "карнитин L", [], words: [])
        for (heard, unit) in [("микрограммов", "мкг"), ("километров в час", "км/ч"), ("доктор", "д-р"), ("тысяч", "тыс"), ("миллиардов", "млрд")] {
            self.learn(heard, unit, [], words: [])
        }
        // Short as well, but no part of what was heard.
        self.learn("печи", "npm", ["npm"])
        self.learn("искусственный интеллект", "ИИ", ["ИИ"])
        self.learn("си шарп", "C#", ["C#"])
    }

    /// The right word may have more or fewer words than recognition wrote.
    func testAWordWrittenInAnotherNumberOfWordsIsLearnedAsAWhole() {
        self.learn("ома премазол", "омепразол 20 мг", ["омепразол < ома премазол"])
        self.learn("ома премазол утром", "омепразол 20 утром", ["омепразол < ома премазол"])
        self.learn("при габалин", "прегабалин 75 мг", ["прегабалин < при габалин"])
        self.learn("при габалин 75", "прегабалин 75 мг", ["прегабалин < при габалин"])
        self.learn("аквамарис", "Аква Марис 100 мл", ["Аква Марис < аквамарис"])
        self.learn("аквамарис", "спрей Аква Марис", ["Аква Марис < аквамарис"])
        self.learn("новопасит", "Ново Пассит 200 мл", ["Ново Пассит < новопасит"])
        self.learn("зомепрозол", "таблетки Эзомепразол", ["Эзомепразол < зомепрозол"])
        self.learn("омепрозол двадцать", "омепразол 20 мг", ["омепразол < омепрозол"])
        self.learn("амлодепин пять", "амлодипин 5 мг", ["амлодипин < амлодепин"])
        self.learn("эфрем цев", "Ефремцев О.", ["Ефремцев < эфрем цев"])
        self.learn("клиника эфремцева", "Ефремцева клиника", ["Ефремцева < эфремцева"])
        self.learn("ксорелто", "Xarelto 20 mg", ["Xarelto < ксорелто"])
        self.learn("айфон", "iPhone 15 Pro", ["iPhone < айфон"])
    }

    func testAPagePastedInPlaceOfAWordTeachesNothingAndTakesNoTime() {
        let page = (0..<3000).map { "слово\($0)" }
        let time = ContinuousClock().measure {
            self.learn("ксорелто", page.joined(separator: " "), [], words: [])
            self.learn("эфрем цев", page.joined(), [], words: [])
            self.learn(page.joined(separator: " "), (page.dropLast() + ["ксорелто", "Ксарелто"]).joined(separator: " "), [], words: [])
        }
        XCTAssertLessThan(time, .seconds(10))
    }

    /// A number that was heard is a dose or a date of that recording, unless it is a part of the name.
    func testANumberThatWasCorrectedIsNotLearned() {
        self.learn("ксорелто 15", "Ксарелто 20 мг", ["Ксарелто < ксорелто"])
        self.learn("ксарелто 15", "ксарелто 20 мг", [], words: [])
        self.learn("два", "2 мг", [], words: [])
        self.learn("ковид 19", "COVID-19", ["COVID-19 < ковид 19"])
        self.learn("би двенадцать", "B12", ["B12 < би двенадцать"])
        // Recognition writes "ноль" as a number, also inside a name.
        self.learn("0 паза", "Нольпаза", ["Нольпаза < 0 паза"])
        self.learn("пьёт 0 паза 20 мг", "пьёт Нольпаза 40 мг", ["Нольпаза < 0 паза"])
        self.learn("0", "ноль", [], words: [])
        self.learn("2 раза", "два раза", [], words: [])
        self.learn("0 паза", "Терафлекс", [], words: [])
        // Another dose shares most of its digits.
        self.learn("метфармин 500", "метформин 1000", ["метформин < метфармин"])
        self.learn("метфармин 1000 вечером", "метформин 500 вечером", ["метформин < метфармин"])
        // With its unit it is one word, and a comma makes it ten times less.
        self.learn("метфармин 850 мг", "метформин 1000мг", ["метформин < метфармин"])
        self.learn("метфармин 500мг", "метформин 1000 мг", ["метформин < метфармин"])
        self.learn("125 мг", "12,5мг", [], words: [])
        self.learn("метфармин 850 мг", "метформин 850мг", ["метформин < метфармин"])
        // The mishearing must not take the dose along, or it would be erased with it elsewhere.
        self.learn("ксарелта 100", "Ксарелто", ["Ксарелто < ксарелта"])
        self.learn("ксарелта 100 миллиграмм", "Ксарелто 50 мг", ["Ксарелто < ксарелта"])
    }

    func testOnlyTheChangedWordsOfASelectionCount() {
        self.learn("с ефремовым вчера", "с Эфремовым вчера", ["Эфремовым < ефремовым"], words: ["Эфремовым"])
        self.learn("ефремов и пичи", "Эфремов и Pichi", ["Pichi < пичи", "Эфремов < ефремов"], words: ["Эфремов", "Pichi"])
        self.learn("принимал ома премазол утром", "принимал омепразол утром", ["омепразол < ома премазол"])
        self.learn("он пришёл", "он не пришёл", [])
        self.learn("один два три четыре пять", "Эфремов", [])
    }

    func testTheNextCorrectionReplacesThePreviousOne() {
        // The person chose a wrong word first, then the right one.
        self.learn(
            "дапоглифлазин",
            "дапаглифлозин",
            shown: "омепразол",
            own: ["омепразол < дапоглифлазин"],
            ["дапаглифлозин < дапоглифлазин", "омепразол"]
        )
        self.learn(
            "Ефремов",
            "Эфремов",
            shown: "Эфремоф",
            own: ["Pichi", "Эфремоф < Ефремов", "Эфремов < Ифремов"],
            ["Pichi", "Эфремоф", "Эфремов < Ифремов, Ефремов"]
        )
        // The wrong word was taught in one case and is corrected in the others.
        var own = self.learn("Ефремов", "Эфремов", shown: "Эфремоф", own: ["Эфремофу < Ефремову"], ["Эфремов < Ефремов", "Эфремофу < Ефремову"])
        XCTAssertEqual(self.dictionary(own).corrected("Ефремову"), "Эфремофу")
        own = self.learn("Ефремову", "Эфремову", shown: "Эфремофу", own: self.lines(own), ["Эфремов < Ефремов", "Эфремофу"])
        XCTAssertEqual(self.dictionary(own).corrected("Ефремову"), "Эфремову")
    }

    func testAWordPutBackIsNeverChangedAgain() {
        let own = self.learn("Ефремов", "Ефремов", shown: "Эфремов", own: ["Эфремов < Ефремов, Ифремов"], ["Ефремов", "Эфремов < Ифремов"], words: [])
        XCTAssertEqual(self.dictionary(own).corrected("Ефремов, Ефремову и Ифремов"), "Ефремов, Ефремову и Эфремов")
        // The dictionary would still change it, so it becomes the person's own.
        let kept = self.learn("допаглифлозин", "допаглифлозин", shown: "дапаглифлозин", ["допаглифлозин"], words: [])
        XCTAssertEqual(self.dictionary(kept).corrected("допаглифлозина"), "допаглифлозина")
        self.learn("Хасанов", "Хасанов", shown: "Гасанов", own: ["Гасанов < Хасанов"], ["Хасанов", "Гасанов"])
        // Any other word is safe as soon as its rule is gone.
        for heard in ["печи", "пичи"] { self.learn(heard, heard, shown: "Pichi", own: ["Pichi < \(heard)"], ["Pichi"]) }
        self.learn("Елена", "Елена", shown: "Алёна", own: ["Алёна"], ["Алёна"])
        // It keeps its small letter after the first word of a sentence was put back.
        self.learn("Метформин", "метформин", shown: "Метфармин", startsSentence: true, own: ["метфармин"], ["метформин", "метфармин"], words: [])
        self.learn("Дапа глифлозин", "дапа глифлозин", shown: "Дапаглифлозин", startsSentence: true, ["дапа глифлозин"], words: [])
    }

    /// A word erased together with the correction was heard right, so later recordings keep it.
    func testAnErasedNeighbourIsNoPartOfWhatWasHeard() {
        self.learn("омепрозол вчера", "омепразол", ["омепразол < омепрозол"])
        self.learn("омепрозол вчера", "омепразол", shown: "омепразол вчера", own: ["омепразол < омепрозол"], ["омепразол < омепрозол"])
        self.learn("вечером ксорелто потом", "Ксарелто", ["Ксарелто < ксорелто"])
        self.learn("утром Эфремцев", "Ефремцев", ["Ефремцев < Эфремцев"])
        self.learn("новопасит детский", "Новопассит", ["Новопассит < новопасит"])
        // Here it was a part of the word.
        self.learn("при габалин", "прегабалин", ["прегабалин < при габалин"])
        self.learn("нуро фен", "Нурофен", ["Нурофен < нуро фен"])
        self.learn("эль карнитин", "L-карнитин", ["L-карнитин < эль карнитин"])
        self.learn("эс омепрозол", "Эзомепразол", ["Эзомепразол < эс омепрозол"])
        // A lost "не" is worse than any misspelling.
        let own = self.learn("не мепразол", "омепразол", ["омепразол < мепразол"])
        XCTAssertEqual(self.dictionary(own).corrected("Ему не мепразол нужен."), "Ему не омепразол нужен.")
    }

    func testAPhrasePutBackLosesItsRule() {
        let own = self.learn("новый фен", "новый фен", shown: "Нурофен", own: ["Нурофен < новый фен"], ["Нурофен"], words: [])
        XCTAssertEqual(self.dictionary(own).corrected("Купил новый фен."), "Купил новый фен.")
        self.learn("новый фен утром", "новый фен утром", shown: "Нурофен утром", own: ["Нурофен < новый фен"], ["Нурофен"])
        // Another word was typed next to the corrected one.
        self.learn("габалин", "габалин", shown: "габалин прегабалин", own: ["прегабалин < габалин"], ["прегабалин"], words: [])
        self.learn("Ксарелто", "Ксарелто", shown: "Ксарелто 20 мг", own: ["Ксарелто < ксорелто"], ["Ксарелто < ксорелто"], words: [])
        // The dictionary would join these two by itself.
        let kept = self.learn("дапа глифлозин", "дапа глифлозин", shown: "дапаглифлозин", ["дапа глифлозин"], words: [])
        XCTAssertEqual(self.dictionary(kept).corrected("Пьёт дапа глифлозин."), "Пьёт дапа глифлозин.")
        // Two words became as many, but not one for one.
        let both = self.learn(
            "сто дапа глифлозин", "сто дапа глифлозин", shown: "Олег Ефремцев дапаглифлозин", ["дапа глифлозин"], words: []
        )
        XCTAssertEqual(self.dictionary(both).corrected("Пьёт сто дапа глифлозин."), "Пьёт сто дапа глифлозин.")
        // Only the words it would change are worth a place in the person's list.
        self.learn("печи. Ксорелто", "печи. Ксорелто", shown: "лекарство", ["Ксорелто"], words: [])
        self.learn(
            "Пичи, Касанов и ксорелто",
            "Пичи, Касанов и ксорелто",
            shown: "стол",
            own: ["Pichi < Пичи", "Гасанов < Касанов"],
            ["ксорелто", "Касанов", "Pichi", "Гасанов"]
        )
    }

    /// "Жире" is Jira only after "в", which is no part of what the person put back.
    func testAWordPutBackAfterTheWordTheListGivesIsKept() {
        let list = WordDictionaryCorrector(words: [.init(text: "Jira", heardAs: ["(в) жире"]), .init(text: "Точка", heardAs: ["(банк) точка"])])
        XCTAssertEqual(list.corrected("Лежит в жире"), "Лежит в Jira")
        let learned = WordDictionaryLearning.learn(
            .init(heard: "жире", shown: "Jira", written: "жире"), into: [], from: list, active: list, isOrdinary: Self.isOrdinary
        )
        XCTAssertEqual(self.lines(learned.entries), ["жире"])
        let own = WordDictionaryCorrector(words: learned.entries.map { .init(text: $0.replacement, heardAs: $0.triggers) }, before: list)
        XCTAssertEqual(own.corrected("Лежит в жире, банк точка"), "Лежит в жире, банк Точка")
    }

    /// A list that is off changes no word, so nothing has to be kept from it.
    func testAWordPutBackIsKeptOnlyFromWhatCorrectsRecordings() {
        for (own, expected) in [([], []), (["дапаглифлозин"], ["допаглифлозин", "дапаглифлозин"])] {
            let entries = self.entries(own)
            let result = WordDictionaryLearning.learn(
                .init(heard: "допаглифлозин", shown: "лекарство", written: "допаглифлозин"),
                into: entries, from: self.dictionary(entries), active: WordDictionaryCorrector(words: own.map { .init(text: $0) }), isOrdinary: Self.isOrdinary
            )
            XCTAssertEqual(self.lines(result.entries), expected)
        }
    }

    func testAnOwnWordCanTurnOutWrong() {
        self.learn("Ефремов", "Эфремов", own: ["Ефремов"], ["Эфремов < Ефремов"])
        let own = self.learn("Ефремову", "Эфремову", own: ["Pichi", "Ефремов < Ифремов"], ["Pichi", "Эфремов < Ифремов, Ефремов"])
        XCTAssertEqual(self.dictionary(own).corrected("Ефремов и Ифремову"), "Эфремов и Эфремову")
    }

    func testACapitalLetterCountsOnlyInsideASentence() {
        self.learn("ефремов", "Ефремов", ["Ефремов < ефремов"])
        self.learn("ефремов", "Ефремов", startsSentence: true, [])
        self.learn("Ксарелто", "ксарелто", ["ксарелто"])
        self.learn("яблоко", "Яблоко", [])
    }
}
