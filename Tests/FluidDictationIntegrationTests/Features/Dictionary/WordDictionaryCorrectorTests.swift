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

    /// The name of a program is no reason to send a link or a letter somewhere else.
    func testAnAddressInRussianLettersStays() {
        let own = WordDictionaryCorrector(words: [.init(text: "Zoom", heardAs: ["зум"]), .init(text: "Lumeko")])
        let ready = WordDictionaryCorrector(words: [], before: own)
        for address in ["https://зум.com", "user@зум.рф", "зум@почта.рф", "https://зум.рф/j", "https://почта.рф/зум", "www.зум.рф", "info@lumekko.example"] {
            for corrector in [own, ready] { XCTAssertEqual(corrector.corrected("Смотри \(address), наш зум"), "Смотри \(address), наш Zoom") }
        }
        XCTAssertEqual(own.corrected("Зайди на зум.рф"), "Зайди на Zoom.рф", "Without such a sign it may be two sentences")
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
        XCTAssertEqual(corrector.corrected("Телмисартан и A" + "торвастатин."), "Телмисартан и Аторвастатин.")
        XCTAssertEqual(self.corrected("Пьёт aмлодипин"), "Пьёт амлодипин")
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
}
