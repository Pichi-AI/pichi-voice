import Foundation
import XCTest
@testable import PichiTextPrivacy

/// Invented values, written the way a speech model writes them: words, digits, or both.
final class PIIDictatedFieldsTests: XCTestCase {
    /// The part of each line between the marks is personal and has to go whole. The rest has to stay.
    private static let fields: [(PIIKind, [String])] = [
        (.phone, [
            "запишите мой номер «восемь девятьсот двенадцать триста сорок пять шестьдесят семь восемьдесят девять» и до встречи",
            "позвоните мне «восемь девятьсот пять сто одиннадцать двадцать два тридцать три» после обеда",
            "наберите «плюс семь девятьсот три, двести двадцать, десять, сорок пять» вечером",
            "его телефон такой «восемь 903 двести двадцать 10 45» запомните",
            "ватсап у неё «девять один пять ноль ноль ноль один один два два» всё",
            "телефон «8 915 000 11 22» рабочий",
            "мой телефон «восемь девятьсот двенадцать э триста сорок пять шестьдесят семь восемьдесят девять» запишите",
            "номер телефона, «плюс семь, девятьсот двенадцать, ну, триста сорок пять, ноль один, ноль два» запишите",
            "мой телефон «восемь девятьсот двенадцать. триста сорок пять. шестьдесят семь. восемьдесят девять». Двадцать вопросов на потом.",
            "мой телефон «8 912, э, 345 67 89» запишите",
            "мой телефон «восемь девятьсот двенадцать три нуля пять шесть семь восемь» запишите",
            "мой телефон «восемь девятьсот двадцать две семёрки ноль пять шесть семь восемь» запишите",
            "my number is «four one five, um, five five five, oh one two three» thanks",
            "my number is «four one five five five five zero one two three» thanks",
            "call me at «four one five, five five five, oh one two three» tomorrow",
            "my number is «five five five one two three four five six seven», one two three four five six",
            "reach me at «415 555 0123» please",
            "her cell is «plus one four one five five five five zero one nine nine» today",
            "my number is «four four two zero seven nine four six zero nine five eight» thanks",
            "my number is «415 555 oh 123» thanks",
            "my number is «415 555 2 zeros one two» thanks",
            "my number is «415 555 2 zeros 12» thanks",
            "my number is «415 5 hundred fifty five 0123» thanks",
            "мой телефон «восемь девятьсот 12 триста 45 шестьдесят 7 восемьдесят 9» запишите",
            "my number is «4 hundred fifteen 555 0123» thanks",
            "мой телефон «916 123 3 нуля 7» запишите",
            "my number is «415 555 123 oh» thanks",
            "наберите «девять один шесть один два три четыре пять шесть семь» двадцать пять минут",
            "мой телефон «9161234567» 25 числа",
            "мой телефон «восемь девятьсот двенадцать триста сорок пять шестьдесят семь восемьдесят девять» рублей там нет",
        ]),
        (.card, [
            "номер карты «четыре тысячи сто одиннадцать тысяча сто одиннадцать тысяча сто одиннадцать тысяча сто одиннадцать» спасибо",
            "карта «сорок один одиннадцать одиннадцать одиннадцать одиннадцать одиннадцать одиннадцать одиннадцать» спасибо",
            "карта «4111 1111 1111 1112» хотя одна цифра услышана неверно",
            "оплатите с карты «четыре один один один, один один один один, один один один один, один один один один» сегодня",
            "the card number is «four one one one one one one one one one one one one one one one» okay",
            "карта «четыре один один один один один один один один один один один один один один один», пять тысяч снимите",
            "my card is «four one one one, uh, one one one one, uh, one one one one, one one one one» okay",
            "номер карты «сорок один одиннадцать тире одиннадцать одиннадцать тире одиннадцать одиннадцать тире одиннадцать одиннадцать» спасибо",
            "номер карты «четыре два семь шесть один два три четыре пять шесть семь восемь один два семь восемь» рублей там нет",
            "my card is «5555 5555 5555 4440» okay",
            "my card is «four zero zero zero zero zero zero zero zero zero zero zero zero zero zero zero zero zero six» okay",
            "номер карты «4000 0000 0000 0000 006» спасибо",
            "my card is «four zero zero zero zero zero zero zero zero zero zero zero zero zero zero two one one nine» okay",
            "my card is «four zero zero zero, zero zero zero zero, zero zero zero zero, zero zero zero zero, zero zero six» okay",
        ]),
        (.passport, [
            "паспорт серия «сорок пять ноль восемь номер сто двадцать три четыреста пятьдесят шесть» выдан давно",
            "паспорт «сорок пять ноль восемь номер сто двадцать три тысячи четыреста пятьдесят шесть» выдан давно",
            "паспорт «сорок пять ноль восемь сто двадцать три тысячи четыреста пятьдесят шесть» выдан давно",
            "паспорт «45 08 номер 123 тысячи 456» выдан давно",
            "my passport is «one hundred twenty three thousand four hundred fifty six» okay",
            "паспорт «45 08 номер 123456» выдан давно",
            "паспорт «сорок пять ноль восемь, сто двадцать три, четыреста пятьдесят шесть» выдан давно",
            "серия «4508 № 123456» записали",
            "паспорт «сорок пять ноль восемь сто двадцать три четыреста пятьдесят шесть», два года назад",
            "my passport number is «five three one two three four five six seven» okay",
        ]),
        (.snils, [
            "снилс «сто двенадцать двести тридцать три четыреста сорок пять девяносто пять» записали",
            "снилс «сто двенадцать двести тридцать три четыреста сорок пять девяносто пять», один раз повторю",
            "вот снилс «сто сорок шесть восемьсот семьдесят четыре шестьсот восемьдесят. девять сорок восемь» готово",
            "снилс «сто двенадцать тире двести тридцать три тире четыреста сорок пять девяносто пять» записали",
            "мой снилс «112 233 445 95» записали",
            "мой снилс «сто 12 двести 33 четыреста 45 девяносто 5» записали",
        ]),
        (.inn, [
            "инн «семьдесят семь ноль семь ноль восемь тридцать восемь девяносто три» проверили",
            "инн «семь семь ноль семь ноль восемь три восемь девять три», пять лет назад получил",
            "инн у меня «семь семь ноль семь, э, ноль восемь три восемь девять три» проверили",
            "инн компании «77 07 08 38 93» проверили",
            "инн «пятьсот сто семьсот тридцать два двести пятьдесят девять» проверили",
        ]),
        (.identifier, ["my social security number is «one hundred 23 forty 5 sixty seven eighty nine» okay",
                       "social security number is «one two three four five six seven eight nine» okay",
                       "my social security number is «one two three four five six seven eight nine», one more time", "ssn «123-45-6789» okay"]),
        (.account, [
            "расчётный счёт «40702 810 9 0000 0001234» в банке",
            "номер счёта «сорок семь ноль два восемьсот десять девять ноль ноль ноль один два три четыре» в банке",
            "account number «one two three four five six seven eight nine» thanks",
        ]),
        (.secret, [
            "пин-код «четыре восемь один пять» никому не говорите",
            "код из смс «сорок восемь пятнадцать» никому не говорите",
            "cvv «один два три» никому не говорите",
            "пароль «один два три четыре пять шесть» никому не говорите",
            "the pin is «four eight one five» okay",
            "my pin is «double 5 double 1» okay",
            "my pin is «1234» okay, oh, 5 people came",
        ]),
        (.birthDate, [
            "родился «пятнадцатого марта тысяча девятьсот восемьдесят пятого» года в Твери",
            "дата рождения «третье мая две тысячи первого» года",
            "дата рождения «пятнадцать ноль три тысяча девятьсот восемьдесят пять» верно",
            "она родилась «двадцать первого июня двухтысячного» года",
            "день рождения «двадцать пятого декабря» отметим",
            "родилась она «двадцать первого декабря, вот, тысяча девятьсот девяносто пятого» в Самаре",
            "сын родился «двадцать пятого ноября. тысяча девятьсот шестидесятого» в Казани",
            "родилась «21 июня 1990» года",
            "I was born on «March fifteenth nineteen eighty five» in Ohio",
            "born «March 15, 1985» in Ohio",
            "date of birth «the fifteenth of May two thousand one» okay".replacingOccurrences(of: "«the ", with: "the «"),
            "my birthday is «June 21st» okay",
        ]),
        (.address, [
            "живу по адресу «улица Ленина дом десять квартира пять» рядом с парком",
            "мой адрес город Тверь «улица Мира, дом двадцать пять, корпус два, квартира сто три» рядом с парком",
            "я живу на «улице Гагарина дом 14» рядом с парком",
            "он прописан на «Тверской улице, дом 7, квартира 12» рядом с парком",
            "он прописан «улица Кирова дом 139 квартира восемьдесят шесть» с детства",
            "мой адрес «улица Мира 25» запишите",
            "живу на «улице Ленина пять» уже давно",
            "я живу «улица Пушкина, э, дом тридцать шесть, ну, квартира сто семьдесят пять» заходите",
            "я живу «улица Лесная дом 69. Квартира восемьдесят два» заходите",
            "доставка на «проспект Мира, 101, квартира 15» завтра",
            "встретимся «улица Садовая дом 3 квартира 8» завтра",
            "my home address is «1600 Maple Street, apartment 12» near the park",
            "she lives at «twenty five Oak Avenue» near the park",
            "deliver it to «742 Evergreen Terrace» near the park",
        ]),
    ]

