import Foundation
import os

/// Stable identifiers and placeholders, carried over from Pichi Transcribe.
/// General dates, organizations, locations, drug names and ordinary numbers are
/// deliberately excluded from this privacy policy.
public enum PIIKind: String, CaseIterable, Sendable, Codable {
    case person = "PER", phone = "PHONE", email = "EMAIL", card = "CARD"
    case passport = "PASSPORT", snils = "SNILS", inn = "INN", birthDate = "DOB"
    case address = "ADDRESS", account = "ACCOUNT", identifier = "NUMBER"
    case login = "LOGIN", secret = "SECRET"
    public var placeholder: String {
        switch self {
        case .person: "[ИМЯ]"
        case .phone: "[ТЕЛЕФОН]"
        case .email: "[EMAIL]"
        case .card: "[КАРТА]"
        case .passport: "[ПАСПОРТ]"
        case .snils: "[СНИЛС]"
        case .inn: "[ИНН]"
        case .birthDate: "[ДАТА_РОЖДЕНИЯ]"
        case .address: "[АДРЕС]"
        case .account: "[СЧЁТ]"
        case .identifier: "[НОМЕР]"
        case .login: "[ЛОГИН]"
        case .secret: "[СЕКРЕТ]"
        }
    }
    var priority: Int {
        switch self {
        case .email, .secret: 9
        case .card, .account: 8
        case .phone: 7
        case .address, .passport, .snils: 6
        case .inn, .birthDate, .login: 5
        case .person: 4
        case .identifier: 1
        }
    }
}

public struct PIIRedactionResult: Sendable, Equatable {
    public let text: String
    public let counts: [PIIKind: Int]
    public let spans: [PIIRedactedSpan]
    // Raw strings and canonical identifiers intentionally do not escape the
    // detector. A checkpoint/export cannot accidentally serialize a recovery map.
}

public struct PIIRedactedSpan: Sendable, Equatable {
    public let range: NSRange
    public let replacement: String
    /// Full source match of a validated contextual field. This is evidence for
    /// its cue only, not permission to publish unmasked words within the context.
    public let resolvedContextRange: NSRange?
    init(range: NSRange, replacement: String, resolvedContextRange: NSRange? = nil) {
        self.range = range; self.replacement = replacement; self.resolvedContextRange = resolvedContextRange
    }
}

struct PIIDetection: Sendable {
    var range: NSRange
    let kind: PIIKind
    let contextual: Bool
    var resolvedContextRange: NSRange? = nil
    var priority: Int { kind.priority + (contextual ? [.passport: 2, .snils: 2, .account: 1][kind] ?? 0 : 0) }
}

public enum PIIRedactor {
    // Canonical PAN detection and provisional admission must agree on explicit
    // amounts. A currency unit is quantity evidence, not a drug/name qualifier.
    static let quantityUnitPattern = #"^\s*(?:[.,]\d{1,2}\s*)?(?:₽|руб(?:лей|ля|ль)?\.?|доллар(?:ов|а)?|евро|USD|RUB|EUR|мг|мкг|мл|mg|mcg|ml|грамм(?:ов|а)?|килограмм(?:ов|а)?|единиц(?:ы|а)?|шт\.?)(?![\p{L}\p{N}])"#
    static let quantityUnitWords = Set("мг мкг мл г mg mcg ml gram grams единиц единицы ед iu".split(separator: " ").map(String.init))
    static let unambiguousDoseUnitWords = quantityUnitWords.subtracting(["г", "ед", "единиц", "единицы"])
    private static let boundary = #"(?<![\p{L}\p{N}])"#
    private static let end = #"(?![\p{L}\p{N}])"#
    // The same field cue owns durable masks and unfinished-preview admission.
    static let loginCuePattern = #"(?:логин|username|login)(?:\s+(?:для\s+(?:входа|доступа)|в\s+систему))?"#
    static let secretCuePattern = #"(?:пароль|секретный\s+ключ|password|api\s+key)(?:\s+(?:для\s+(?:входа|доступа)|от\s+аккаунта))?"#
    // These are precision guards also present in the Transcribe detector. They
    // are not a name dictionary or a substitute for real token classification.
    private static let nonNames = Set("аспирин инсулин витамин пенициллин анальгин метформин оземпик лизиноприл метотрексат дофамин серотонин адреналин мелатонин кофеин никотин протеин проверь проведи изучите сделай готов хорошо спасибо здравствуйте русский английский".split(separator: " ").map(String.init))

    /// Reuse the existing durable precision guard at the preview boundary too.
    /// A known ordinary word cannot become an unresolved name solely because
    /// the same NER evaluation labels it PER in a longer meeting context.
    static func isKnownNonPersonWord(_ word: String) -> Bool {
        self.nonNames.contains(word.lowercased())
    }

