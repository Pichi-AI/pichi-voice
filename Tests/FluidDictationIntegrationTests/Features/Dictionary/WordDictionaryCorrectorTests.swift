@testable import FluidVoice_Debug
import XCTest

/// The words come from the public list of medicines. "Ordinary" words are checked in the real Russian lexicon.
final class WordDictionaryCorrectorTests: XCTestCase {
    private let medicine = ["амлодипин", "дапаглифлозин", "эмпаглифлозин", "прегабалин", "Терафлекс", "Нольпаза", "метформин", "лозартан", "Йод"]

    func testRestoresAMisheardWordAndKeepsItsCase() {
        XCTAssertEqual(self.corrected("Назначили амлодепина и депоглифлазином."), "Назначили амлодипина и дапаглифлозином.")
    }

    func testLeavesEverythingElseExactlyAsItWas() {
        let text = "  Приём  в 9:30 - «амлодипин», 5 мг…\nДавление 120/80, e-mail: a@b.ru "
        XCTAssertEqual(self.corrected(text), text)
    }

    func testNeverChangesAnExistingWord() {
        // One sound away from the listed word, but it is a word of its own.
        let corrector = WordDictionaryCorrector(words: [.init(text: "Стаканчик")])
        XCTAssertEqual(corrector.corrected("Налей в стаканчики"), "Налей в стаканчики")
        XCTAssertEqual(WordDictionaryCorrector(words: [.init(text: "Молокон")]).corrected("Купи молоко"), "Купи молоко")
    }

