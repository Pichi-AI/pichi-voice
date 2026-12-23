@testable import FluidVoice_Debug
import XCTest

/// The medicine dictionary of the mobile app, read from the file it ships with. Its words must restore
/// each other's misspellings and leave right medical words alone.
final class WordDictionaryMedicineTests: XCTestCase {
    private static let file = Result { try WordDictionaryFile(data: source("Sources/Mobile/Resources/medicine.csv")) }

    private static func source(_ path: String) throws -> Data {
        var folder = URL(fileURLWithPath: #filePath)
        repeat {
            folder.deleteLastPathComponent()
            let file = folder.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: file.path) { return try Data(contentsOf: file) }
        } while folder.path != "/"
        throw CocoaError(.fileNoSuchFile)
    }

    private static let dictionary = file.map { WordDictionaryCorrector(words: $0.words) }

    func testTheFileIsCleanAndReadsBackTheSame() throws {
        let file = try Self.file.get()
        XCTAssertGreaterThan(file.words.count, 2500)
        XCTAssertEqual(try WordDictionaryFile(data: file.data()), file)
        XCTAssertEqual(file.words.map(\.text).filter { $0.contains(where: { $0.isNumber || $0 == "\"" }) }, [])
    }

    func testTheNoticeCountsTheSameWords() throws {
        let notice = try String(decoding: Self.source("Sources/Fluid/Resources/Notices/MedicineDictionary-NOTICE.txt"), as: UTF8.self)
        let count = try Self.file.get().words.count.formatted(.number.locale(Locale(identifier: "en_US")))
        XCTAssertTrue(notice.contains("lists \(count) Russian names"), count)
    }

    func testRestoresTypicalMistakes() throws {
        try self.check([
            "Назначили депоглифлазин": "Назначили дапаглифлозин",
            "Пьёт эликвиз, амлодепин с лазортаном": "Пьёт Эликвис, амлодипин с лозартаном",
            "при габалин на ночь, омепрозол утром": "прегабалин на ночь, омепразол утром",
            "после ацетилцетина и мантилуказа": "после ацетилцистеина и монтелукаста",
            // With two vowels lost these sound closer to Простамол and Амиксин.
            "Дайте процтамала, а не амикцин": "Дайте парацетамола, а не амикацин",
            "Для желудка 0 паза и амиепрозол, мазь 3 дерм": "Для желудка Нольпаза и омепразол, мазь Тридерм",
            "телмисартан иаторвастатин. ИЯторвастатин": "телмисартан и аторвастатин. И аторвастатин",
            "Бистоопролол утром, етфармин и доповлифлазин вечером": "Бисопролол утром, метформин и дапаглифлозин вечером",
            "Для желудка нопаза, пьёт нопазу. Но паза": "Для желудка Нольпаза, пьёт Нольпазу. Нольпаза",
            "Амепрозол, аметрозол и амикрозол": "Омепразол, омепразол и омепразол",
            "Aspirin, metformin и xarelto": "Аспирин, метформин и Ксарелто",
        ])
    }

    /// Each of these was once taken for a neighbour, often with another meaning.
    func testLeavesRightWordsAlone() throws {
        try self.check(Dictionary(uniqueKeysWithValues: [
            "Уровень кетонов в моче, гранулоцитоз, тионамиды и рифамицин",
            "Превертебральные ткани, периоральный дерматит, эндооральный доступ",
            "Признаки тропонинемии, участок гиперэхогенен, тиреотропин в норме",
            "Организм иммунен, а машина Солярис продана физам",
            "Ректороманоскоп, эластограф и гастроскоп стоят в кабинете",
            "Антиандрогенный и гестагенный эффект, гликирование белков",
            "Приём 3 раза в день, 100 грамм, 2 таблетки, 0 жалоб, 7 дней, 1 месяц",
            "Миелограмма и паски",
            "Миопатия, гастропротектор и ноотропик, маммограммами, миограмма и цистограмма",
            "Эконазол, диритромицин, гемифлоксацин, стрептозоцин, нандролон и диметикон",
            "Лечение ибандронатом, алендронатом и гиалуронатом, лактобактериями и аспарагиназами",
            // Not listed: another diagnosis, operation or medicine beside a listed one.
            "Спондилёз, выполнен спондилодез. Аппендэктомия, в детстве аденоидэктомия",
            "Нейропатия и энтеропатия, нейтропения и эритропения, ретинопатии и аденопатии нет",
            "Фентанил и суфентанил, ропивакаин и мепивакаин, симвастатин и церивастатин",
        ].map { ($0, $0) }))
    }

    private func check(_ texts: [String: String], line: UInt = #line) throws {
        let dictionary = try Self.dictionary.get()
        for (heard, right) in texts { XCTAssertEqual(dictionary.corrected(heard), right, line: line) }
    }
}