    /// Positive grammatical evidence, not a medication dictionary: exactly one
    /// word explicitly introduced as a drug and immediately qualified by a dose.
    /// Bare quantities and recipient/patient constructions grant no exclusion.
    static func medicationQualifiedWords(in text: String, personRanges: [NSRange]) throws -> Set<NSRange> {
        let source = text as NSString
        let pattern = #"(?<![\p{L}\p{N}])(?:препарат(?:а|у|ом|е|ы|ов|ам|ами|ах)?|лекарств(?:о|а|у|ом|е)|drug|medication|medicine)\s*[:=]?\s+([\p{L}][\p{L}\p{M}'-]{2,63})\s+(\d{1,4}(?:[.,]\d{1,3})?)(?![\d.,])"#
        let medication = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        let quantityUnit = try NSRegularExpression(pattern: Self.quantityUnitPattern, options: [.caseInsensitive])
        var qualified: Set<NSRange> = []
        for match in medication.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let wordRange = match.range(at: 1)
            let word = source.substring(with: wordRange)
            guard !PIIRussianNameHeuristics.hasGivenNameEvidence(word),
                  !personRanges.contains(where: { NSIntersectionRange($0, wordRange).length > 0 }) else { continue }
            let amount = source.substring(with: match.range(at: 2)).replacingOccurrences(of: ",", with: ".")
            guard let value = Double(amount), value.isFinite, value > 0 else { continue }
            let suffix = source.substring(from: NSMaxRange(match.range(at: 2)))
            guard let unit = quantityUnit.firstMatch(in: suffix, range: NSRange(location: 0, length: suffix.utf16.count)),
                  Self.unambiguousDoseUnitWords.contains((suffix as NSString).substring(with: unit.range)
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else { continue }
            qualified.insert(wordRange)
        }
        return qualified
    }

