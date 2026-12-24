@testable import FluidVoice_Debug
import XCTest

/// The dictionaries of companies and of office talk of the mobile app, read from the files they ship with. A name is
/// written the way its owner does, and the ordinary word that sounds the same stays.
final class WordDictionaryNamesTests: XCTestCase {
    private static func file(_ name: String) -> Result<WordDictionaryFile, Error> {
        Result { try WordDictionaryFile(data: WordDictionaryMedicineTests.source("Sources/Mobile/Resources/\(name).csv")) }
    }

    private static let companies = file("companies"), medicine = file("medicine"), office = file("office")
    /// All dictionaries at once, in the order the app joins them.
    private static let dictionary = Result {
        try WordDictionaryCorrector(words: companies.get().words + medicine.get().words + office.get().words)
    }

    func testTheFilesAreCleanAndReadBackTheSame() throws {
        for file in try [Self.companies.get(), Self.office.get()] {
            XCTAssertGreaterThan(file.words.count, 700)
            XCTAssertEqual(try WordDictionaryFile(data: file.data()), file)
            let folded = file.words.map { WordDictionaryIndex.folded($0.text) }
            XCTAssertEqual(folded, folded.sorted(), "In alphabetical order a new name finds its place")
            XCTAssertEqual(Set(folded).count, folded.count)
        }
    }

    func testTheNoticeCountsTheSameWords() throws {
        let notice = try String(decoding: WordDictionaryMedicineTests.source("Sources/Fluid/Resources/Notices/NameDictionaries-NOTICE.txt"), as: UTF8.self)
        for file in try [Self.companies.get(), Self.office.get()] { XCTAssertTrue(notice.contains("lists \(file.words.count) names"), "\(file.words.count)") }
    }

    /// A word may stand in several dictionaries, but it is written one way, and a mishearing means one word.
    func testTheDictionariesAgree() throws {
        var written: [String: String] = [:], heard: [String: String] = [:]
        for word in try Self.companies.get().words + Self.medicine.get().words + Self.office.get().words {
            let folded = WordDictionaryIndex.folded(word.text)
            XCTAssertEqual(written[folded] ?? word.text, word.text)
            written[folded] = word.text
            for form in word.heardAs.map(WordDictionaryIndex.folded) {
                XCTAssertEqual(heard[form] ?? word.text, word.text, form)
                heard[form] = word.text
            }
        }
        // The vitamin Ревит and the program Revit sound the same, so the first dictionary that is on decides.
        for (form, word) in heard where form != "ревит" { XCTAssertEqual(written[form] ?? word, word, "\(form) is a listed word itself") }
    }

    /// "Телега" is a cart and "телеграмма" a telegram, unless the word before them speaks of the program.
    func testTelegramIsNoTelegramOnPaperAndNoCart() throws {
        let corrector = try Self.dictionary.get()
        for text in ["Пришла телеграмма", "Отправили пять телеграмм", "Получил телеграмму", "Ехал на телеге", "Старая телега"] {
            XCTAssertEqual(corrector.corrected(text), text)
        }
        for (text, right) in [
            "напиши в телеграм": "напиши в Telegram", "написал в телеграмме": "написал в Telegram", "скинь в телегу": "скинь в Telegram",
            "ссылка из телеги": "ссылка из Telegram", "удобно пользоваться телеграммом": "удобно пользоваться Telegram", "наш телеграмм канал": "наш Telegram-канал",
        ] { XCTAssertEqual(corrector.corrected(text), right) }
    }

    /// Some programs are heard as ordinary Russian words, which stay unless the word before tells.
    func testMetalSnakeAndPoemAreNoPrograms() throws {
        let corrector = try Self.dictionary.get()
        for text in [
            "В сплав добавили хром", "Прочитал сонет Шекспира", "Написал новый опус", "В зоопарке живёт питон",
            "Поехали на сафари", "Были в сафари-парке", "Поставь тильду перед именем файла", "Освоил новую асану",
        ] { XCTAssertEqual(corrector.corrected(text), text) }
        for (text, right) in [
            "открой в хроме и в сафари": "открой в Chrome и в Safari", "настройки хрома": "настройки Chrome", "гугл хром": "Google Chrome",
            "скрипт на питоне": "скрипт на Python", "запусти на опусе": "запусти на Opus", "клод опус или клод сонет": "Claude Opus или Claude Sonnet",
            "сайт на тильде": "сайт на Tilda", "задача в асане": "задача в Asana", "запусти в докере": "запусти в Docker",
        ] { XCTAssertEqual(corrector.corrected(text), right) }
    }