    func testDictatedFieldsGoWholeAndTheRestStays() throws {
        for (kind, lines) in Self.fields {
            for line in lines {
                let (text, value) = try self.read(line)
                let result = try PIIRedactor.redact(text, ner: [])
                let expected = text.replacingOccurrences(of: value, with: kind.placeholder)
                XCTAssertEqual(result.text, expected, line)
            }
        }
    }

    /// The speech model chooses for each word whether it writes a digit, so every choice has to hide the whole number.
    func testAPhoneIsHiddenInEveryMixOfWordsAndDigits() throws {
        let digits = ["four": "4", "one": "1", "five": "5", "two": "2", "seven": "7",
                      "девять": "9", "шесть": "6", "два": "2", "три": "3", "семь": "7"]
        for (cue, spoken, rest) in [("my number is ", "four one five double five two zeros oh one seven", " thanks"),
                                    ("мой телефон ", "девять один шесть два три нуля семь семь два", " запишите")] {
            let words = spoken.split(separator: " ").map(String.init), places = words.indices.filter { digits[words[$0]] != nil }
            for choice in 0..<(1 << places.count) {
                var written = words
                for (bit, place) in places.enumerated() where choice & (1 << bit) != 0 { written[place] = digits[words[place]] ?? "" }
                let text = cue + written.joined(separator: " ") + rest
                XCTAssertEqual(try PIIRedactor.redact(text, ner: []).text, cue + PIIKind.phone.placeholder + rest, text)
            }
        }
    }