    public static func redact(_ text: String, ner: [PIINERSpan]) throws -> PIIRedactionResult {
        guard text.utf16.count <= PIIWordPieceTokenizer.maximumInputUTF16 else { throw TextPrivacyError.inputTooLong }
        let cards = try paymentCards(in: text)
        var entities = try structured(text, cards: cards.detections) + spokenFields(in: text) + PIIRussianNameHeuristics.detect(text)
        let medicationWords = try Self.medicationQualifiedWords(in: text,
            personRanges: entities.filter { $0.kind == .person }.map(\.range))
        let utf16 = Array(text.utf16)
        for span in ner {
            guard span.range.location >= 0, span.range.length > 0,
                  span.range.location <= utf16.count, span.range.length <= utf16.count - span.range.location,
                  validBoundary(span.range.location, utf16), validBoundary(NSMaxRange(span.range), utf16),
                  let range = Range(span.range, in: text), span.score.isFinite, (0...1).contains(span.score) else { throw TextPrivacyError.invalidSpan }
            guard span.score >= 0.5 else { continue }
            if span.label != "PER" {
                if let kind = typedKind(for: span, in: text) {
                    if let range = Self.cardNERPrecisionRange(span, explicitAmounts: cards.explicitAmounts) {
                        entities.append(.init(range: range, kind: kind, contextual: false))
                    }
                }
                continue
            }
            if medicationWords.contains(span.range) { continue }
            let value = String(text[range])
            let letters = value.unicodeScalars.filter { CharacterSet.letters.contains($0) }
            guard letters.count >= 3 else { continue }
            let words = value.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased() }
            guard !words.contains(where: self.isKnownNonPersonWord) else { continue }
            if words.count == 1, letters.count < 4, span.score < 0.9 { continue }
            // Mixed alphabets inside one word are common ASR transliteration
            // debris. Separate RU/EN words are still valid mixed-language text.
            if words.contains(where: { word in
                word.range(of: "[A-Za-z]", options: .regularExpression) != nil && word.range(of: "[А-Яа-яЁё]", options: .regularExpression) != nil
            }) { continue }
            entities.append(.init(range: span.range, kind: .person, contextual: false))
        }
        let merged = merge(entities)
        var output = ""
        var position = 0
        var counts: [PIIKind: Int] = [:]
        let source = text as NSString
        for entity in merged {
            output += source.substring(with: NSRange(location: position, length: entity.range.location - position))
            output += entity.kind.placeholder
            counts[entity.kind, default: 0] += 1
            position = NSMaxRange(entity.range)
        }
        output += source.substring(from: position)
        return .init(text: output, counts: counts, spans: merged.map {
            .init(range: $0.range, replacement: $0.kind.placeholder, resolvedContextRange: $0.resolvedContextRange)
        })
    }

    /// The patterns are fixed and every piece of live text asks for all of them: each is compiled once.
    private static let expressions = OSAllocatedUnfairLock(initialState: [String: NSRegularExpression]())
    private static func expression(_ pattern: String) throws -> NSRegularExpression {
        if let known = self.expressions.withLock({ $0[pattern] }) { return known }
        let made = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        self.expressions.withLock { $0[pattern] = made }
        return made
    }

    /// The same rules over the numbers that were said in words. Without a field cue such a number is an
    /// ordinary quantity, unless it is long enough and right for a payment card.
    private static func spokenFields(in text: String) throws -> [PIIDetection] {
        guard let numbers = PIISpokenNumbers(text) else { return [] }
        var found = try self.structured(numbers.text, cards: [], onlyNumbers: true, pauses: numbers.pauses)
        // A card named as one has its exact end. Numbers around it can make another valid row by chance.
        let named = found.filter { $0.kind == .card }.map(\.range)
        found += try self.paymentCards(in: numbers.text).detections.filter { card in
            let value = (numbers.text as NSString).substring(with: card.range)
            return Self.digits(value).count >= 15 && Self.isNotPrices(value) && !named.contains { NSIntersectionRange($0, card.range).length > 0 }
        }
        return found.compactMap { found in
            guard numbers.isSpoken(found.range), found.contextual || found.kind == .card else { return nil }
            var entity = found
            entity.range = numbers.source(of: found.range)
            entity.resolvedContextRange = found.resolvedContextRange.map(numbers.source)
            return entity
        }
    }

    /// "две тысячи пятьсот, три тысячи, четыре тысячи" are prices.
    private static func isNotPrices(_ value: String) -> Bool {
        let groups = value.split(whereSeparator: { !$0.isNumber })
        return groups.count < 2 || !groups.allSatisfy { $0.count > 2 && $0.hasSuffix("00") }
    }

    /// "450 550 650 750" are prices, "2023 2024 2025" are years. Groups of a phone or an account do not go like this.
    private static func isNotAList(_ value: String) -> Bool {
        guard self.isNotPrices(value) else { return false }
        let groups = value.split(whereSeparator: { !$0.isNumber }), numbers = groups.compactMap { Int($0) }
        guard groups.count > 2, numbers.count == groups.count, groups.allSatisfy({ $0.count > 2 && $0.count == groups[0].count }) else { return true }
        let steps = zip(numbers.dropFirst(), numbers).map { $0 - $1 }
        return !(steps.allSatisfy { $0 == 1 } || numbers.allSatisfy { $0 % 10 == 0 } && (steps.allSatisfy { $0 > 0 } || steps.allSatisfy { $0 < 0 }))
    }

    /// The number of goods or of an order comes right after such a word, also where a phone was spoken of before.
    private static let notAnOrder = #"(?<!(?:артикул[а-я]{0,3}|номер заказа|заказ номер|код товара|sku|order number)[ :№#]{1,3})"#

    private static func structured(_ text: String, cards: [PIIDetection], onlyNumbers: Bool = false,
                                   pauses: Set<Int> = []) throws -> [PIIDetection] {
        // Said numbers have no such clear end as a row of digits. `dictatedFields` knows how long each one is.
        var entities: [PIIDetection] = []
        func matches(_ pattern: String, _ kind: PIIKind, capture: Int = 0, contextual: Bool = false,
                     validate: ((String) -> Bool)? = nil) throws {
            let regex = try Self.expression(pattern)
            let source = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                let range = match.range(at: capture)
                guard range.location != NSNotFound, range.length > 0, Range(range, in: text) != nil else { continue }
                if let validate, !validate(source.substring(with: range)) { continue }
                entities.append(.init(range: range, kind: kind, contextual: contextual,
                                      resolvedContextRange: capture > 0 ? match.range : nil))
            }
        }
        if !onlyNumbers { try matches(#"[\p{L}\p{N}._%+-]+@[\p{L}\p{N}.-]+\.[\p{L}]{2,}"#, .email) }
        // Preserve exact ASR offsets rather than reconstructing an address.
        // Spoken separators are permitted only inside a complete email grammar.
        let emailAtom = #"[\p{L}\p{N}_%+-]+"#
        let emailJoin = #"(?:\.|\s+(?:точка|dot|дефис|hyphen|минус|нижнее\s+подч[её]ркивание|underscore|плюс|plus)\s+)"#
        let domainJoin = #"(?:\.|\s+(?:точка|dot)\s+)"#
        // A long row of numbers makes this pattern slow, and an address has nothing to gain from digits.
        if !onlyNumbers {
            try matches(boundary + emailAtom + "(?:" + emailJoin + emailAtom + #"|\s+\d+)*[\s,;]*(?:@|собака|собачка|sobaka|sobachka|at)[\s,;]*[\p{L}\p{N}-]+(?:"# + domainJoin + #"[\p{L}\p{N}-]+)*"# + domainJoin + #"(?:com|net|org|info|biz|dev|app|io|me|su|ru|рф|ком|ру)"# + end, .email)
        }
        try matches(#"(?:\+\s?7|(?<!\d)[78])(?:[\s()-]*\d){10}(?!\d)"#, .phone)
        try matches(#"\+\d{1,3}(?:[\s()-]*\d){8,12}(?!\d)"#, .phone)
        try matches(boundary + #"9(?:[\s()-]*\d){9}(?!\d)"#, .phone)
        try matches(boundary + #"(?:телефон[а-яё]*|тел\.?|позвон[а-яё]*|мобильн[а-яё]*|phone|call)\s*[:=]?\s*((?<!\d)\d(?:[ -]?\d){4,6}(?![ -]?\d))"#, .phone, capture: 1, contextual: true)
        entities += try spokenPhones(in: text)
        try matches(boundary + #"\d{3}-\d{3}-\d{3}[ -]?\d{2}"# + end, .snils, validate: { snilsValid(digits($0)) })
        if !onlyNumbers { try matches(#"снилс[^\d]{0,25}?((?<!\d)\d(?:[ -]?\d){8,10}(?![ -]?\d))"#, .snils, capture: 1, contextual: true) }
        if !onlyNumbers { try matches(#"(?:паспорт[а-яё]*|сери[яи]|passport)[^.]{0,30}?((?<!\d)\d(?:\s?\d){5,9}(?!\s?\d))"#, .passport, capture: 1, contextual: true) }
        if !onlyNumbers { try matches(boundary + #"инн[^\d]{0,15}(\d{12}|\d{10})"# + end, .inn, capture: 1, contextual: true) }
        try matches(boundary + #"(?:\d{12}|\d{10})"# + end, .inn, validate: { innValid(digits($0)) })
        try matches(#"(?:родил[а-яё]*|дата рождения|день рождения|года рождения|г\.р\.|date of birth|born)[^.]{0,25}?(\d{1,2}[. /-]\d{1,2}[. /-]\d{2,4}|\d{1,2}\s+[а-яё]+\s+\d{4}|\d{4})(?!\d)"#, .birthDate, capture: 1, contextual: true)
        entities += cards
        let rule: Rule = { try matches($0, $1, capture: $2, contextual: $3, validate: $4) }
        try dictatedFields(rule)
        for index in entities.indices where entities[index].contextual {
            entities[index].range = try Self.wholeNumber(entities[index], in: text, pauses: pauses)
        }
        // A card with a right check sum already has its exact end. What follows it can be an amount.
        entities.removeAll { found in
            found.kind == .card && found.contextual && cards.contains { NSIntersectionRange($0.range, found.range).length > 0 }
        }
        try matches(boundary + #"[A-Z]{2}\d{2}(?: ?[A-Z0-9]){11,30}"# + end, .account)
        if !onlyNumbers { try matches(#"(?:лицевой сч[её]т|номер сч[её]та|account number|р/с)\D{0,15}?((?<!\d)\d(?:[ -]?\d){9,24}(?![ -]?\d))"#, .account, capture: 1, contextual: true) }
        // Context is required: blindly masking every 6-digit number destroys
        // dosages, study counts and product codes in this pharma scenario.
        try matches(#"(?:номер договора|номер полиса|номер документа|идентификатор|policy number|document id)\D{0,15}?([A-Z0-9][A-Z0-9 -]{5,30})"#, .identifier, capture: 1, contextual: true)
        if !onlyNumbers { entities += try credentials(in: text) }
        try addresses(rule)
        // ASR word units have no reliable sentence boundary. A free-form tail
        // after an address cue would absorb the next drug/dose phrase. Match
        // explicitly marked address fields and stop at the last numbered field.
        // Unmarked/free-form and English addresses require separate detection.
        let addressCue = #"(?:адрес проживания|домашний адрес|жив[уёе]т? по адресу)\s*[:=]?\s*"#
        let addressWord = #"[\p{L}\p{N}][\p{L}\p{N}.'-]*"#
        let city = #"(?:(?:город|г\.)\s+"# + addressWord + #"(?:\s+"# + addressWord + #"){0,2}?\s*,?\s+)?"#
        let street = #"(?:улица|ул\.?|проспект|пр-кт|переулок|пер\.?|проезд|шоссе|бульвар|б-р|набережная|наб\.?|площадь|пл\.?)\s+"#
        let number = #"\d{1,4}(?:[а-яa-z])?(?:[/\-]\d{1,4}[а-яa-z]?)?(?:[кс]\d{1,4}[а-яa-z]?)?(?![\p{L}\p{N}])"#
        let house = #"\s*,?\s*(?:дом|д\.?)\s*№?\s*"# + number
        let building = #"(?:\s*,?\s*(?:корпус|корп\.?|к\.|строение|стр\.?)\s*№?\s*"# + number + #"){0,2}"#
        let unit = #"(?:\s*,?\s*(?:квартира|кв\.?|офис|оф\.?)\s*№?\s*"# + number + #")?"#
        try matches(addressCue + "(" + city + street + addressWord + #"(?:\s+"# + addressWord + #"){0,5}?"# + house + building + unit + ")",
                    .address, capture: 1, contextual: true)
        return entities
    }

    /// Sixteen digits can be the start of a card of nineteen, and ten the start of a phone from abroad.
    /// The digits that go on without a pause belong to it, unless they are an amount or too many.
    private static func wholeNumber(_ found: PIIDetection, in text: String, pauses: Set<Int>) throws -> NSRange {
        let source = text as NSString
        let known = Self.digits(source.substring(with: found.range))
        let limit: Int
        switch found.kind {
        case .card where known.count == 16: limit = 19
        case .phone where known.count == 10: limit = 15
        default: return found.range
        }
        var end = NSMaxRange(found.range), count = known.count, hasPause = false
        let next = try Self.expression(#"\G[ ()-]{0,2}\d+"#)
        while let group = next.firstMatch(in: text, range: .init(location: end, length: source.length - end))?.range {
            hasPause = hasPause || pauses.contains(group.location)
            if hasPause, found.kind == .phone { break }
            end = NSMaxRange(group)
            count += Self.digits(source.substring(with: group)).count
            guard count <= limit else { return found.range }
        }
        let whole = NSRange(location: found.range.location, length: end - found.range.location)
        // After a pause, or when sixteen digits are a right card already, only the check sum tells that it went on.
        if found.kind == .card, hasPause || Self.luhnValid(known), !Self.luhnValid(Self.digits(source.substring(with: whole))) { return found.range }
        // "..., 500 рублей", "..., 25 числа": the last number counts something.
        let counted = Self.quantityUnitPattern + #"|^\s*(?:тысяч|миллион|числ|раз|час|минут|секунд|дн|день|недел|месяц|год|лет|процент|человек|штук|days?|hours?|minutes?|times?|years?|people|percent|thousand|million)"#
        let rest = source.substring(from: end)
        return try Self.expression(counted).firstMatch(in: rest, range: .init(location: 0, length: rest.utf16.count)) == nil ? whole : found.range
    }

    private typealias Rule = (_ pattern: String, _ kind: PIIKind, _ capture: Int, _ contextual: Bool, _ validate: ((String) -> Bool)?) throws -> Void

    /// Numbers as people dictate them: in groups, with breaths, and with words between the cue and the value.
    private static func dictatedFields(_ matches: Rule) throws {
        // The value ends with one of the spoken groups. The next number can belong to other words: "..., один раз".
        let amount = Self.quantityUnitPattern.replacingOccurrences(of: "^", with: "")
        // A value of its full length is whole also before an amount: "..., рублей там нет".
        func field(_ cue: String, _ gap: Int, full: String? = nil, _ value: String, _ kind: PIIKind, _ validate: ((String) -> Bool)? = nil) throws {
            let whole = full.map { "(?:" + $0 + #")(?!\d)|"# } ?? ""
            try matches(boundary + "(?:" + cue + ")" + end + #"[^\d.!?]{0,"# + "\(gap)" + "}?" + Self.notAnOrder
                + "(" + whole + "(?:" + value + #")(?!\d)(?!"# + amount + "))", kind, 1, true, validate)
        }
        func digits(_ count: String) -> String { #"(?<!\d)\d(?:[ -]?\d){"# + count + "}" }
        // A wrongly heard digit breaks the check sum, but not the privacy of the other fifteen.
        try field(#"карт(?:а|ы|е|у|ой|ам|ах|очк[а-яё]*)|card"#, 30, full: digits("15"), digits("12,18"), .card, isNotPrices)
        let phoneCue = #"телефон[а-яё]*|тел|мобильн[а-яё]*|сотов[а-яё]*|(?:по|на|пере)?звони[а-яё]*|набер[а-яё]*|ватсап[а-яё]*|вотсап[а-яё]*|whatsapp|(?:мой|его|её|ее|наш|контактный|личный|рабочий)\s+номер|phone|mobile|cell|call|text|(?:my|his|her|our|contact)\s+number|reach\s+(?:me|him|her|us)"#
        let plus = #"(?:(?:\+|плюс|plus)\s*)?(?<!\d)"#
        try field(phoneCue, 30, full: plus + #"(?:[178](?:[ ()-]{0,2}\d){10}|[2-9](?:[ ()-]{0,2}\d){9})"#, plus + #"\d(?:[ ()-]{0,2}\d){9,14}"#, .phone, isNotAList)
        try matches(boundary + #"(?:плюс|plus|\+)\s*(?:[17](?:[ ()-]{0,2}\d){10}|\d(?:[ ()-]{0,2}\d){10,14})(?!\d)"#, .phone, 0, true, nil)
        try field(#"инн|inn"#, 20, full: digits("11") + "|" + digits("9"), digits("9"), .inn)
        // серия 45 08 номер 123456
        let passport = #"(?<!\d)\d(?:[ -]?\d){3}\s*,?\s*(?:номер|№|number|no\.?)\s*\d(?:[ -]?\d){5}"#
        try field(#"паспорт[а-яё]*|сери[яи]|passport"#, 30, full: passport + "|" + digits("9"), digits("5,9"), .passport)
        try field(#"снилс[а-яё]*|страхово[а-яё]*\s+свидетельств[а-яё]*"#, 30, digits("10"), .snils)
        try field(#"social\s+security(?:\s+number)?|ssn"#, 20, digits("8"), .identifier)
        try field(#"(?:лицевой|расч[её]тный|банковский)\s+сч[её]т[а-яё]*|номер\s+сч[её]та|(?:bank\s+)?account(?:\s+number)?|routing\s+number"#, 25, digits("7,24"), .account, isNotAList)
        try field(#"cvv|cvc|пин(?:[- ]?код)?|pin(?:\s+code)?(?!\s+(?:the|a|an|this|that|it|them|down|up|to|on)\b)|код\s+из\s+(?:смс|sms|сообщения)|парол[а-яё]*|password|passcode|verification\s+code"#, 15, digits("2,11"), .secret)
        // 15 марта 1985, March 15th, 1985, the fifteenth of March nineteen eighty five.
        let month = #"(?:январ|феврал|март|апрел|ма[йя]|июн|июл|август|сентябр|октябр|ноябр|декабр)[а-яё]*|(?:jan|febr)uary|march|april|may|june|july|august|(?:septem|octo|novem|decem)ber"#
        let day = #"\d{1,2}(?:\s?(?:st|nd|rd|th|го|е))?"#, year = #"(?:\d{4}|(?:19|20)\s\d{2}|\d{2}(?=\s*(?:года|г\.)))"#
        let birth = #"родил[а-яё]*|рожд[её]н[а-яё]*|(?:дат[а-яё]*|день|год[а-яё]*)\s+рождения|г\.р\.|date\s+of\s+birth|birth(?:day|date)|born"#
        try field(birth, 25, day + #"\s+(?:of\s+)?(?:"# + month + #")(?:\s*[,.]?\s*"# + year + ")?|(?:" + month + #")\s+(?:the\s+)?"# + day + #"(?:\s*[,.]?\s*"# + year + ")?|" + #"\d{1,2}[ .,/-]+\d{1,2}[ .,/-]+"# + year + "|" + year, .birthDate)
    }

    /// A street with a house is personal when somebody lives there: after a cue, or with the number of a flat.
    private static func addresses(_ matches: Rule) throws {
        let cue = #"(?:адрес[а-яё]*|прожива[а-яё]*|прописан[а-яё]*|зарегистрирован[а-яё]*|жив(?:у|[её]т|[её]м|[её]шь|ут)|переехал[а-яё]*|доставк[а-яё]*|доставьте|привезите)"#
        // "8 Марта", and no other number inside a name.
        let word = #"(?:\d{1,3}(?:-?[а-яё]{1,3})?\s+)?\p{L}[\p{L}.'-]{0,40}+"#, words = word + #"(?:\s+\p{L}[\p{L}.'-]{0,40}+){0,2}?"#
        let kind = #"(?:улиц[а-яё]*|ул\.?|проспект[а-яё]*|пр-кт|переул[а-яё]*|пер\.?|проезд[а-яё]*|шоссе|бульвар[а-яё]*|б-р|набережн[а-яё]*|наб\.?|площад[а-яё]*|пл\.?)"#
        // "дом 5 а", but "квартира 5 с детства".
        let number = #"\d{1,4}(?:(?:[а-яa-z]|\s[абгд])(?![\p{L}\p{N}]))?(?:[/\-]\d{1,4})?(?![\p{L}\p{N}])"#
        let street = "(?:" + kind + #"\s+"# + words + "|" + word + #"\s+"# + kind + ")"
        let quantity = Self.quantityUnitPattern.replacingOccurrences(of: "^", with: "")
        // Without the word "дом" a number is a house only where nothing else is counted: "площадь Ленина 5 минут".
        let after = #"(?=\s*(?:$|[.,;:!?)]|(?:корп|стро|стр|подъезд|этаж|кв|комнат|оф|рядом|возле|около|напротив|недалеко)))"#
        func house(_ bare: String) -> String { #"\s*,?\s*(?:(?:дом[а-яё]*|д\.?)\s*№?\s*"# + number + "|" + number + bare + ")(?!" + quantity + ")" }
        // Somebody lives there, so only what is plainly counted is no house: "5 минут", "10 новых домов".
        // A verb before the number is no name of a street: "в проезд входит 2 поездки".
        let counted = #"(?<!(?:ит|ет|ут|ют)\s{1,3}\d{1,4})(?!\s+(?:(?:минут|секунд|час|дн|день|недел|месяц|год|лет|раз|метр|километр|остановк|человек|люд|сем[ье]|дом|магазин|машин|мест|дет|сосед|процент|тысяч|миллион|штук)[а-яё]*|км|м|[а-яё]+[ыи]х)(?![\p{L}\p{N}]))"#
        let building = #"(?:\s*,?\s*(?:корпус[а-яё]*|корп\.?|к\.|строени[а-яё]*|стр\.?|подъезд[а-яё]*|этаж[а-яё]*)\s*№?\s*"# + number + "){0,3}"
        let flat = #"\s*[,.]?\s*(?:квартир[а-яё]*|кв\.?|комнат[а-яё]*|офис[а-яё]*|оф\.?)\s*№?\s*"# + number
        try matches(boundary + cue + end + #"[^.!?\d]{0,60}?(?<![\p{L}\p{N}])("# + street + house(counted) + building + "(?:" + flat + ")?)", .address, 1, true, nil)
        try matches(boundary + street + house(after) + building + flat, .address, 0, true, nil)
        // "5 miles up the road", "2 days is the only way"
        let plain = #"(?!(?:a|an|the|this|that|to|of|in|is|are|and|or|from|up|down|off|over|into|than|ahead|on|at|for|with|by|my|your|his|her|our|their|no|any|some|only|make|minutes?|hours?|days?|weeks?|months?|years?|times?|miles?|blocks?|meters?)\s)"#
        let english = #"\d{1,5}(?:[ -]\d{1,2}){0,2}\s+(?:"# + plain + #"[\p{L}\p{N}'.-]{1,40}+\s+){1,4}?(?:street|st|avenue|ave|road|rd|lane|ln|drive|dr|boulevard|blvd|court|ct|way|place|pl|terrace|circle)(?![\p{L}\p{N}])\.?"#
        let unit = #"(?:\s*,?\s*(?:apartment|apt|unit|suite|flat|#)\.?\s*[\p{N}][\p{L}\p{N}-]*)"#
        try matches(boundary + #"(?:address|lives?|living|reside[sd]?|residing|moved|deliver(?:ed|y)?|ship)"# + end + #"[^.!?\d]{0,30}?("# + english + unit + "?)", .address, 1, true, nil)
        try matches(boundary + english + unit, .address, 0, true, nil)
    }

    /// Inference adapters supply canonical policy kinds, never a blanket grant
    /// from generic geographic/date labels. Personal fields still require cues.
    private static func typedKind(for span: PIINERSpan, in text: String) -> PIIKind? {
        guard let kind = PIIKind(rawValue: span.label) else { return nil }
        switch kind {
        case .address, .birthDate:
            let source = text as NSString
            var begin = max(0, span.range.location - 100)
            if begin < source.length, (0xDC00...0xDFFF).contains(source.character(at: begin)) { begin += 1 }
            let prefix = source.substring(with: NSRange(location: begin, length: span.range.location - begin))
            let cue = kind == .address
                ? #"(?:домашний\s+адрес|адрес\s+проживания|жив[уёе]т?\s+по\s+адресу|home\s+address)\s*[:=]?\s*$"#
                : #"(?:дата\s+рождения|день\s+рождения|родил[а-яё]*|date\s+of\s+birth|born)\s*[:=]?\s*$"#
            return prefix.range(of: Self.boundary + cue, options: [.regularExpression, .caseInsensitive]) != nil
                ? kind : nil
        default: return kind
        }
    }

    private static func credentials(in text: String) throws -> [PIIDetection] {
        let source = text as NSString
        var result: [PIIDetection] = []
        let prose = Set("нужно надо можно нельзя изменим сменим поменяем обсудим уточним забыли забыть изменить сменить поменять восстановить используется должен должна будет был была для от в не это нужен нужна требуется я мы вы ты он она они его её их сейчас is should must needs required changed reset".split(separator: " ").map(String.init))
        for (kind, cue) in [(PIIKind.login, loginCuePattern), (.secret, secretCuePattern)] {
            // A whole whitespace-delimited token is atomic. Length limits or
            // punctuation exclusions would expose the rest of a secret (A!b).
            let pattern = boundary + "(?:" + cue + ")" + end + #"\s*(?:[:=]\s*|(?:это|is)\s+)?(?:«([^»\n]+)»|"([^"\n]+)"|([^\s«"]+))"#
            let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
                let range = (1...3).map { match.range(at: $0) }.first { $0.location != NSNotFound }!
                let value = source.substring(with: range)
                // Keep placeholders idempotent and avoid ordinary instructions.
                if PIIKind.allCases.contains(where: { value == $0.placeholder }) { continue }
                let word = value.trimmingCharacters(in: .punctuationCharacters).lowercased()
                let prefix = source.substring(with: NSRange(location: match.range.location,
                    length: range.location - match.range.location))
                let explicitlyDelimited = prefix.contains(":") || prefix.contains("=")
                if range == match.range(at: 3), !explicitlyDelimited {
                    // Sentence punctuation attached to the cue is not a value.
                    // Quoted or explicitly delimited punctuation remains valid.
                    if prefix.last?.isWhitespace != true || prose.contains(word) { continue }
                }
                guard kind == .secret || value.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
                result.append(.init(range: range, kind: kind, contextual: true, resolvedContextRange: match.range))
            }
        }
        return result
    }

    private static func spokenPhones(in text: String) throws -> [PIIDetection] {
        // Number words are values only after an immediate phone cue. Do not
        // interpret arbitrary quantities, part numbers or medication doses.
        let values: [String: Int] = ["ноль": 0, "нуль": 0, "один": 1, "одна": 1, "два": 2, "две": 2,
            "три": 3, "четыре": 4, "пять": 5, "шесть": 6, "семь": 7, "восемь": 8, "девять": 9,
            "десять": 10, "одиннадцать": 11, "двенадцать": 12, "тринадцать": 13, "четырнадцать": 14,
            "пятнадцать": 15, "шестнадцать": 16, "семнадцать": 17, "восемнадцать": 18, "девятнадцать": 19,
            "двадцать": 20, "тридцать": 30, "сорок": 40, "пятьдесят": 50, "шестьдесят": 60,
            "семьдесят": 70, "восемьдесят": 80, "девяносто": 90, "сто": 100, "двести": 200,
            "триста": 300, "четыреста": 400, "пятьсот": 500, "шестьсот": 600, "семьсот": 700,
            "восемьсот": 800, "девятьсот": 900]
        let atom = #"(?:\d+|"# + values.keys.sorted { $0.count > $1.count }.joined(separator: "|") + #")(?![\p{L}\p{N}])"#
        let pattern = boundary + #"(?:телефон[а-яё]*|тел\.?|мобильный|phone)(?:\s+(?:для\s+связи|номер))?\s*[:=]?\s*((?:(?:плюс|plus)\s+|\+\s*)?"# + atom + #"(?:[ -]+"# + atom + #")*)"#
        let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            let range = match.range(at: 1)
            let tokens = source.substring(with: range).lowercased().split { $0.isWhitespace || $0 == "-" || $0 == "+" }.map(String.init)
            var digits = 0, group: Int? = nil
            func flush() { if let value = group { digits += String(value).count }; group = nil }
            for token in tokens where token != "плюс" && token != "plus" {
                guard let value = values[token] else { flush(); digits += token.count; continue }
                if let current = group, (current >= 100 && current % 100 == 0 && value < 100)
                    || (current >= 20 && current % 10 == 0 && value > 0 && value < 10) {
                    group = current + value
                } else { flush(); group = value }
            }
            flush()
            guard (7...15).contains(digits), tokens.contains(where: { values[$0] != nil || $0 == "плюс" || $0 == "plus" }) else { return nil }
            return .init(range: range, kind: .phone, contextual: true, resolvedContextRange: match.range)
        }
    }

    /// Candidate ends must be actual numeric-group boundaries. A greedy run may
    /// contain a valid 16-digit PAN followed by a separate three-digit amount;
    /// rejecting that 19-digit run must not discard the complete earlier PAN.
    static func paymentCards(in text: String) throws -> (detections: [PIIDetection], explicitAmounts: [NSRange]) {
        let runs = try NSRegularExpression(pattern: boundary + #"\d{1,19}(?:[\s-]+\d{1,19})*"# + end)
        let groups = try NSRegularExpression(pattern: #"\d+"#)
        let amountUnit = try NSRegularExpression(pattern: Self.quantityUnitPattern, options: [.caseInsensitive])
        let source = text as NSString
        var result: [PIIDetection] = []
        var explicitAmounts: [NSRange] = []
        for run in runs.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let parts = groups.matches(in: text, range: run.range).map(\.range)
            guard let last = parts.last else { continue }
            let suffix = source.substring(from: NSMaxRange(last))
            let hasAmountUnit = amountUnit.firstMatch(in: suffix, range: NSRange(location: 0, length: suffix.utf16.count)) != nil
            var start = 0
            while start < parts.count {
                var candidateDigits: [Int] = []
                var validEnds: [Int] = []
                for finish in start..<parts.count {
                    candidateDigits += digits(source.substring(with: parts[finish]))
                    if candidateDigits.count > 19 { break }
                    if luhnValid(candidateDigits) { validEnds.append(finish) }
                }
                // A unit cannot prove that a checksum-valid longer PAN's
                // final group is merely an amount. Keep the longest candidate
                // and scan every possible group start before granting precision.
                if let finish = validEnds.last {
                    result.append(.init(range: NSUnionRange(parts[start], parts[finish]), kind: .card, contextual: false))
                    if hasAmountUnit, finish + 1 < parts.count {
                        // Include the separator so a refined NER replacement
                        // ends exactly at the PAN, preserving quantity spacing.
                        explicitAmounts.append(.init(location: NSMaxRange(parts[finish]),
                            length: NSMaxRange(last) - NSMaxRange(parts[finish])))
                    }
                }
                // Overlapping PANs can start at later groups, including after
                // unrelated numbers. A greedy jump could expose their suffix.
                start += 1
            }
        }
        // Union the bounded candidates before admitting any quantity. A later
        // group can start a PAN that crosses an earlier candidate's endpoint.
        // Sorted interval sweeps avoid a card/quantity Cartesian scan.
        let cards = Self.merge(result)
        var cardIndex = 0
        var amounts: [NSRange] = []
        for amount in explicitAmounts.sorted(by: { $0.location < $1.location }) {
            while cardIndex < cards.count, NSMaxRange(cards[cardIndex].range) <= amount.location { cardIndex += 1 }
            if cardIndex < cards.count, NSIntersectionRange(cards[cardIndex].range, amount).length > 0 { continue }
            if let last = amounts.last, amount.location <= NSMaxRange(last) {
                amounts[amounts.count - 1] = NSUnionRange(last, amount)
            } else { amounts.append(amount) }
        }
        return (cards, amounts)
    }

    /// A model BIO head can extend a complete PAN into a following amount,
    /// but an alternative checksum-valid PAN always remains masked. Only an
    /// explicit currency/dose suffix outside every validated PAN grants precision.
    /// Share it with provisional admission so the same safe amount can advance.
    static func cardNERPrecisionRange(_ span: PIINERSpan, explicitAmounts: [NSRange]) -> NSRange? {
        guard span.label == PIIKind.card.rawValue else { return span.range }
        // Exclusions are disjoint and ordered. Only the one containing this
        // candidate's right edge can trim it, found without scanning all amounts.
        var lower = 0, upper = explicitAmounts.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if NSMaxRange(explicitAmounts[middle]) < NSMaxRange(span.range) { lower = middle + 1 }
            else { upper = middle }
        }
        if lower < explicitAmounts.count {
            let amount = explicitAmounts[lower]
            if NSIntersectionRange(span.range, amount).length > 0 {
                guard span.range.location < amount.location else { return nil }
                return .init(location: span.range.location, length: amount.location - span.range.location)
            }
        }
        return span.range
    }

    static func merge(_ candidates: [PIIDetection]) -> [PIIDetection] {
        let ordered = candidates.sorted { $0.range.location < $1.range.location || ($0.range.location == $1.range.location && $0.priority > $1.priority) }
        var result: [PIIDetection] = []
        for entity in ordered {
            if let last = result.last, NSIntersectionRange(last.range, entity.range).length > 0 {
                // Keep the whole union, unlike dropping the lower-priority match:
                // overlapping detection must not expose the unmatched tail.
                let winner = entity.priority > last.priority ? entity : last
                result[result.count - 1] = .init(range: NSUnionRange(last.range, entity.range), kind: winner.kind,
                    contextual: winner.contextual, resolvedContextRange: winner.resolvedContextRange)
            } else { result.append(entity) }
        }
        return result
    }

    private static func digits(_ text: String) -> [Int] { text.compactMap { $0.wholeNumberValue } }
    private static func validBoundary(_ offset: Int, _ utf16: [UInt16]) -> Bool {
        // Range(NSRange,in:) can represent UTF-16 positions inside a surrogate
        // pair. Those are not valid source character offsets for replacement.
        offset == 0 || offset == utf16.count || !(0xDC00...0xDFFF).contains(utf16[offset])
    }
    static func luhnValid(_ digits: [Int]) -> Bool {
        guard (13...19).contains(digits.count), Set(digits).count > 1 else { return false }
        let sum = digits.reversed().enumerated().reduce(0) { total, item in
            let value = item.offset % 2 == 1 ? item.element * 2 : item.element
            return total + (value > 9 ? value - 9 : value)
        }
        return sum % 10 == 0
    }
    static func innValid(_ d: [Int]) -> Bool {
        guard Set(d).count > 1 else { return false }
        func check(_ weights: [Int]) -> Int { zip(d, weights).reduce(0) { $0 + $1.0 * $1.1 } % 11 % 10 }
        if d.count == 10 { return check([2,4,10,3,5,9,4,6,8]) == d[9] }
        if d.count == 12 { return check([7,2,4,10,3,5,9,4,6,8]) == d[10] && check([3,7,2,4,10,3,5,9,4,6,8]) == d[11] }
        return false
    }
    static func snilsValid(_ d: [Int]) -> Bool {
        guard d.count == 11, Set(d).count > 1 else { return false }
        let raw = zip(d.prefix(9), (1...9).reversed()).reduce(0) { $0 + $1.0 * $1.1 } % 101
        return (raw == 100 ? 0 : raw) == d[9] * 10 + d[10]
    }
}