    /// A short name in a list keeps the ends of longer words from being joined: with the buses ПАЗ in it "0 паз" was no Нольпаза.
    func testANameFromTheListsBreaksNoWordOfThePerson() throws {
        let corrector = try WordDictionaryCorrector(words: [.init(text: "Нольпаза")], before: Self.dictionary.get())
        for heard in ["0 паз", "ноль паз", "0 паза", "ноль паза"] {
            XCTAssertEqual(corrector.corrected("Назначили \(heard) утром"), "Назначили Нольпаза утром", heard)
        }
    }

    func testWritesCompaniesAsTheyAreWritten() throws {
        try self.check([
            "Заказал на озоне и на вайлдберриз, забрал в пятёрочке": "Заказал на Ozon и на Wildberries, забрал в Пятёрочке",
            "Едем на камазе в детский мир": "Едем на КамАЗе в Детский мир",
            "Купил в магните и в перекрёстке, а карту мир забыл": "Купил в Магните и в Перекрёстке, а карту Мир забыл",
            "Счёт в альфа банке, в т банке и в сбере": "Счёт в Альфа-Банке, в Т-Банке и в Сбере",
            "Работаю в газпроме, раньше в роснефти и ростелекоме": "Работаю в Газпроме, раньше в Роснефти и Ростелекоме",
            "Самокат от вуш, такси через яндекс го": "Самокат от Whoosh, такси через Яндекс Go",
            "Поел во вкусно и точка, потом в бургер кинге": "Поел во Вкусно и точка, потом в Бургер Кинге",
            "Езжу на тойоте, раньше был хёндай солярис": "Езжу на Toyota, раньше был Hyundai Solaris",
            "Приказ минтруда вышел, вклад на финуслугах": "Приказ Минтруда вышел, вклад на Финуслугах",
            "Отправил сдэком, страховка в согазе, новость от тасса": "Отправил СДЭКом, страховка в СОГАЗе, новость от ТАССа",
            "Показали на первом канале, прилетели во внуково": "Показали на Первом канале, прилетели во Внуково",
        ])
    }

    func testWritesOfficeTalkAsItIsWritten() throws {
        try self.check([
            "Кинь в слак, созвон в зуме, запись в телеге": "Кинь в Slack, созвон в Zoom, запись в Telegram",
            "Спроси у чата джипити или в перплексити": "Спроси у ChatGPT или в Perplexity",
            "Тикет в жире, код на гитхабе, доска в миро": "Тикет в Jira, код на GitHub, доска в Miro",
            "Таблица в экселе, письмо в аутлуке, файл в гугл доках": "Таблица в Excel, письмо в Outlook, файл в Google Docs",
            "Клиент в битрикс двадцать четыре и в амо црм": "Клиент в Битрикс24 и в amoCRM",
            "Обсудим кипиай, у них эйчар и айти": "Обсудим KPI, у них HR и IT",
            "Задиплоили и пофиксили, созвон в контур-толке": "Задеплоили и пофиксили, созвон в Контур.Толке",
            "Настроили и венты, готовы дата сеты и чек листы": "Настроили ивенты, готовы датасеты и чек-листы",
            "Проверь по госту, в сбисе и в зупе, номер снилса": "Проверь по ГОСТу, в СБИСе и в ЗУПе, номер СНИЛСа",
            "Кэш в редисе, сервер в авс, посчитал авс анализ": "Кэш в Redis, сервер в AWS, посчитал ABC-анализ",
        ])
    }

    /// Each of these holds a word that is also a name.
    func testLeavesOrdinaryWordsAlone() throws {
        try self.check(Dictionary(uniqueKeysWithValues: [
            "Магнит на холодильнике, перекрёсток у дома, лента для посылки",
            "Мы на перекрёстке, в ленте новостей, на заре, в мире",
            "Мир и точка, победа за нами, самолёт взлетел, чижик пел",
            "Процент жира, канва рассказа, курсор мигает, компас в кармане",
            "Макс приехал из Самары, Альбина и Зара дома",
            "Рои пчёл, зумеры и айфоны, вебинар прошёл",
            "Он пофиксит, мы задеплоим, она апрувнула",
            "Новый сапборд, помидоры черри, киви и халва",
            "Content is king, it doesn't matter, the max price",
            "Купил футболку с принтом, остался без нала, приезжай в мой офис",
            "Работа России в ООН, никто из одноклассников, поймать дзен",
            "Это первый канал продаж, а на тв три канала",
            "У Сони день рождения, Никола Тесла и Генри Форд, опыт ин витро",
            "Поговорим о зоне отдыха, один из тех долгов, ногти с лаком",
            "Завтра Sprint Planning, потом Net Profit",
        ].map { ($0, $0) }))
    }

    private func check(_ texts: [String: String], line: UInt = #line) throws {
        let dictionary = try Self.dictionary.get()
        for (heard, right) in texts { XCTAssertEqual(dictionary.corrected(heard), right, line: line) }
    }
}