    func testOrdinaryNumbersStay() throws {
        for text in [
            "встреча пятнадцатого марта в десять тридцать", "купили двадцать пять стульев по три тысячи пятьсот рублей",
            "назначили сто двадцать пять миллиграммов два раза в день", "в двух тысячах случаев из десяти тысяч",
            "партия семь девятьсот шестнадцать сто двадцать три сорок пять шестьдесят семь",
            "серия из пяти встреч и ещё десять звонков", "первый, второй и третий пункты плана",
            "раз, два, три, четыре, пять, шесть, семь, восемь, девять, десять", "набрали двенадцать человек за три недели",
            "карта проекта на две тысячи двадцать седьмой год", "счёт был три два в нашу пользу",
            "магазин на улице Ленина дом 5 закрыт", "адрес сайта найдите сами", "счёт на пятьсот тысяч рублей",
            "we met on March fifteenth at ten thirty", "twenty five people came and one hundred stayed",
            "version two point five ships in may", "one of the three cards on the board", "call me in twenty minutes",
            "the company was founded in nineteen eighty five", "on the one hand it works",
            "картридж стоит две тысячи пятьсот, три тысячи, четыре тысячи, пять тысяч",
            "карта стоит две тысячи пятьсот, три тысячи, четыре тысячи, пять тысяч",
            "набери обороты: тысяча двести, тысяча триста, тысяча четыреста рублей",
            "Мы переехали на новый проспект лекарств 5 штук", "Адрес доставки уточним, в проезд входит 2 поездки",
            "Я живу рядом, там площадь Ленина 5 минут пешком",
            "Живу на улице Ленина 5 лет", "мы живём на проспекте Мира 10 новых домов от вас",
            "I moved 3 meetings to make way for the others", "I live 5 miles up the road", "she lives 10 minutes from the place",
            "the package was delivered 2 days ahead of the way we planned", "we ship 5 versions in one way",
            "delivery in 2 days is the only way", "pin the 2025 roadmap",
            "сотовый оператор поднял тариф с 450 550 650 750",
            "позвоните в сервис, артикул двенадцать тридцать четыре пятьдесят шесть семьдесят восемь девяносто",
            "this account had 1200 1300 1400 signups", "account 2023 2024 2025 results",
            "пришли в пять. двенадцать человек ждали", "купили три. Пять вернули, ну, две оставили",
            "room 101 is on the first floor", "please address the two issues first",
        ] { XCTAssertEqual(try PIIRedactor.redact(text, ner: []).text, text, text) }
    }

