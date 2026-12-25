import Foundation

/// Splits a word into the part that stays and the endings it can take, so one dictionary line covers
/// every case form and the ending the speaker used survives the correction.
nonisolated struct WordForms: Sendable {
    /// Only the endings speech really adds, "-" stands for none and "-и" for an "и" that was lost.
    struct Endings: Sendable {
        let texts: [String]
        /// How the endings sound. The last ones may be missing here: nothing that is spelled differently is taken for them.
        let sounds: [[UInt8]]

        fileprivate init(_ list: String, exact: String = "") {
            let endings = list.split(separator: " ")
            self.texts = (endings + exact.split(separator: " ")).map { String($0.drop { $0 == "-" }) }
            self.sounds = endings.map { $0.hasPrefix("-") ? [] : WordSounds($0)?.codes ?? [] }
        }
    }

    let stem: String
    let endings: Endings
    /// Place of the ending the word was listed with.
    let listed: Int

    init(_ word: String) {
        let letters = word.lowercased().replacingOccurrences(of: "ё", with: "е")
        // A letter after a hyphen, as in "Гонал-Ф", never changes.
        let last = letters.split(whereSeparator: { $0 == "-" || $0 == " " }).last?.count ?? 0
        let isNoun = Self.nounsLikeVerbs.contains(where: letters.hasSuffix) || Self.shortNounsLikeVerbs.contains(String(letters.suffix(last)))
        let kind = last >= 3 && letters.unicodeScalars.allSatisfy { ("а"..."я").contains($0) || $0 == "-" || $0 == " " }
            ? Self.kind(of: letters, isNoun: isNoun) : nil
        self.stem = String(word.dropLast(kind?.cut ?? 0))
        self.endings = kind?.endings ?? Self.fixed
        self.listed = self.endings.texts.firstIndex(of: String(letters.suffix(kind?.cut ?? 0))) ?? 0
    }

    /// A word of a listed name. The last one may be short, as in "Детский мир", and so may an adjective, as in "Пятый
    /// канал". A noun in "о" declines beside an adjective, as in "Золотое яблоко", while a brand such as "Авито" does not.
    init(partOfName part: String, isLast: Bool) {
        let isShort = isLast || part.count > 3 && Self.adjectiveEndings.contains(where: part.lowercased().hasSuffix)
        let forms = isShort ? WordForms("имя " + part) : WordForms(part), length = isShort ? 4 : 0
        let isNeuter = isLast && part.count > 4 && part.hasSuffix("о") && forms.endings.texts.count == 1
        self.stem = isNeuter ? String(part.dropLast()) : String(forms.stem.dropFirst(length))
        self.endings = isNeuter ? Self.neuter : forms.endings
        self.listed = isNeuter ? 0 : forms.listed
    }

    /// A listed name of which only the last part takes endings, whatever stands before it: "Контур.Толк", "Google Календарь".
    /// An abbreviation may be short: "в ЦОДе".
    init(name: String) {
        let start = name.lastIndex { !$0.isLetter || $0.isASCII }.map(name.index(after:)) ?? name.startIndex
        let isOneWord = (start == name.startIndex || start == name.endIndex) && (name.count > 3 || name != name.uppercased())
        let forms = isOneWord ? WordForms(name) : WordForms(partOfName: String(name[start...]), isLast: true)
        self.stem = (isOneWord ? "" : String(name[..<start])) + forms.stem
        self.endings = forms.endings
        self.listed = forms.listed
    }

    /// Whether a word is written the same in every Russian case, as "Slack", "Битрикс24" and "МТС" are. A list that repeats
    /// "СДЭК" in small letters tells that it is said as a word, so there it is "в СДЭКе".
    static func isFixed(_ word: WordDictionaryFile.Word) -> Bool {
        guard let last = word.text.last else { return true }
        if last.isUppercase, Self.canTakeEnding(last) {
            let small = WordDictionaryIndex.folded(word.text)
            return !word.heardAs.contains { $0 != word.text && WordDictionaryIndex.folded($0) == small }
        }
        return !("а"..."я").contains(last) && last != "ё"
    }

    /// Whether an ending speaks of several. "Айфоны" are phones and "тиктоки" are videos, so they are no names any more,
    /// while "гугл доки" is a name in the plural.
    func isPlural(_ ending: String) -> Bool {
        switch self.endings.texts[self.listed] {
        case "", "й": ["ы", "и", "ов", "ев", "ей", "ам", "ям", "ами", "ями", "ах", "ях", "ых", "ыми"].contains(ending)
        case "а", "я": ["", "й", "ам", "ям", "ами", "ями", "ах", "ях"].contains(ending)
        case "ь": ["ев", "ей", "ям", "ями", "ях"].contains(ending)
        case "о", "е": ["ам", "ям", "ами", "ями", "ах", "ях"].contains(ending)
        case "ый", "ий", "ой", "ая", "яя", "ое", "ее": ["ые", "ие", "ых", "их", "ыми", "ими"].contains(ending)
        default: false
        }
    }

    /// What a name of unknown gender may end in while it is one: "фигму", but not "айфоны", which are several.
    static let singularEndings = ["", "а", "я", "у", "ю", "ом", "ем", "ой", "ей", "ою", "е"]

    var isVerb: Bool { ["ть", "ться"].contains(where: self.endings.texts[self.listed].hasSuffix) }

    /// The beginning of a verb in "пофикшу" and "релижу", where its last consonant changes.
    var changedStem: String? {
        guard self.endings.texts[self.listed].hasPrefix("ит"), let last = self.stem.last, let changed = ["с": "ш", "з": "ж", "д": "ж", "т": "ч"][last] else { return nil }
        return self.stem.dropLast() + changed
    }

    /// The word in another case. "Пётр" is the only name that loses its "ё" there. "ПОЧТА" stands in capitals to its end,
    /// "ПОЧТЕ", while "СДЭК" takes a small ending, "СДЭКом".
    func text(with ending: String) -> String {
        if !self.endings.texts[self.listed].isEmpty, self.stem.count > 1, self.stem == self.stem.uppercased() { return self.stem + ending.uppercased() }
        return !ending.isEmpty && self.stem.lowercased() == "пётр" ? self.stem.prefix(1) + "етр" + ending : self.stem + ending
    }

    // MARK: - Kinds of words

    private typealias Kind = (last: [String], cut: Int, shortest: Int, endings: Endings)

    private static let fixed = Endings("-")
    private static let neuter = Endings("о а у ом е")
    private static let hardAdjective = Endings("ый ой ая ое ые ого ому ым ом ую ых ыми")
    private static let adjectiveEndings = ["ый", "ий", "ой", "ая", "яя", "ое", "ее", "ые", "ие"]
    /// "Фотопечать" and "красная нить" are things, though they end like "читать" and "ценить".
    private static let nounsLikeVerbs = ["печать", "кровать", "благодать"], shortNounsLikeVerbs: Set = ["нить", "мать", "рать", "гать"]

    /// Chosen by how the word ends, because the gender of an unknown name cannot be told from its
    /// spelling. The first match counts. A word that fits none keeps one form.
    private static let kinds: [Kind] = {
        func kind(_ last: String, cut: Int = 0, shortest: Int = 4, _ endings: Endings) -> Kind {
            (last.split(separator: " ").map(String.init), cut, shortest, endings)
        }
        // A surname covers both genders, whichever form was written down.
        let surname = Endings("- а у ым ом е ой ы ых ыми ов ам ами ах")
        let surnames: [Kind] = ["", "а", "у", "ым", "ой", "е", "ы", "ых", "ыми"].map { ending in
            (["ов", "ев", "ин", "ын"].map { $0 + ending }, ending.count, 5 + ending.count, surname)
        }
        // So do names and adjectives in "ский".
        let named = Endings("ий ой ая ое ие ого ому им ом ую их ими")
        let names: [Kind] = named.texts.map { ending in (["ск", "цк"].map { $0 + ending }, ending.count, 4 + ending.count, named) }
        // The letter before the ending decides between "ый" and "ий", "ая" and "яя". Names and actions in
        // "ий" and "ие", such as "кальций" and "дыхание", decline in their own way.
        let nouns = " ия ию ием ии иев иям иями иях"
        let mixed = ["ий", "ой", "ая", "ое", "ее", "ие"].flatMap { ending in "гкхжшчщ".map { "\($0)\(ending)" } }.joined(separator: " ")
        return surnames + names + [
            kind(mixed, cut: 2, shortest: 6, .init("ий ой ая ое ее ие ого его ому ему им ом ем ую ей их ими" + nouns)),
            kind("ый ой ая ое ые", cut: 2, shortest: 6, Self.hardAdjective),
            kind("ий яя ее ие", cut: 2, shortest: 6, .init("ий яя ее ие его ему им ем юю ей их ими" + nouns)),
            kind("иец", cut: 2, .init("ец йца йцу йцем йцом йце йцы йцев йцам йцами йцах")),
            kind("ец", cut: 2, shortest: 6, .init("ец ца цу цем цом це цы цев цов цам цами цах")),
            kind("ия", cut: 1, .init("я и ю ей й ям ями ях")),
            kind("га ка ха жа ша ча ща", cut: 1, .init("а и у е ой ей ою - ам ами ах")),
            kind("а", cut: 1, .init("а ы у е ой ою - ам ами ах")),
            kind("я", cut: 1, .init("я и ю е ей ею й ям ями ях")),
            kind("ь", cut: 1, .init("ь я ю е и ем ей ью ев ям ями ях")),
            kind("й", cut: 1, .init("й я ю е и ем ев ям ями ях")),
            // Towns decline, while brands and surnames such as "Авито" and "Шевченко" do not.
            kind("ово ево ино ыно", cut: 1, shortest: 6, .init("о а у ом е")),
            kind("у", cut: 1, shortest: 6, .init("у а ом е ы - ов ам ами ах")),
            kind("ги ки хи жи ши чи щи ы", cut: 1, shortest: 6, .init("и ы - ов ев ей ам ами ах")),
            // No form of "нейросети" goes without an ending, so "Аспирит" is what is left of "Аспирити".
            kind("и", cut: 1, shortest: 6, .init("и -и ей ев й ям ями ях")),
            kind("г к х ж ш ч щ", .init("- а у ом ем е и ей ов ам ами ах")),
            kind("б в д з л м н п р с т ф ц", .init("- а у ом е ы ов ам ами ах")),
        ]
    }()

    /// Verbs, so that "задеплоили" and "пофиксит" are forms of "задеплоить" and "пофиксить".
    private static let verbs: [Kind] = {
        /// Each with its reflexive twin: "коммичусь", but "коммитишься".
        func kinds(_ last: String, _ list: String, exact: String = "") -> [Kind] {
            let ending = String(list.prefix { $0 != " " }), begins = last.isEmpty ? [""] : last.map(String.init)
            func reflexive(_ list: String) -> String { list.split(separator: " ").map { $0 + ("аеиоуюя".contains($0.suffix(1)) ? "сь" : "ся") }.joined(separator: " ") }
            return [
                (begins.map { $0 + ending }, ending.count, 6, Endings(list, exact: exact)),
                (begins.map { $0 + ending + "ся" }, ending.count + 2, 8, Endings(reflexive(list), exact: reflexive(exact))),
            ]
        }
        let mainly = "ить ишь ит им ите ил ила ило или "
        return kinds("", "овать ую уешь ует уем уете уют овал овала овало овали ован ована овано ованы уй уйте")
            + kinds("", "нуть ну нешь нет нем нете нут нул нула нуло нули ни ните")
            + kinds("", "ать аю аешь ает аем аете ают ал ала ало али ан ана ано аны ай айте")
            + kinds("аеиоу", mainly + "ю ят ен ена ено ены й йте")
            + kinds("сзтд", mainly + "ят", exact: "ь ьте и")
            + kinds("шжчщ", mainly + "у ат ен ена ено ены", exact: "ь ьте и")
            + kinds("бпвмф", mainly + "лю ят лен лена лено лены", exact: "ь ьте и")
            + kinds("нрл", mainly + "ю ят ен ена ено ены", exact: "ь ьте и")
    }()

    private static let verbsAndKinds = Self.verbs + Self.kinds
    /// Places in that list by how a word ends. A whole dictionary is looked up at once, so this has to be quick.
    private static let places: [Substring: [Int]] = {
        let ends = Self.verbsAndKinds.enumerated().flatMap { place, kind in kind.last.map { (end: Substring($0), place: place) } }
        return Dictionary(grouping: ends, by: \.end).mapValues { $0.map(\.place) }
    }()

    private static let longestEnd = Self.places.keys.map(\.count).max() ?? 0

    /// The first kind that fits. A noun that ends like a verb is none.
    private static func kind(of letters: String, isNoun: Bool) -> Kind? {
        let count = letters.count
        guard count >= 4 else { return nil }
        let found = letters.indices.suffix(Self.longestEnd).flatMap { Self.places[letters[$0...]] ?? [] }
        return found.filter { count >= Self.verbsAndKinds[$0].shortest && !(isNoun && $0 < Self.verbs.count) }.min().map { Self.verbsAndKinds[$0] }
    }

    /// Every case ending, the long ones first, so that "ами" is not taken for "и". Words in "ия" keep their "и", and
    /// "ией" is what a mishearing of one ends in.
    static let caseEndings: [String] = Set(Self.kinds.flatMap(\.endings.texts) + ["ией"]).sorted { ($0.count, $0) > ($1.count, $1) }

    /// What a listed word may end in and still be that word. Adjectives made from it count as well.
    static let anyEnding = Set(Self.caseEndings + Self.hardAdjective.texts.map { "ов" + $0 }).subtracting(["ь", "й"])

    static let longestEnding = Self.anyEnding.map(\.count).max() ?? 0

    /// The word without the longest ending it could have, whichever case it was written down in. Nil when
    /// hardly anything would be left.
    static func root(of folded: String) -> String? {
        self.caseEndings.lazy.filter(folded.hasSuffix).map { String(folded.dropLast($0.count)) }.first { $0.count >= 5 }
    }

    /// Whether a word is a case form of the other: "нины" of "Нина", and "павла" of "Павел", which loses a vowel.
    static func isForm(_ folded: String, of word: String) -> Bool {
        let forms = WordForms(word), stem = WordDictionaryIndex.folded(forms.stem)
        let isShortened = stem.count > 3 && "ео".contains(stem.suffix(2).prefix(1))
        return forms.endings.texts.contains { ending in
            folded == stem + ending || isShortened && !ending.isEmpty && folded == stem.dropLast(2) + stem.suffix(1) + ending
        }
    }

    /// What a mishearing and the right word keep when both were said in the same case: after one
    /// correction of "Эфремову" the app also knows what "Эфремова" should have been.
    static func shared(_ heard: String, _ word: String) -> (heard: String, word: String)? {
        // "ов" ends surnames, and without it "Ильдаров" would speak for "Ильдар".
        for ending in self.caseEndings where ending != "ов" && ending != "ев" && heard.hasSuffix(ending) && word.hasSuffix(ending) {
            let stems = (heard: String(heard.dropLast(ending.count)), word: String(word.dropLast(ending.count)))
            guard stems.heard.count >= 4, stems.word.count >= 4,
                  let first = stems.heard.last, let second = stems.word.last,
                  Self.canTakeEnding(first), Self.canTakeEnding(second) else { continue }
            return stems
        }
        return nil
    }

    /// Whether a name was heard in another case of the singular than it is listed in as well: "айфоном" beside "айфон".
    static func isCase(_ heard: String, of other: String) -> Bool {
        guard heard != other, heard.hasPrefix(other.dropLast()), !["е", "и", "о", "у", "ы", "ю"].contains(where: other.hasSuffix) else { return false }
        let forms = WordForms(other)
        return forms.endings.texts.contains { heard == forms.stem + $0 && !forms.isPlural($0) }
    }

    /// How a name is said, without its other cases: "айфон" for "айфоне" alone, and nothing more for "айфоном" beside it.
    static func firstCases(of heard: [String]) -> [String] {
        heard.filter { form in !heard.contains { self.isCase(form, of: $0) } }.map { form in
            let isFirst = form.contains(" ") || form.hasSuffix("о") || WordForms(form).endings.texts.count > 1
            return isFirst ? form : self.shared(form, form)?.heard ?? form
        }
    }

    /// Russian endings follow a consonant. After a vowel the word keeps one form or its ending is longer.
    static func canTakeEnding(_ letter: Character) -> Bool { "бвгджзклмнпрстфхцчшщ".contains(letter.lowercased()) }
}