    func testAFailedLookupChangesNothing() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "амлодипин")], kind: { _ in .word })
        XCTAssertEqual(corrector.corrected("амлодепин"), "амлодепин")
    }

    func testDoesNotChooseBetweenTwoSimilarWords() {
        XCTAssertEqual(self.corrected("ампаглифлозин", ["эмпаглифлозин", "импаглифлозин"]), "ампаглифлозин")
        XCTAssertEqual(self.corrected("ампаглифлозин", ["эмпаглифлозин"]), "эмпаглифлозин")
    }

    func testShortWordsAreNotGuessed() {
        XCTAssertEqual(self.corrected("йот"), "йот")
    }

    func testTheBeginningOfAWordWithAHyphenIsNotTheWholeOfIt() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Т-Банк", heardAs: ["Т-Бонк"]), .init(text: "Тер-Петросян", heardAs: ["Тер-Петрасян"])])
        XCTAssertEqual(corrector.corrected("Карта Т-Бонка у Тер-Петрасяна"), "Карта Т-Банка у Тер-Петросяна")
    }

    func testAWordIsFoundInWhicheverAlphabetItWasWritten() {
        XCTAssertEqual(self.corrected("Принимает metformine"), "Принимает метформин")
        XCTAssertEqual(self.corrected("Используем Кубернетис", ["Kubernetes"]), "Используем Kubernetes")
    }

    func testADrawledVowelIsOneSound() {
        XCTAssertEqual(self.corrected("амиепрозол", ["омепразол"]), "омепразол")
    }

    func testAWordHeardWithoutItsLastVowel() {
        XCTAssertEqual(self.corrected("Компания Аспенит", ["Аспенити"]), "Компания Аспенити")
        XCTAssertEqual(self.corrected("Портал Госуслуг", ["Госуслуги"]), "Портал Госуслуг", "This is a case form")
    }

    func testOtherLanguagesChangeOnlyListedMishearings() {
        // There is no list of existing English or Ukrainian words, so a similar one may be right.
        XCTAssertEqual(self.corrected("The nation needs a budget", ["Natian", "Badget"]), "The nation needs a budget")
        XCTAssertEqual(self.corrected("Прийми аспірин", ["Аспирин"]), "Прийми аспірин")
        let corrector = WordDictionaryCorrector(words: [.init(text: "Kubernetes", heardAs: ["Kubernetis", "cuber netis"]), .init(text: "амлодипин")])
        XCTAssertEqual(corrector.corrected("We use kubernetis and Cuber netis", isRussian: false), "We use Kubernetes and Kubernetes")
        XCTAssertEqual(corrector.corrected("амлодепин", isRussian: false), "амлодепин")
    }

    func testACorrectlyHeardFormIsLeftAlone() {
        for (word, forms) in [
            "Колесников": "Колесниковым Колесникова Колесниковой Колесниковых Колесниковыми",
            "Коломиец": "Коломийца Коломийцем", "Стародубец": "Стародубца", "Госуслуги": "Госуслуг Госуслугам", "Ковалевский": "Ковалевскую",
            "Метотрексат": "Метотрексат-Тева Метотрексатом", "Гидрокортизон": "гидрокортизоновую гидрокортизоновой",
            "Ростов-на-Дону": "Ростове-на-Дону Ростова-на-Дону", "Гонал-Ф": "Гонал-Ф", "Лагерь-школа": "Лагеря-школы",
            // Listed as they were said once.
            "Ковалевским": "Ковалевский Ковалевскому Ковалевская Ковалевскую Ковалевских", "Нейросетей": "Нейросеть Нейросети Нейросетями",
            "Лореале": "Лореаль Лореаля Лореалем",
        ] { XCTAssertEqual(self.corrected(forms, [word]), forms) }
    }

    func testAdjectivesAndActionsKeepTheirOwnEndings() {
        let words = ["гиперэхогенный", "анафилактический", "гноящийся", "предстательная", "стентирование", "парентеральный"]
        XCTAssertEqual(
            self.corrected("гиперэхагенного, анафилоктическую, стентиравания, порентеральных", words),
            "гиперэхогенного, анафилактическую, стентирования, парентеральных"
        )
        // A short form is no ending the dictionary knows, and "гиперэхогенняя" is no word.
        XCTAssertEqual(self.corrected("Участок гиперэхогенен", words), "Участок гиперэхогенен")
    }

    func testAConditionNamedAfterASubstanceIsAnotherWord() {
        XCTAssertEqual(self.corrected("Признаки тропонинемии и каротинемии", ["тропонин", "каротин"]), "Признаки тропонинемии и каротинемии")
        XCTAssertEqual(self.corrected("Лечили амлодепинами", ["амлодипин"]), "Лечили амлодипинами")
    }

    func testAnUnlistedNameWithADifferentConsonantIsAnotherName() {
        XCTAssertEqual(self.corrected("Принимал циклоспорин", ["Циклосерин"]), "Принимал циклоспорин")
        XCTAssertEqual(self.corrected("Принимал ломефлоксацин", ["левофлоксацин"]), "Принимал ломефлоксацин")
        XCTAssertEqual(self.corrected("Принимал левофлаксоцин", ["левофлоксацин"]), "Принимал левофлоксацин")
    }

    func testANegationIsNeverPartOfAnotherWord() {
        XCTAssertEqual(self.corrected("Это не статин", ["Нистатин"]), "Это не статин")
        XCTAssertEqual(self.corrected("Остался без нала", ["безнал"]), "Остался без нала")
        XCTAssertEqual(self.corrected("Кларите не нужен", ["Кларитин"]), "Кларите не нужен")
    }

    func testTheSameWordInTwoListsIsStillCorrected() {
        XCTAssertEqual(self.corrected("метфармин", ["Метформин", "метформин"]), "Метформин")
    }

    func testOwnWordsGoBeforeAReadyMadeList() {
        let list = WordDictionaryCorrector(words: [.init(text: "Ксарелто", heardAs: ["зарелто", "Хасанов"]), .init(text: "амлодипин"), .init(text: "Гасанов")])
        let both = WordDictionaryCorrector(
            words: [.init(text: "Хасанов"), .init(text: "Амлодипин"), .init(text: "Эликвис", heardAs: ["зарелто"])], before: list
        )
        XCTAssertEqual(list.corrected("зарелто"), "Ксарелто")
        XCTAssertEqual(both.corrected("зарелто"), "Эликвис", "The person's own rule decides")
        XCTAssertEqual(both.corrected("Хасанов"), "Хасанов", "Their own word is no mishearing")
        XCTAssertEqual(both.corrected("амлодепина"), "Амлодипина", "The same word in both does not compete with itself")
        XCTAssertEqual(both.position(of: "Гасанова").map { both.words[$0].text }, "Гасанов")
        XCTAssertEqual(both.corrections(in: "ксорелто").map(\.word), [3])
        XCTAssertEqual(both.suggestions(for: "ксарилта", count: 2).first, "Ксарелто")
    }

    func testAReadyMadePhraseLeavesThePersonsWordsAlone() {
        let list = WordDictionaryCorrector(words: [.init(text: "Аква Марис", heardAs: ["аква мариц"])])
        XCTAssertEqual(list.corrected("Дай аква мариц"), "Дай Аква Марис")
        XCTAssertEqual(WordDictionaryCorrector(words: [.init(text: "Мариц")], before: list).corrected("Дай аква мариц"), "Дай аква Мариц")
        XCTAssertEqual(WordDictionaryCorrector(words: [.init(text: "Марис")], before: list).corrected("Дай аква мариц"), "Дай Аква Марис")
    }

    func testOwnWordsCanChangeWithoutReadingTheListsAgain() {
        let list = WordDictionaryCorrector(words: [.init(text: "Ксарелто", heardAs: ["большой новый зарелто"]), .init(text: "амлодипин")])
        let before = WordDictionaryCorrector(words: [.init(text: "Пичи", heardAs: ["очень длинная ошибка распознавания"]), .init(text: "Эликвис")], before: list)
        let after = before.replacingOwn([.init(triggers: ["печи"], replacement: "Pichi")])
        XCTAssertEqual(after.words.map(\.text), ["Pichi", "Ксарелто", "амлодипин"])
        XCTAssertEqual(after.corrections(in: "печи, большой новый зарелто и амлодепин").map(\.word), [0, 1, 2])
        XCTAssertEqual(before.replacingOwn([]).words.map(\.text), ["Ксарелто", "амлодипин"])
    }

    func testAListedPhraseIsWrittenAsListed() {
        XCTAssertEqual(self.corrected("Промыл аква марис", ["Аква Марис"]), "Промыл Аква Марис")
    }

    func testTwoFormsOfOneWordDoNotCompete() {
        XCTAssertEqual(self.corrected("Пьёт омипразол, нет омипразола", ["омепразол", "омепразола"]), "Пьёт омепразол, нет омепразола")
    }

    func testAnEarlierWordIsNotAMishearingOfALaterOne() {
        let own = WordDictionaryFile.Word(text: "Кепра"), listed = WordDictionaryFile.Word(text: "Кеппра", heardAs: ["кепра"])
        XCTAssertEqual(WordDictionaryCorrector(words: [listed]).corrected("Кепра"), "Кеппра")
        XCTAssertEqual(WordDictionaryCorrector(words: [own, listed]).corrected("Кепра"), "Кепра")
    }

    func testMishearingsMayHoldDigitsAndSigns() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Омега-3", heardAs: ["омега 3"]), .init(text: "Node.js", heardAs: ["ноут.джс"])])
        XCTAssertEqual(corrector.corrected("Омега 3 и ноут.джс, 3 раза"), "Омега-3 и Node.js, 3 раза")
        XCTAssertEqual(corrector.suggestions(for: "омега 3", count: 1), ["Омега-3"])
    }

    func testApostrophesAndSignsBelongToTheirWord() {
        XCTAssertEqual(self.tokens("I don't, 'we' won’t - rock'n'roll' да"), ["I", "don't", "we", "won’t", "rock'n'roll", "да"])
        XCTAssertEqual(self.tokens("C#, C++ и A+B, 5+ лет, #один"), ["C#", "C++", "и", "A", "B", "5+", "лет", "один"])
        let corrector = WordDictionaryCorrector(words: [.init(text: "Don", heardAs: ["дон", "don"]), .init(text: "C#", heardAs: ["си шарп"]), .init(text: "О'Коннор")])
        XCTAssertEqual(corrector.corrected("We don't know don, C# or C", isRussian: false), "We don't know Don, C# or C")
        XCTAssertEqual(corrector.corrected("Пишу на си шарп, звонил О’Конор"), "Пишу на C#, звонил О'Коннор")
    }

    /// The dot of ".NET", the mark of "Yahoo!" or ".com" may stand beside the heard word, and it would double with every correction.
    func testAPartOfANameThatStandsThereAlreadyIsNotRepeated() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: ".NET", heardAs: ["net", "дотнет"]), .init(text: "Yahoo!", heardAs: ["yahoo", "яху"]), .init(text: "R.O.C.S.", heardAs: ["рокс"]),
            .init(text: "Booking.com", heardAs: ["booking", "букинг"]), .init(text: "Rock & Roll", heardAs: ["roll", "ролл"]),
            .init(text: "ООО «Ромашка»", heardAs: ["ромашка"]), .init(text: "Google (Alphabet)", heardAs: ["гугл"]),
            .init(text: "1С:Предприятие 8", heardAs: ["предприятие"]), .init(text: "А. Петров", heardAs: ["петров"]),
        ])
        for (heard, right) in [
            ("на net, .net и ASP.дотнет", "на .NET, .NET и ASP.NET"), ("Открой yahoo, яху! Яху?", "Открой Yahoo!, Yahoo! Yahoo!?"),
            ("Кончился рокс. Купи рокс", "Кончился R.O.C.S. Купи R.O.C.S."), ("на booking.com, Booking.Com и букинг", "на Booking.com, Booking.com и Booking.com"),
            ("Rock & Roll и ролл", "Rock & Roll и Rock & Roll"), ("ООО «ромашка», ромашка", "ООО «Ромашка», ООО «Ромашка»"),
            ("1С:Предприятие 8 и предприятие", "1С:Предприятие 8 и 1С:Предприятие 8"),
            // The end of another word is no part of the name.
            ("Это Анна. Петров и А. Петров", "Это Анна. А. Петров и А. Петров"), ("на booking.community", "на Booking.com.community"),
            // A quote or a bracket goes only with its pair.
            ("завод «ромашка» (это гугл)", "завод «ООО «Ромашка»» (это Google (Alphabet))"),
        ] {
            XCTAssertEqual(corrector.corrected(heard), right)
            XCTAssertEqual(corrector.corrected(right), right, "Corrected once more")
            XCTAssertEqual(corrector.corrections(in: right), [], right)
        }
    }

    /// The parts of a name with signs are neither other words of the list nor halves of them.
    func testANameWithSignsIsOneWord() {
        let list = WordDictionaryCorrector(words: ["AI", "mymeet.ai", "iCloud", "Cloud.ru", "вебинар", "Webinar.ru", "ERP", "1С:Предприятие", "Ролл", "Rock & Roll"].map { .init(text: $0) })
        for right in ["Были в mymeet.ai и Cloud.ru, а потом Webinar.ru", "Без 1С:Предприятие и Rock & Roll", "mymeet.ai", "«Cloud.ru»"] {
            XCTAssertEqual(list.corrected(right), right)
            XCTAssertEqual(list.corrected(right.lowercased()).dropFirst(), right.dropFirst(), "Written as listed")
        }
        XCTAssertEqual(list.corrected("в ai, icloud и webinar"), "в AI, iCloud и вебинар", "The other words stay in use")
        let own = WordDictionaryCorrector(words: [.init(text: "Вебинар", heardAs: ["webinar.ru"]), .init(text: "Митинг", heardAs: ["сайт mymeet.ai"])], before: list)
        XCTAssertEqual(own.corrected("Открой webinar.ru, сайт mymeet.ai и mymeet.ai"), "Открой Вебинар, Митинг и mymeet.ai", "The person decides")
        let same = WordDictionaryCorrector(words: [.init(text: "Дом.РФ")], before: .init(words: [.init(text: "ДОМ.РФ", heardAs: ["дом рф"])]))
        XCTAssertEqual(same.corrected("в Дом.РФ и дом.рф"), "в Дом.РФ и Дом.РФ", "Another list does not respell the person's own name")
    }

    /// Only the ready-made list knows how they are heard, and the person decides how they are written.
    func testAReadyMadeNameIsSpelledAsThePersonListedIt() {
        let ready = WordDictionaryCorrector(words: [
            .init(text: "Slack", heardAs: ["слак"]), .init(text: "Mail.ru", heardAs: ["мейл ру"]), .init(text: "ДОМ.РФ", heardAs: ["дом рф"]), .init(text: "Zoom", heardAs: ["зум"]),
        ])
        let own = WordDictionaryCorrector(words: ["SLACK", "Mail.Ru", "Дом.РФ"].map { .init(text: $0) }, before: ready), right = "Слово в SLACK, Mail.Ru, Дом.РФ и Zoom"
        XCTAssertEqual(own.corrected("Слово в слаке, мейл ру, дом рф и зуме"), right)
        XCTAssertEqual(own.corrected(right), right)
        XCTAssertEqual(own.corrections(in: "слак").compactMap(\.word), [0], "It counts as the person's own word")
    }

    func testAReadyMadeNameKeepsThePersonsSpellingInEveryCase() {
        let ready = WordDictionaryCorrector(words: [
            .init(text: "Сбербанк", heardAs: ["сбер банк"]), .init(text: "СДЭК", heardAs: ["сдэк", "сдек"]), .init(text: "Почта России"),
            .init(text: "Перекрёсток", heardAs: ["(в) перекрёстке"]), .init(text: "Ozon Банк", heardAs: ["озон банк"]),
        ])
        let text = "был в сбер банке, забрал из сдека, стоял в почте россии, в перекрёстке и в озон банке"
        XCTAssertEqual(ready.corrected(text), "был в Сбербанке, забрал из СДЭКа, стоял в Почте России, в Перекрёстке и в Ozon Банке")
        for (own, right) in [
            (["СберБанк", "Сдэк", "Почта россии", "ПереКрёсток", "OZON Банк"], "был в СберБанке, забрал из Сдэка, стоял в Почте россии, в ПереКрёстке и в OZON Банке"),
            (["сбербанк", "сдэк", "почта россии", "перекрёсток", "ozon банк"], "был в сбербанке, забрал из сдэка, стоял в почте россии, в перекрёстке и в ozon банке"),
            (["СБЕРБАНК", "СДЭК", "ПОЧТА РОССИИ", "ПЕРЕКРЁСТОК", "OZON БАНК"], "был в СБЕРБАНКе, забрал из СДЭКа, стоял в ПОЧТЕ РОССИИ, в ПЕРЕКРЁСТКЕ и в OZON БАНКе"),
        ] {
            let corrector = WordDictionaryCorrector(words: own.map { .init(text: $0) }, before: ready)
            XCTAssertEqual(corrector.corrected(text), right)
            XCTAssertEqual(corrector.corrected(right), right, "Nothing is left to correct")
        }
    }

    /// The ready-made list knows how a foreign name sounds, so a mishearing nobody listed is still the person's word.
    func testAReadyMadeNameIsGuessedForThePersonsSpelling() {
        let ready = WordDictionaryCorrector(words: [.init(text: "Evolute", heardAs: ["эволют"]), .init(text: "SketchUp", heardAs: ["скетчап"])])
        let own = WordDictionaryCorrector(words: [.init(text: "EVOLUTE"), .init(text: "Sketchup")], before: ready), text = "ездит с эволютом, чертит в скетч апе"
        XCTAssertEqual(ready.corrected(text), "ездит с Evolute, чертит в SketchUp")
        XCTAssertEqual(own.corrected(text), "ездит с EVOLUTE, чертит в Sketchup")
        XCTAssertEqual(own.suggestions(for: "эволют", count: 1), ["EVOLUTE"])
        XCTAssertEqual(own.suggestions(for: "скетчупп", count: 1), ["Sketchup"])
    }

    func testAnEndingAfterCapitalsStays() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Т-БАНК"), .init(text: "СДЭК")])
        XCTAssertEqual(corrector.corrected("из Т-БАНКа, из СДЭКа, т-банк"), "из Т-БАНКа, из СДЭКа, Т-БАНК")
    }

    func testAWordInCapitalsMayEndInAVowel() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "АЛРОСА"), .init(text: "ИКЕА"), .init(text: "ПАСК")])
        XCTAssertEqual(corrector.corrected("алроса, икеа, паск и паски"), "АЛРОСА, ИКЕА, ПАСК и паски")
    }

    /// Only the ready-made list knows that these existing words are names, and that stays so when the person lists them as well.
    func testAReadyMadeNameStaysOneInThePersonsSpelling() {
        let ready = WordDictionaryCorrector(words: [
            .init(text: "МегаФон", heardAs: ["мегафон", "мега фон"]), .init(text: "Перекрёсток", heardAs: ["(в) перекрёстке", "(в) перекрёсток"]),
        ])
        let text = "Тариф мегафона, звоню в мегафон, в мега фон, был в перекрёстке и на перекрёстке"
        XCTAssertEqual(ready.corrected(text), "Тариф МегаФона, звоню в МегаФон, в МегаФон, был в Перекрёстке и на перекрёстке")
        let own = WordDictionaryCorrector(words: [.init(text: "Мегафон"), .init(text: "Перекрёсток")], before: ready)
        XCTAssertEqual(own.corrected(text), "Тариф Мегафона, звоню в Мегафон, в Мегафон, был в Перекрёстке и на перекрёстке")
        let small = WordDictionaryCorrector(words: [.init(text: "мегафон"), .init(text: "перекрёсток")], before: ready)
        XCTAssertEqual(small.corrected(text), text.replacingOccurrences(of: "мега фон", with: "мегафон"), "The person says that they are ordinary words")
    }

    /// Such a name has its signs already, so only its letters become those of the list, and small ones take no capitals away.
    func testANameThatStandsThereGetsNoOtherSigns() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "«Дом.РФ»"), .init(text: "Что? Где? Когда?"), .init(text: "Rock & Roll"), .init(text: ".NET Core 3.1"), .init(text: "и.о."),
            .init(text: "«М.Видео»", heardAs: ["м видео"]), .init(text: "руб.", heardAs: ["руб"]),
        ])
        for (heard, right) in [
            ("АО «дом.рф», \"Дом.РФ\" и ДОМ.РФ", "АО «Дом.РФ», \"Дом.РФ\" и Дом.РФ"), ("Rock & rock & roll", "Rock & Rock & Roll"),
            ("Знают что? где? когда. Что? Где? Когда!", "Знают Что? Где? Когда. Что? Где? Когда!"),
            ("ПРИКАЗ И.О. РЕКТОРА, И.о. декана и и.о. главы", "ПРИКАЗ И.О. РЕКТОРА, И.о. декана и и.о. главы"),
            ("100 РУБ. или 5 руб", "100 РУБ. или 5 руб."),
            // The list says that these are heard without their signs.
            ("на net core 3.1 и .Net Core 3.1", "на .NET Core 3.1 и .NET Core 3.1"), ("м.видео и «м.видео»", "«М.Видео» и «М.Видео»"),
        ] {
            XCTAssertEqual(corrector.corrected(heard), right)
            XCTAssertEqual(corrector.corrected(right), right, "Corrected once more")
        }
    }

    func testAnAddressStaysAsItIs() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "HR"), .init(text: "Ozon"), .init(text: "Mail.ru"), .init(text: "Booking.com", heardAs: ["booking", "букинг"]),
            .init(text: ".NET", heardAs: ["net"]), .init(text: "«Дом.РФ»", heardAs: ["дом рф"]),
        ])
        let long = "https://shop.example/" + String(repeating: "catalog/", count: 20) + "ozon"
        for address in [
            "hr@mail.ru", "https://ozon.ru/hr", "(www.ozon.ru)", "https://booking.com/hotel", "info@booking.com", "@ozon", "hr@asp.net", "https://net.ru", "www.дом.рф", "www.букинг", long,
        ] {
            XCTAssertEqual(corrector.corrected("Смотри \(address), hr"), "Смотри \(address), HR")
        }
        XCTAssertEqual(corrector.corrected("ozon, mail.ru и букинг"), "Ozon, Mail.ru и Booking.com", "A name that is said is written as listed")
        XCTAssertEqual(corrector.corrected("net, дом.рф"), ".NET, «Дом.РФ»")
    }

    /// A person writes the name of their company in Russian letters, and its address has Latin ones.
    func testAnAddressKeepsItsLatinLetters() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Лумеко"), .init(text: "Аптека.ру", heardAs: ["apteca.ru"])])
        for address in [
            "info@lumeko.example", "lumeko.example", "(www.lumeko.example)", "https://lumeko.example/about", "github.com/lumeko", "lumeko-team.example", "lumeko.m4a", "lumeko.7z",
        ] {
            XCTAssertEqual(corrector.corrected("Пишите на \(address)."), "Пишите на \(address).")
        }
        XCTAssertEqual(corrector.corrected("Работаю в lumeko. Lumeko.Потом"), "Работаю в Лумеко. Лумеко.Потом")
        XCTAssertEqual(corrector.corrected("Заказал на apteca.ru."), "Заказал на Аптека.ру.", "A listed way to hear the name")
        let company = WordDictionaryCorrector(words: [.init(text: "Ромашка и Ко.", heardAs: ["romashka"])])
        XCTAssertEqual(company.corrected("Сайт romashka.example, а romashka работает"), "Сайт romashka.example, а Ромашка и Ко. работает")
        let quoted = WordDictionaryCorrector(words: [.init(text: "«Ромашка»", heardAs: ["romashka"])])
        XCTAssertEqual(quoted.corrected("«romashka.example» и romashka"), "«romashka.example» и «Ромашка»")
    }

    func testAWordThatStandsThereWithItsSignIsNoSuggestion() {
        let corrector = WordDictionaryCorrector(words: [.init(text: ".NET", heardAs: ["net"]), .init(text: "Booking.com", heardAs: ["booking"])])
        for (word, text, offered) in [
            ("net", "на net", [".NET"]), ("net", "на .net", [".NET"]), ("NET", "на .NET", []),
            ("booking", "на booking.com", ["Booking.com"]), ("Booking", "на Booking.com", []),
        ] {
            XCTAssertEqual(corrector.suggestions(at: text.range(of: word)!, in: text, count: 1).words, offered, text)
        }
    }

    func testCleanupLabelsStay() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Имран", heardAs: ["имя"])])
        XCTAssertEqual(corrector.corrected("Звонил [ИМЯ], а имя забыл [и так"), "Звонил [ИМЯ], а Имран забыл [и так")
    }

    func testJoinsAWordThatWasSplit() {
        XCTAssertEqual(self.corrected("Пьёт при габалин утром"), "Пьёт прегабалин утром")
        // Only one space can split a word.
        XCTAssertEqual(self.corrected("Пьёт при, габалин"), "Пьёт при, габалин")
        XCTAssertEqual(self.corrected("при габалин"), "прегабалин")
    }

    /// While a text is still being heard, its last word may be only the beginning of another one.
    func testAnUnfinishedWordNeverBecomesAnotherOne() {
        let corrector = WordDictionaryCorrector(words: ["парацетамол", "пирацетам", "Фрагмин", "бисопролол", "метформин"].map { .init(text: $0) }
            + [.init(text: "Pichi", heardAs: ["питчи"]), .init(text: "Pichi Meet", heardAs: ["питчи мит"])])
        func heard(_ text: String) -> String { corrector.corrected(text, isUnfinished: true) }
        // Another listed word, an ordinary word and a listed phrase go on after the same letters.
        for (beginning, finished) in [("Пьёт парацетам", "Пьёт пирацетам"), ("Это фрагмен", "Это Фрагмин"), ("Открой питчи", "Открой Pichi")] {
            XCTAssertEqual(heard(beginning), beginning)
            XCTAssertEqual(corrector.corrected(beginning), finished)
            XCTAssertEqual(heard(beginning + " и"), finished + " и", "The next word has ended it")
            XCTAssertEqual(heard(beginning + "."), finished + ".", "So has a full stop")
        }
        // Nothing else begins like these, so they need not wait.
        XCTAssertEqual(heard("Пьёт бисапролол"), "Пьёт бисопролол")
        XCTAssertEqual(heard("Пьёт мет формин"), "Пьёт метформин")
        XCTAssertEqual(heard("Открой питчи мит"), "Открой Pichi Meet")
        XCTAssertEqual(heard(""), "")
    }

    func testAListedMishearingWinsEvenWhenItIsAnExistingWord() {
        let words = [WordDictionaryFile.Word(text: "Pichi", heardAs: ["печи"]), .init(text: "Нольпаза", heardAs: ["ноль паза", "ноль"])]
        XCTAssertEqual(WordDictionaryCorrector(words: words).corrected("Открой печи и прими ноль паза"), "Открой Pichi и прими Нольпаза")
        // The other cases of an existing word stay: nobody said they are wrong.
        XCTAssertEqual(WordDictionaryCorrector(words: words).corrected("Сижу у печки, на печь"), "Сижу у печки, на печь")
    }

    func testOneCorrectionCoversTheOtherCasesOfTheWord() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Ефремцеву", heardAs: ["Эфренцеву"])])
        XCTAssertEqual(corrector.corrected("Эфренцев ждёт. Позвони Эфренцеву и Эфренцевым"), "Ефремцев ждёт. Позвони Ефремцеву и Ефремцевым")
        // "Ильдар" is another name, not a form of "Ильдаров".
        let surname = WordDictionaryCorrector(words: [.init(text: "Эльдаров", heardAs: ["Ильдаров"])], kind: { _ in nil })
        XCTAssertEqual(surname.corrected("Ильдар и Ильдарову"), "Ильдар и Эльдарову")
    }

    /// "Янувия" has endings of two letters, and a name the person corrected in the genitive is listed so.
    func testAMishearingIsKnownInEveryCaseHoweverTheWordIsListed() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Янувия", heardAs: ["инувия"]), .init(text: "Даниила", heardAs: ["Данила"])])
        XCTAssertEqual(corrector.corrected("Назначили инувию, без инувии и с инувией"), "Назначили Янувию, без Янувии и с Янувией")
        XCTAssertEqual(corrector.corrected("Говорил с Данилом о Даниле"), "Говорил с Даниилом о Данииле")
    }

    func testARuleForAFirstNameLeavesTheSurnameMadeFromIt() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Даниил", heardAs: ["Данил"])])
        XCTAssertEqual(corrector.corrected("Данил, у Данила и Данилов"), "Даниил, у Даниила и Данилов")
        XCTAssertEqual(corrector.corrected("С Данилом, а не с Данилой"), "С Даниилом, а не с Данилой", "Данила is another name")
    }

    func testASpellingWithACapitalOrYoIsWrittenInEveryCase() {
        let words = [WordDictionaryFile.Word(text: "Ковалёв", heardAs: ["Ковалев"]), .init(text: "Эфремов", heardAs: ["эфремов"])]
        XCTAssertEqual(WordDictionaryCorrector(words: words).corrected("Ковалев, Ковалеву, эфремову и Эфремов"), "Ковалёв, Ковалёву, Эфремову и Эфремов")
    }

    func testANameOfTwoWordsKeepsTheCaseItWasSaidIn() {
        let own = ["Нина Ефремцева", "Павел Ефремцев"]
        for text in ["Встретил Нину Ефремцеву", "у Нины Ефремцевой", "с Ниной Ефремцевой", "о Нине Ефремцевой", "Павла Ефремцева и Павлу Ефремцеву"] {
            XCTAssertEqual(self.corrected(text, own), text)
        }
        XCTAssertEqual(self.corrected("у нины ефримцевой", own), "у Нины Ефремцевой")
        XCTAssertEqual(self.corrected("Нино Ефремцева", own), "Нина Ефремцева")
        XCTAssertEqual(self.corrected("Доктора Мома", ["Доктор Мом"]), "Доктора Мома")
        let text = "у Нины Ефремцевой"
        XCTAssertEqual(self.corrector(own: own).suggestions(at: text.range(of: "Ефремцевой")!, in: text, count: 3).words, [], "Nobody says Нина Ефремцевой")
    }

    func testALatinWordStandsInNoRussianCase() {
        let own = ["Александр", "Иван", "Антон", "Максим", "Константин"]
        XCTAssertEqual(self.corrected("Пришла Alexandra, потом Ivanov и Antona", own), "Пришла Alexandra, потом Ivanov и Antona")
        XCTAssertEqual(self.corrected("Пришёл Maxim, потом Constantine", own), "Пришёл Максим, потом Константин")
        let short = ["Сергей", "Андрей", "Дмитрий", "Николай", "Кантабиле"]
        XCTAssertEqual(self.corrected("Sergey, Andrei, Dmitrii, Nikolay и cantabile", short), "Сергей, Андрей, Дмитрий, Николай и Кантабиле")
    }

    /// "В слаке" is said more often than "слак". A name in Latin letters is written the same in every case.
    func testANameInLatinLettersIsKnownInEveryCase() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "Slack", heardAs: ["слак"]), .init(text: "GitHub", heardAs: ["гитхаб", "гит хаб"]), .init(text: "Jira", heardAs: ["джира"]),
            .init(text: "Google Docs", heardAs: ["гугл док"]), .init(text: "Битрикс24", heardAs: ["битрикс"]), .init(text: "Miro", heardAs: ["миро"]),
            .init(text: "Zoom", heardAs: ["зум"]),
        ])
        XCTAssertEqual(
            corrector.corrected("Напиши в слаке, выложи на гитхабе или в гит хабе, заведи в джире. Слаком пользуемся, гитхаба нет"),
            "Напиши в Slack, выложи на GitHub или в GitHub, заведи в Jira. Slack пользуемся, GitHub нет"
        )
        XCTAssertEqual(corrector.corrected("Открой в гугл доке, клиент в битриксе, звонок в зуме"), "Открой в Google Docs, клиент в Битрикс24, звонок в Zoom")
        // Another case of a mishearing may be an ordinary word.
        XCTAssertEqual(corrector.corrected("Доска в миро, а у нас нет мира"), "Доска в Miro, а у нас нет мира")
        // Learned from a place where the name stood in another case.
        let learned = WordDictionaryCorrector(words: [.init(text: "Slack", heardAs: ["слаке"])])
        XCTAssertEqual(learned.corrected("Слак упал, в слаке пусто, доступ к слаку"), "Slack упал, в Slack пусто, доступ к Slack")
    }

    /// "НДС" is read letter by letter and never changes. "СДЭК" is said as a word, and a list that repeats it in small
    /// letters tells so.
    func testAnAbbreviationThatIsSaidAsAWordKeepsItsEnding() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "СДЭК", heardAs: ["сдэк", "сдек"]), .init(text: "ЦОД", heardAs: ["цод"]), .init(text: "НДС", heardAs: ["эндээс"]),
            .init(text: "ГОСТ", heardAs: ["гост", "(в) госте"]), .init(text: "ПАСК"), .init(text: "МГУ", heardAs: ["мгу"]),
        ])
        XCTAssertEqual(
            corrector.corrected("Отправь сдэком, забери из сдека, сервер в цоде, два цода, эндээс и мгу"),
            "Отправь СДЭКом, забери из СДЭКа, сервер в ЦОДе, два ЦОДа, НДС и МГУ"
        )
        XCTAssertEqual(corrector.corrected("По госту, в госте сказано, по всем гостам"), "По ГОСТу, в ГОСТе сказано, по всем ГОСТам")
        for text in ["Речь о госте, пришли гости, жду гостя", "Съели паску", "Уже в СДЭКе"] { XCTAssertEqual(corrector.corrected(text), text) }
    }

    /// "Айфоны" are phones and "тиктоки" are videos: whoever speaks of several does not name the maker.
    func testSeveralThingsAreNoNameAnyMore() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "TikTok", heardAs: ["тикток"]), .init(text: "iPhone", heardAs: ["айфон"]), .init(text: "Figma", heardAs: ["фигма"]),
            .init(text: "Google Docs", heardAs: ["гугл доки"]), .init(text: "Excel", heardAs: ["эксель"]), .init(text: "Zoom", heardAs: ["зум"]),
        ])
        let text = "Сняли тиктоки, раздали айфоны, хватает айфонов, нарисовали в двух фигмах, два зума подряд, а зумы надоели"
        XCTAssertEqual(corrector.corrected(text), text.replacingOccurrences(of: "зума", with: "Zoom"))
        XCTAssertEqual(
            corrector.corrected("Нет тиктока, на айфоне, из фигмы, в гугл доках, в экселе, в эксели"),
            "Нет TikTok, на iPhone, из Figma, в Google Docs, в Excel, в Excel"
        )
        // The person may still have meant the name.
        XCTAssertEqual(corrector.suggestions(for: "тиктоки", count: 1), ["TikTok"])
    }

    /// A verb has forms of its own, and all of them are right when one is listed.
    func testAListedVerbIsKnownInAllItsForms() {
        let corrector = WordDictionaryCorrector(
            words: ["задеплоить", "пофиксить", "закоммититься", "чекнуть", "эскалировать", "заапрувить", "пинговать", "перформить"].map { .init(text: $0) }
        )
        for text in ["Он задеплоит", "Мы пофиксим", "Я пофикшу", "Пофиксили и задеплоено", "Закоммитился, закоммичусь", "Чекни, я чекнул", "Эскалируем",
                     "Заапрувлю, заапрувлен", "Задеплой, пофиксь", "Вопрос по фиксу", "Спингуй", "Хороший перформ"] {
            XCTAssertEqual(corrector.corrected(text), text)
        }
        XCTAssertEqual(corrector.corrected("Вчера задиплоили, эскалираваны все, задиплой"), "Вчера задеплоили, эскалированы все, задеплой")
    }

    /// Recognition joins the words of a name with a hyphen, or leaves the hyphen of a name out.
    func testHyphensAndSpacesPartTheWordsOfANameAlike() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "Контур.Толк", heardAs: ["контур толк"]), .init(text: "Google Календарь", heardAs: ["гугл календарь"]),
            .init(text: "фреймворк", heardAs: ["фрейм ворк"]), .init(text: "Но-шпа"), .init(text: "Роферон-А"), .init(text: "но-соль"),
            .init(text: "Google", heardAs: ["гугл"]), .init(text: "Google Docs", heardAs: ["гугл док", "гугл доки"]),
            .init(text: "Amazon", heardAs: ["амазон", "амазоне"]), .init(text: "Django", heardAs: ["джанго"]),
        ])
        XCTAssertEqual(corrector.corrected("Созвон в контур-толке, гугл-календарь"), "Созвон в Контур.Толке, Google Календарь")
        XCTAssertEqual(corrector.corrected("В контур толке и в гугл календаре"), "В Контур.Толке и в Google Календаре")
        XCTAssertEqual(corrector.corrected("Два фрейм-ворка, купил но шпу"), "Два фреймворка, купил Но-шпу")
        XCTAssertEqual(corrector.corrected("В гугл доке, в гугл доках"), "В Google Docs, в Google Docs", "Listed in the plural as well")
        for text in ["Принимал роферон а потом", "Всё есть, но соль кончилась", "Рассказ об амазонках и амазонах", "Два джангами"] { XCTAssertEqual(corrector.corrected(text), text) }
        let own = WordDictionaryCorrector(words: [.init(text: "Контур-Толк")], before: corrector)
        XCTAssertEqual(own.corrected("Созвон в контур-толк"), "Созвон в Контур-Толк")
    }

    /// Recognition writes "о зон" for Ozon, but the same words in another case are ordinary speech.
    func testAPhraseOfOrdinaryWordsIsNoNameInEveryCase() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "Ozon", heardAs: ["о зон"]), .init(text: "Slack", heardAs: ["с лак"]), .init(text: "техдолг", heardAs: ["тех долг"]),
            .init(text: "GitHub", heardAs: ["гит хаб"]), .init(text: "Альфа-Банк", heardAs: ["альфа банк"]), .init(text: "Иван-чай"),
            .init(text: "датасет", heardAs: ["дата сет"]), .init(text: "ивент", heardAs: ["и вент", "и венты"]), .init(text: "спринт", heardAs: ["с принты"]),
        ])
        XCTAssertEqual(corrector.corrected("Готовы дата сеты, нет дата сета"), "Готовы датасеты, нет датасета")
        XCTAssertEqual(corrector.corrected("Настроили и венты на с принты"), "Настроили ивенты на спринты", "Heard in two parts")
        XCTAssertEqual(corrector.corrected("Купил на о зон, напиши в с лак"), "Купил на Ozon, напиши в Slack")
        XCTAssertEqual(corrector.corrected("Лежит в гит хабе, счёт в альфа банке, тех долга много"), "Лежит в GitHub, счёт в Альфа-Банке, техдолга много")
        for text in ["Поговорим о зоне отдыха", "Ногти с лаком", "Один из тех долгов", "Иван чай не пьёт"] { XCTAssertEqual(corrector.corrected(text), text) }
    }

    /// A name says one thing. The order in which its mishearings were learned changes nothing.
    func testSeveralThingsAreNoName() {
        for heard in [["айфоне"], ["айфон"], ["айфон", "айфоне"], ["айфоне", "айфон"], ["айфон", "айфона", "айфоном"]] {
            let corrector = WordDictionaryCorrector(words: [.init(text: "iPhone", heardAs: heard)])
            XCTAssertEqual(corrector.corrected("В айфоне, с айфоном, у iPhoneа"), "В iPhone, с iPhone, у iPhone", heard.joined())
            for text in ["Раздали айфоны", "Пять айфонов", "К айфонам", "Раздали iPhoneы"] { XCTAssertEqual(corrector.corrected(text), text, heard.joined()) }
        }
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "TikTok", heardAs: ["тик ток"]), .init(text: "Wildberries", heardAs: ["вайлд берис"]), .init(text: "Российская газета"),
            .init(text: "Новый Проект"), .init(text: "Деловые Линии"),
        ])
        for text in ["Сняли тиктаки", "На вайлдберисах", "Российские газеты пишут", "Обсудим новые проекты"] { XCTAssertEqual(corrector.corrected(text), text) }
        XCTAssertEqual(corrector.suggestions(for: "тиктаки", count: 1), ["TikTok"], "The person may mean the name")
        XCTAssertEqual(
            corrector.corrected("В новом проекте, в российской газете, из деловых линий"), "В Новом Проекте, в Российской газете, из Деловых Линий"
        )
    }

    func testANameOfSeveralWordsKeepsItsCaseAfterTheWordTheListGives() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "Четыре Лапы", heardAs: ["(магазин) четыре лапы"]), .init(text: "Яндекс Маркет", heardAs: ["(в) яндекс маркете"]),
            .init(text: "Первый канал", heardAs: ["(на) первом канале"]), .init(text: "МойОфис", heardAs: ["(через) мой офис"]),
        ])
        XCTAssertEqual(
            corrector.corrected("Магазин четыре лапы, в яндекс маркете, на первом канале, через мой офис"),
            "Магазин Четыре Лапы, в Яндекс Маркете, на Первом канале, через МойОфис"
        )
        for text in ["У кошки четыре лапы", "Приезжай в мой офис", "Первый канал продаж"] { XCTAssertEqual(corrector.corrected(text), text) }
    }

    /// Letters that only look alike do not stay inside a corrected word.
    func testNoLettersOfTheOtherAlphabetAreLeft() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "омепразол"), .init(text: "Шоколадный"), .init(text: "Шоколадный мир")])
        for (heard, right) in [("oмепразолom", "омепразолом"), ("Omепразолa", "Омепразола"), ("В Shоколадном мире", "В Шоколадном мире")] {
            XCTAssertEqual(corrector.corrected(heard), right)
        }
    }

    /// "Продакшенный" is an adjective of its own, and a name in "о" has no other cases.
    func testOtherWordsOfTheSameRootAreLeftAlone() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "продакшен"), .init(text: "Pixso", heardAs: ["пиксо"]), .init(text: "Slack", heardAs: ["слаке"]), .init(text: "Медси", heardAs: ["метси"]),
            .init(text: "LLM-ка", heardAs: ["ллмка"]),
        ])
        for text in ["Продакшенный сервер", "Выбери пикс, пикса", "Это мется"] { XCTAssertEqual(corrector.corrected(text), text) }
        XCTAssertEqual(corrector.corrected("В продакшине, в пиксо, из слака, две ллмки"), "В продакшене, в Pixso, из Slack, две LLM-ки")
    }

    /// A list names the words of one language, and what another language says is left alone.
    func testTwoNamesInLatinLettersAreNoEnglishSpeech() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Сергей"), .init(text: "Ефремцев"), .init(text: "Mattermost")])
        XCTAssertEqual(corrector.corrected("Пришёл Sergey Efremtsev"), "Пришёл Сергей Ефремцев")
        let office = WordDictionaryCorrector(words: [.init(text: "планинг"), .init(text: "профит")], before: corrector)
        for text in ["It doesn't matter most", "Завтра Sprint Planning", "Net Profit за год", "Sergey Brin"] { XCTAssertEqual(office.corrected(text), text) }
    }

    func testNounsThatEndLikeVerbsKeepTheirCases() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "фотопечать"), .init(text: "еврокровать"), .init(text: "Красная нить")])
        XCTAssertEqual(
            corrector.corrected("Заказал фотопичати, спит на еврокравати, сеть с красной нитью"),
            "Заказал фотопечати, спит на еврокровати, сеть с Красной нитью"
        )
    }

    /// How a name is said takes one place among the likeliest words, however many ways the list gives.
    func testTwoWaysToSayANameDoNotHideAnotherWord() {
        for heard in [["бандерол"], ["бандерол", "бондерол"]] {
            let corrector = WordDictionaryCorrector(words: [.init(text: "Foobar", heardAs: heard), .init(text: "пандерол")])
            XCTAssertEqual(corrector.corrected("Много бандирола тут"), "Много бандирола тут", heard.joined())
        }
        let corrector = WordDictionaryCorrector(words: [.init(text: "Gemini", heardAs: ["джеминай"])])
        XCTAssertEqual(corrector.corrected("Спроси у джиминая"), "Спроси у Gemini")
    }

    func testEnglishSpeechAndExistingNamesAreLeftAlone() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "дашборд", heardAs: ["дэшборд"]), .init(text: "Mattermost", heardAs: ["маттер"]), .init(text: "саммари", heardAs: ["самари"]),
            .init(text: "GPU", heardAs: ["джипию"]), .init(text: "MAU", heardAs: ["мау"]),
        ])
        for text in ["Open the dashboard please", "It does not matter", "Живу в Самаре", "Едем джипом, джипем", "Твоя ма"] {
            XCTAssertEqual(corrector.corrected(text), text)
        }
        XCTAssertEqual(corrector.corrected("Открой дэшборде, dashboard и самари"), "Открой дашборде, дашборд и саммари")
    }

    /// The mobile model writes a name it does not know with letters of both alphabets.
    func testAWordOfBothAlphabetsIsLookedUpTheWayItSounds() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "DNS", heardAs: ["днс"]), .init(text: "Zoom", heardAs: ["зум"]), .init(text: "WhatsApp", heardAs: ["вотсап"]),
            .init(text: "МФЦ"), .init(text: "фича"), .init(text: "PDFка"),
        ])
        // Latin D and N, Latin Zoom, WhatsApp, M and F, each followed by Cyrillic letters.
        XCTAssertEqual(
            corrector.corrected("Был в DNС, звонок в Zoomе, пишем в WhatsAppе, справка из MФЦ, новая Fича"),
            "Был в DNS, звонок в Zoom, пишем в WhatsApp, справка из МФЦ, новая Фича"
        )
        for text in ["Пришла PDFка", "Наша API-шка", "В Meetе", "Сделай Vзглядом"] { XCTAssertEqual(corrector.corrected(text), text) }
        XCTAssertEqual(corrector.suggestions(for: "DNС", count: 1), ["DNS"])
    }

    /// The letters say little about how a foreign name sounds, so it is compared the way the list says it is heard.
    func testAForeignNameIsComparedTheWayItIsSaid() {
        let names: [WordDictionaryFile.Word] = [
            .init(text: "Gemini", heardAs: ["джеминай"]), .init(text: "PowerPoint", heardAs: ["повер поинт"]), .init(text: "Perplexity", heardAs: ["перплексити"]),
            .init(text: "Wildberries", heardAs: ["вайлдберис"]), .init(text: "МТС Линк", heardAs: ["эмтээс линк"]),
        ]
        let corrector = WordDictionaryCorrector(words: names)
        XCTAssertEqual(
            corrector.corrected("Спроси в джиминае, собери в павер поинте, найди в перплексете, закажи на вайлдберисе"),
            "Спроси в Gemini, собери в PowerPoint, найди в Perplexity, закажи на Wildberries"
        )
        XCTAssertEqual(WordDictionaryCorrector(words: names.map { .init(text: $0.text) }).corrected("джиминае"), "джиминае")
        // A different consonant is another word here as well.
        XCTAssertEqual(corrector.corrected("Пришёл Джеминал"), "Пришёл Джеминал")
        XCTAssertEqual(corrector.suggestions(for: "джимина", count: 1), ["Gemini"])
    }

    func testANameOfSeveralWordsStandsInItsCase() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "Альфа-Банк", heardAs: ["альфа банк"]), .init(text: "Детский мир"), .init(text: "Почта России"), .init(text: "Золотое яблоко"),
            .init(text: "Вкусно и точка"), .init(text: "Яндекс Такси"),
        ])
        XCTAssertEqual(
            corrector.corrected("Счёт в альфа банке, игрушки из детского мира, посылка на почте россии, духи в золотом яблоке"),
            "Счёт в Альфа-Банке, игрушки из Детского мира, посылка на Почте России, духи в Золотом яблоке"
        )
        XCTAssertEqual(corrector.corrected("Обед во вкусно и точке, едем на яндекс такси"), "Обед во Вкусно и точке, едем на Яндекс Такси")
        for text in ["Едем в Детский мир, были в Детском мире", "Детский, мир", "Ко всему миру детский подход", "Почта пришла"] {
            XCTAssertEqual(corrector.corrected(text), text)
        }
    }

    /// The list of existing words has "газпром" as well. A list that repeats the word says that it is never an ordinary one.
    func testAListMaySayThatAnExistingWordIsAlwaysAName() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Газпром", heardAs: ["газпром"]), .init(text: "Магнит")])
        XCTAssertEqual(corrector.corrected("Работал в газпроме, у газпрома, газпром платит"), "Работал в Газпроме, у Газпрома, Газпром платит")
        // "Магнит" is a shop and a magnet, so the person decides.
        XCTAssertEqual(corrector.corrected("Повесил на магните"), "Повесил на магните")
        XCTAssertEqual(corrector.suggestions(for: "магните", count: 3).first, "Магните")
        XCTAssertFalse(corrector.suggestions(for: "Магните", count: 3).contains("Магните"))
    }

    /// "Жир" and "магнит" are ordinary words. Only what stands before them tells that they are names, and it stays as it is.
    func testAnOrdinaryWordIsANameAfterTheWordTheListGives() {
        let corrector = WordDictionaryCorrector(words: [
            .init(text: "Jira", heardAs: ["джира", "(в) жире", "(из) жиры"]), .init(text: "MAX", heardAs: ["(в) макс", "(в) максе", "(мессенджер) макс"]),
            .init(text: "Магнит", heardAs: ["(в) магните", "(в) магнит"]), .init(text: "Красное и Белое", heardAs: ["(в) красном и белом"]),
            .init(text: "Точка", heardAs: ["(банк) точка", "(банке) точка"]), .init(text: "Перекрёсток", heardAs: ["(в) перекрёстке", "(в) перекрёсток"]),
        ])
        XCTAssertEqual(
            corrector.corrected("Заведи в жире, достань из жиры, напиши в максе, мессенджер Макс. Купи в магните"),
            "Заведи в Jira, достань из Jira, напиши в MAX, мессенджер MAX. Купи в Магните"
        )
        XCTAssertEqual(corrector.corrected("Был в красном и белом, счёт в банке точка"), "Был в Красном и Белом, счёт в банке Точка")
        XCTAssertEqual(corrector.corrected("Купил в перекрёстке на перекрёстке, иду в перекресток"), "Купил в Перекрёстке на перекрёстке, иду в Перекрёсток")
        for text in ["Процент жира, рыба в жиру", "Макс придёт, скажи Максу", "Повесил на магните, магнит держит", "Живёт в, магните",
                     "Вино красное и белое", "В точке кипения", "Тариф Claude Max, max два"] {
            XCTAssertEqual(corrector.corrected(text), text)
        }
        XCTAssertEqual(corrector.corrected("В магните, В МАГНИТЕ"), "В Магните, В Магните")
        XCTAssertEqual(WordDictionaryCorrector(words: [.init(text: "Макс")], before: corrector).corrected("Уверен в максе"), "Уверен в максе")
    }

    func testOtherCasesOfAReadyMadePhraseLeaveThePersonsWordsAlone() {
        let list = WordDictionaryCorrector(words: [.init(text: "Аква Марис", heardAs: ["аква мариц"]), .init(text: "GitHub", heardAs: ["гит хаб"])])
        XCTAssertEqual(list.corrected("Дай аква марицу, лежит в гит хабе"), "Дай Аква Марису, лежит в GitHub")
        XCTAssertEqual(WordDictionaryCorrector(words: [.init(text: "Мариц")], before: list).corrected("Дай аква марицу"), "Дай аква Марицу")
        let text = "Лежит в гит хабе", offer = list.suggestions(at: text.range(of: "хабе")!, in: text, count: 3)
        XCTAssertEqual(text[offer.place], "гит хабе")
        XCTAssertEqual(offer.words, ["GitHub"])
    }

    func testARightCaseFormOfANameStays() {
        XCTAssertEqual(self.corrected("Дамиром и с Амиром", ["Амир"]), "Дамиром и с Амиром")
        XCTAssertEqual(self.corrected("Говорил с Петром, у Петра", ["Пётр"]), "Говорил с Петром, у Петра")
        XCTAssertEqual(self.corrected("Пришёл Петр, видел сангелиной", ["Пётр", "Ангелина"]), "Пришёл Пётр, видел с Ангелиной")
    }

    func testTheLetterYoIsWrittenAsListedAndNeverLost() {
        let own = ["Соловьёв", "Илья", "Семён", "Лена", "ВОЗ"]
        XCTAssertEqual(self.corrected("Пришёл Соловьев, а в саду много соловьев", own), "Пришёл Соловьёв, а в саду много соловьев")
        XCTAssertEqual(self.corrected("С Ильёй и с Ильей, к Семену", own), "С Ильёй и с Ильей, к Семёну")
        XCTAssertEqual(self.corrected("Воз сена, семена и Лёна", own), "Воз сена, семена и Лёна")
    }

    /// People add words in small letters, and the text may know better.
    func testAWordListedInSmallLettersTakesNoCapitalsAway() {
        let own = ["мрт", "github", "iphone", "нейросеть", "ковалёв"]
        for text in ["Сделали МРТ, мрт и Мрт", "Купил iPhone, выложил на GitHub", "Нейросеть и НЕЙРОСЕТЬ"] {
            XCTAssertEqual(self.corrected(text, own), text)
        }
        XCTAssertEqual(self.corrected("Ковалев и ковалев", own), "Ковалёв и ковалёв")
    }

    func testANumberAloneIsNoWord() {
        let own = ["Пятьдесят", "Двадцатка", "Пятнадцать"]
        for text in ["50 таблеток по 20 мг", "1 5 и 5 0"] { XCTAssertEqual(self.corrected(text, own), text) }
    }

    /// The person wrote the word once, and that is how they want to see it.
    func testAWordHeardRightIsWrittenAsListed() {
        XCTAssertEqual(self.corrected("Ковалеву и эфремову", ["Ковалёв", "Эфремов"]), "Ковалёву и Эфремову")
        XCTAssertEqual(self.corrected("ксарелто, Ксарелто и КСАРЕЛТО", ["Ксарелто"]), "Ксарелто, Ксарелто и Ксарелто")
        XCTAssertEqual(self.corrected("пск", ["ПСК"]), "ПСК")
        // An ordinary word stays, and so does one that only begins like an abbreviation.
        XCTAssertEqual(self.corrected("На заре паски", ["Заря", "ПАСК"]), "На заре паски")
    }

    /// There is no list of existing English words, so nothing tells an ordinary one from a listed name.
    func testAnEnglishPhraseKeepsItsSmallLetters() {
        let words = ["IT", "Teams", "Figma", "GitHub"]
        XCTAssertEqual(
            self.corrected("Правило keep it simple, product teams, макет в figma, github и teams", words),
            "Правило keep it simple, product teams, макет в Figma, GitHub и Teams"
        )
        // A sentence begins with a capital letter, too, but "Github" is no ordinary word.
        XCTAssertEqual(self.corrected("It depends, сказал it директор. Github actions", words), "It depends, сказал IT директор. GitHub actions")
    }

    /// Most surnames are in no list of existing words, and many differ in one consonant.
    func testANameWithAnotherConsonantIsAnotherName() {
        let corrector = self.corrector(own: ["Макаренко", "Шевченко", "Хайруллин", "Овчинников"], before: ["симетикон"])
        let text = "Шевченко и Левченко спорят, Захаренко и Гайнуллин молчат, Овсянников пьёт диметикон"
        XCTAssertEqual(corrector.corrected(text), text)
        XCTAssertEqual(corrector.corrected("Пришёл Хайрулин"), "Пришёл Хайруллин")
        XCTAssertEqual(corrector.suggestions(for: "Левченко", count: 1), ["Шевченко"], "The person decides")
    }

    func testARuleForANameCoversItsOtherCasesButNoSoundAlikes() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Эфремов", heardAs: ["Ефремов"])])
        XCTAssertEqual(corrector.corrected("Ефремову и Ефремовой"), "Эфремову и Эфремовой")
        // Without the rule a known surname stays, however alike it sounds.
        XCTAssertEqual(self.corrected("Ефремов", ["Эфремов"]), "Ефремов")
    }

    func testThePersonsOwnWordIsNeverChanged() {
        XCTAssertEqual(self.corrected("Хасанов", ["Гасанов"]), "Гасанов")
        XCTAssertEqual(self.corrected("Хасанов", ["Хасанов", "Гасанов"]), "Хасанов")
    }

    func testASentenceKeepsItsCapitalAndANameKeepsItsOwn() {
        XCTAssertEqual(self.corrected("Амлодепин. терофлекс"), "Амлодипин. Терафлекс")
        let corrector = WordDictionaryCorrector(words: [.init(text: "iPhone", heardAs: ["айфон"])])
        XCTAssertEqual(corrector.corrected("Айфон тут, айфон там"), "iPhone тут, iPhone там")
        XCTAssertEqual(corrector.suggestions(for: "Айфон", count: 1), ["iPhone"])
    }

    func testSuggestsTheLikeliestWordsInTheCaseThatWasSaid() {
        let corrector = WordDictionaryCorrector(words: self.medicine.map { .init(text: $0) })
        XCTAssertEqual(corrector.suggestions(for: "депоглифлазином", count: 2), ["дапаглифлозином", "эмпаглифлозином"])
        XCTAssertEqual(corrector.suggestions(for: "при габалин", count: 3), ["прегабалин"])
        XCTAssertEqual(corrector.suggestions(for: "договор", count: 3), [])
        XCTAssertEqual(corrector.suggestions(for: "2026", count: 3), [])
        XCTAssertEqual(corrector.suggestions(for: "", count: 3), [])
        // "Нейросетее" would be the closest by sound, but nobody listed it.
        XCTAssertEqual(WordDictionaryCorrector(words: [.init(text: "Нейросетей")]).suggestions(for: "нейросети", count: 3), [])
    }

    func testATapOnHalfOfASplitWordTakesInTheOtherHalf() {
        let corrector = WordDictionaryCorrector(words: self.medicine.map { .init(text: $0) } + [.init(text: "Нурофен", heardAs: ["новый фен"])])
        func offer(_ word: String, _ text: String) -> String {
            let found = corrector.suggestions(at: text.range(of: word)!, in: text, count: 1)
            return text[found.place] + " > " + found.words.joined()
        }
        for half in ["Дапо", "глифлазин"] { XCTAssertEqual(offer(half, "Пьёт Дапо глифлазин утром"), "Дапо глифлазин > Дапаглифлозин") }
        XCTAssertEqual(offer("фен", "Дай новый фен"), "новый фен > Нурофен", "A known mishearing joins two ordinary words")
        XCTAssertEqual(offer("Пьёт", "Пьёт амлодепин"), "Пьёт > ")
        XCTAssertEqual(offer("амлодепин", "Пьёт амлодепин утром"), "амлодепин > амлодипин")
        XCTAssertEqual(offer("амлодепин", "Пьёт не амлодепин"), "амлодепин > амлодипин", "A negation stays outside")
        XCTAssertEqual(offer("амлодепин", "Пьёт а амлодепин и воду"), "амлодепин > амлодипин", "So does a short word that adds nothing")
    }

    func testSuggestsAcrossAlphabetsAndNeverTheWordItself() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Pichi"), .init(text: "амлодипин", heardAs: ["ампула"])])
        XCTAssertEqual(corrector.suggestions(for: "печи", count: 3), ["Pichi"])
        XCTAssertEqual(corrector.suggestions(for: "Ампула", count: 3), ["Амлодипин"])
        XCTAssertEqual(corrector.suggestions(for: "амлодипина", count: 3), [])
    }

    // MARK: - Digits and other alphabets

    /// Recognition writes numbers in digits, even the one a name begins with.
    func testRestoresANameThatBeginsLikeANumber() {
        XCTAssertEqual(self.corrected("Для желудка 0 паза, затем 0 пазы."), "Для желудка Нольпаза, затем Нольпазы.")
        XCTAssertEqual(self.corrected("Для желудка ноль паза."), "Для желудка Нольпаза.")
        XCTAssertEqual(self.corrected("Для желудка 0 паз и метформин"), "Для желудка Нольпаза и метформин", "The last vowel was not heard")
        XCTAssertEqual(self.corrected("Пьёт 3 медат и 3 тико", ["Тримедат", "Триттико"]), "Пьёт Тримедат и Триттико")
        XCTAssertEqual(self.corrected("Пьёт 100 птусин", ["Стоптуссин"]), "Пьёт Стоптуссин")
        // Both parts are ordinary words, so they have to make the listed one letter by letter.
        XCTAssertEqual(self.corrected("ноль паз, ноль фаза"), "Нольпаза, ноль фаза")
        XCTAssertEqual(self.corrected("a drop box", ["Dropbox"]), "a drop box")
        // A tap on one part takes in the other.
        let text = "Пьёт 0 паза", found = self.corrector(own: []).suggestions(at: text.range(of: "паза")!, in: text, count: 1)
        XCTAssertEqual([String(text[found.place])] + found.words, ["0 паза", "Нольпаза"])
    }

    func testANumberBesideAnotherWordStaysANumber() {
        let words = self.medicine + ["Тримедат", "Стопангин", "Семакс", "Трисоль", "Валокордин"]
        for text in ["Давление 12,0 паза", "Осталось 0 пазов", "3 раза в день, 100 грамм", "7 дней по 3 мг", "Добавить 3 соли", "0, паза", "10 паза", "2:0 паза"] {
            XCTAssertEqual(self.corrected(text, words), text)
        }
        XCTAssertEqual(self.corrected("Пьёт валокор 1 раз", words), "Пьёт валокор 1 раз", "A dose is no end of the name before it")
    }

    func testTwoOrdinaryWordsAreNoCaseFormOfAName() {
        XCTAssertEqual(self.corrected("Читал с листа там, где был", ["Листата"]), "Читал с листа там, где был")
        XCTAssertEqual(self.corrected("Пьёт ноль пазу", ["Нольпаза"]), "Пьёт Нольпазу")
    }

    /// A name that recognition does not know comes in Latin letters at times, or half of it does.
    func testThePersonsOwnWordIsFoundInLatinLettersAsWell() {
        let corrector = self.corrector(own: ["Аспенити"])
        XCTAssertEqual(corrector.corrected("Нет, это компания Aspenity."), "Нет, это компания Аспенити.")
        XCTAssertEqual(corrector.corrected("Позвоните в отдел о Spenity"), "Позвоните в отдел Аспенити", "Its first vowel stands apart")
        XCTAssertEqual(corrector.corrected("Это Asпениit"), "Это Аспенити")
        XCTAssertEqual(corrector.corrected("Да, это Aspenity", isUnfinished: true), "Да, это Аспенити")
        XCTAssertEqual(corrector.corrected("Да, это Aspir", isUnfinished: true), "Да, это Aspir", "Not said to the end")
        XCTAssertEqual(corrector.corrected("Our company is Aspenity", isRussian: false), "Our company is Aspenity")
    }

    func testANameRunIntoTheWordBeforeItIsSetApart() {
        let corrector = self.corrector(own: ["Аспенити"])
        XCTAssertEqual(corrector.corrected("с гарантиейAsпениit."), "с гарантией Аспенити.")
        XCTAssertEqual(corrector.corrected("напишите вXиd и гарантиейGoogle"), "напишите вXиd и гарантиейGoogle", "Nobody listed these")
        // A capital letter inside a word shows the same.
        XCTAssertEqual(self.corrected("ИЯторвастатин, нашУрсосан", ["аторвастатин", "Урсосан"]), "И аторвастатин, наш Урсосан")
        // Without a sign of it only the exact word is taken for one.
        XCTAssertEqual(self.corrected("Телмисартан иаторвастатин", ["аторвастатин"]), "Телмисартан и аторвастатин")
        XCTAssertEqual(self.corrected("активейт", ["Кутивейт"]), "активейт")
    }

    /// One Latin letter in a Russian word looks right and yet is another word for a search.
    func testAWordOfBothAlphabetsIsFoundInEveryDictionary() {
        let corrector = self.corrector(own: ["Аспенити"], before: ["аторвастатин"])
        for (text, isUnfinished) in [("Телмисартан и A" + "торвастатин.", false), ("Телмисартан и A" + "торвастатин.", true)] {
            XCTAssertEqual(corrector.corrected(text, isUnfinished: isUnfinished), "Телмисартан и Аторвастатин.")
        }
        XCTAssertEqual(self.corrected("Пьёт aмлодипин"), "Пьёт амлодипин")
    }

    /// A Russian letter in an address makes it another address, so it is not for a dictionary to change.
    func testAnAddressKeepsItsLettersOfBothAlphabets() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "DNS", heardAs: ["днс"]), .init(text: "Zoom", heardAs: ["зум"])])
        let mixed = "DN" + "С"
        for text in ["user@\(mixed).ru", "https://\(mixed).ru/path", "www.\(mixed).ru", "\(mixed).ru", "https://Zoom" + "е.ru/j"] {
            XCTAssertEqual(corrector.corrected(text), text)
        }
        XCTAssertEqual(corrector.corrected("Настрой \(mixed)."), "Настрой DNS.", "Outside an address the word is found as before")
    }

    /// The name of a program is no reason to send a link or a letter somewhere else.
    func testAnAddressInRussianLettersStays() {
        let own = WordDictionaryCorrector(words: [.init(text: "Zoom", heardAs: ["зум"]), .init(text: "Lumeko")])
        let ready = WordDictionaryCorrector(words: [], before: own)
        for address in [
            "https://зуме.com", "user@зуме.com", "зум@почта.рф", "https://зум.рф/j", "https://почта.рф/зум", "www.зум.рф", "info@lumekko.example",
        ] {
            for corrector in [own, ready] { XCTAssertEqual(corrector.corrected("Смотри \(address), в зуме"), "Смотри \(address), в Zoom") }
        }
        XCTAssertEqual(own.corrected("Зайди на зум.рф"), "Зайди на Zoom.рф", "Without such a sign it may be two sentences")
    }

    func testAPersonsRuleForAWordAppliesInsideAReadyMadeName() {
        let ready = WordDictionaryCorrector(words: [.init(text: "Детский мир"), .init(text: "Русский Стандарт", heardAs: ["(в) русском стандарте"])])
        let own = WordDictionaryCorrector(words: [.init(text: "особом", heardAs: ["детском", "детский"]), .init(text: "ГОСТе", heardAs: ["стандарте"])], before: ready)
        XCTAssertEqual(ready.corrected("в детском мире"), "в Детском мире")
        XCTAssertEqual(own.corrected("в детском мире"), "в особом мире")
        XCTAssertEqual(own.corrected("это детский мир"), "это особом мир")
        XCTAssertEqual(ready.corrected("в русском стандарте"), "в Русском Стандарте")
        XCTAssertEqual(own.corrected("в русском стандарте"), "в русском ГОСТе")
        // A rule that only gives the same word its capital letter stands in no name's way.
        let capital = WordDictionaryCorrector(words: [.init(text: "Мир", heardAs: ["мир"])], before: ready)
        XCTAssertEqual(capital.corrected("это детский мир"), "это Детский мир")
    }

    func testAShortNameIsNotCompletedWhenItsRestFollows() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "ЮниКредит Банк", heardAs: ["юникредит"])])
        for (text, right) in [
            ("счёт в юникредит", "счёт в ЮниКредит Банк"), ("в юникредит банке", "в ЮниКредит Банке"), ("юникредит, банк", "ЮниКредит Банк, банк"),
            ("в юникредит банках", "в ЮниКредит банках"), ("Клиенты в ЮниКредит Банках", "Клиенты в ЮниКредит Банках"), ("в юникредитах", "в ЮниКредит Банках"),
        ] {
            XCTAssertEqual(corrector.corrected(text), right)
            XCTAssertEqual(corrector.corrected(right), right, "Nothing is left to correct")
        }
        // The whole name was said, in several words or in one, and the next word is another one.
        let whole = WordDictionaryCorrector(words: [.init(text: "ЮниКредит Банк", heardAs: ["юни кредит банк"]), .init(text: "Ozon Банк", heardAs: ["озонбанк"])])
        XCTAssertEqual(corrector.corrected("ЮниКредит Банк банкам не доверяет"), "ЮниКредит Банк банкам не доверяет")
        XCTAssertEqual(whole.corrected("юни кредит банк банкам не доверяет"), "ЮниКредит Банк банкам не доверяет")
        XCTAssertEqual(whole.corrected("озонбанк банкам не доверяет"), "Ozon Банк банкам не доверяет")
    }

    func testAnExactRuleTakesTheEndingOfAnAbbreviationAway() {
        let corrector = WordDictionaryCorrector(words: [.init(text: "НДС", heardAs: ["НДСа"]), .init(text: "СДЭК")])
        XCTAssertEqual(corrector.corrected("без НДСа из СДЭКа"), "без НДС из СДЭКа", "Without such a rule the ending is right")
    }

    /// There is no list of English words, so one of them has to sound just like the word of a ready-made dictionary.
    func testReadyMadeDictionariesLeaveOtherLatinWordsAlone() {
        let corrector = self.corrector(own: ["Аспенити"], before: ["Аккузид", "Аллегра", "аспирин", "Перфектил", "аспарт"])
        for text in ["He was accused", "Музыка allegro", "Отправь в Google meeting", "It is perfectly fine as part of it"] {
            XCTAssertEqual(corrector.corrected(text), text)
        }
        XCTAssertEqual(corrector.corrected("Принял Aspirin"), "Принял Аспирин")
    }

    private func corrector(own: [String], before others: [String]? = nil) -> WordDictionaryCorrector {
        WordDictionaryCorrector(words: own.map { .init(text: $0) }, before: .init(words: (others ?? self.medicine).map { .init(text: $0) }))
    }

    private func tokens(_ text: String) -> [String] { WordDictionaryCorrector.tokens(in: text).map { String(text[$0]) } }

    private func corrected(_ text: String, _ words: [String]? = nil) -> String {
        WordDictionaryCorrector(words: (words ?? self.medicine).map { .init(text: $0) }).corrected(text)
    }

    // MARK: - Names no list of words knows

    private func own(_ words: [WordDictionaryFile.Word], before lists: [WordDictionaryFile.Word] = []) -> WordDictionaryCorrector {
        WordDictionaryCorrector(words: words, before: WordDictionaryCorrector(words: lists))
    }

    /// Added by hand, so nothing tells how it is heard. See `heardForGigaAM` for where the spellings come from.
    func testAnOwnNameWithACapitalInsideIsKnownInEveryAlphabet() {
        let corrector = self.own([.init(text: "GigaAM")])
        for heard in WordDictionaryLearningTests.heardForGigaAM {
            XCTAssertEqual(corrector.corrected("Сегодня \(heard) пишет текст, \(heard)."), "Сегодня GigaAM пишет текст, GigaAM.")
        }
        XCTAssertEqual(self.own([.init(text: "DeepSeek")]).corrected("Спроси ДИПСИК"), "Спроси DeepSeek")
    }

    func testAnOwnNameTakesNoOtherWords() {
        let corrector = self.own([.init(text: "GigaAM"), .init(text: "DeepSeek"), .init(text: "OpenAI"), .init(text: "ChatGPT")])
        for text in [
            "Гигам и гигами меряют память, пять гигов", "Гагам и гогом", "МГУ, ГМК, ГИМ, ГАИ, ДПСК, ООО и НИИ", "Модель GPT и GGML",
            "Компания GMG Group", "The GGM format", "Пан и ПНИ", "ГИГАНТ МЫСЛИ", "user@GIGM.ru", "https://GGM.ru/ГИГМ",
        ] { XCTAssertEqual(corrector.corrected(text), text) }
        XCTAssertEqual(corrector.corrected("GIGM", isRussian: false), "GIGM", "Only Russian speech has a list of existing words")
    }

    func testANameIsNotChosenBetweenTwoThatSoundAlike() {
        let both = self.own([.init(text: "GigaAM"), .init(text: "GoGaM")])
        XCTAssertEqual(both.corrected("Это ГИГМ"), "Это ГИГМ")
        let learned = self.own([.init(text: "GigaAM", heardAs: ["ГИГМ"]), .init(text: "GoGaM")])
        XCTAssertEqual(learned.corrected("Это ГИГМ"), "Это GigaAM", "The person said which one it is")
    }

    func testAReadyMadeNameStaysWhatItIsBesideAnOwnOne() {
        let corrector = self.own([.init(text: "GigaAM")], before: [.init(text: "ГГМ"), .init(text: "DeepSeek")])
        XCTAssertEqual(corrector.corrected("Фирма ГГМ и модель ГИГМ"), "Фирма ГГМ и модель GigaAM")
        XCTAssertEqual(corrector.corrected("Завод ДИПСК"), "Завод ДИПСК", "Only the person's own names are looked for that way")
    }
}