    func testTheSourceWordsOfAMaskAreExact() throws {
        let value = "плюс семь девятьсот двенадцать, триста сорок пять, шестьдесят семь, восемьдесят девять"
        let text = "🙂 Телефон Ёлкиной: " + value + ". Двадцать вопросов на потом."
        let result = try PIIRedactor.redact(text, ner: [])
        XCTAssertEqual(result.spans.map(\.range).last, (text as NSString).range(of: value))
        XCTAssertTrue(result.text.hasSuffix("[ТЕЛЕФОН]. Двадцать вопросов на потом."), result.text)
        XCTAssertEqual(try PIIRedactor.redact(result.text, ner: []).text, result.text)
    }

    /// The live text is checked again and again: a long row of numbers must not hold it up.
    func testALongRowOfNumbersTakesNoLongerThanItsLength() throws {
        for piece in ["один два три ", "a'"] {
            let text = String(repeating: piece, count: 16_000 / piece.utf16.count), begin = Date()
            _ = try PIIRedactor.redact(text, ner: [])
            XCTAssertLessThan(Date().timeIntervalSince(begin), 3, piece)
        }
    }

    func testNumberWordsBecomeTheDigitsThatWereSaid() throws {
        for (said, written) in [
            ("сорок пять ноль восемь", "45 0 8"), ("тысяча девятьсот восемьдесят пятого", "1985"), ("две тысячи первый", "2001"),
            ("двухтысячного", "2000"), ("сто двадцать три четыреста пятьдесят шесть", "123 456"), ("двадцать двадцать", "20 20"),
            ("три пять", "3 5"), ("сто пять", "105"), ("nineteen eighty-five", "19 85"), ("double five triple oh one", "55 000 1"),
            ("one hundred and twenty three", "123"), ("восемь 903 двести двадцать 10", "8 903 220 10"), ("пятнадцатого третьего", "15 3"),
            ("две тысячи пятьсот, три тысячи", "2500 3000"), ("сто двадцать три тысячи четыреста пятьдесят шесть", "123456"),
            ("123 тысячи 456", "123456"), ("девятьсот двенадцать три нуля пять", "912 000 5"), ("двадцать три нуля", "20 000"),
            ("две семёрки", "77"), ("one hundred 23 forty 5", "123 45"), ("сорок 5 6", "45 6"), ("сорок, 5", "40 5"),
            ("сорок 05", "40 05"), ("двадцать 2 нуля", "20 00"), ("две тысячи 5", "2005"), ("сто 23 тысячи 456", "123456"), ("восемь, э, ну, девять", "8 9"), ("восемь. девять", "8 9"), ("912 э 345", "912 345"),
            ("э, восемь домов э пять", " 8 домов 5"), ("до нуля пять", "до нуля 5"),
        ] { XCTAssertEqual(try XCTUnwrap(PIISpokenNumbers(said)).text, written, said) }
        XCTAssertNil(PIISpokenNumbers("встреча 15 марта and more"))
    }

    private func read(_ line: String) throws -> (String, String) {
        let parts = line.components(separatedBy: CharacterSet(charactersIn: "«»"))
        XCTAssertEqual(parts.count, 3, line)
        return (parts.joined(), parts[1])
    }
}
