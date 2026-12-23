import Foundation

/// Splits a word into the part that stays and the endings it can take, so one dictionary line covers
/// every case form and the ending the speaker used survives the correction.
nonisolated struct WordForms: Sendable {
    /// Only the endings speech really adds, "-" stands for none and "-и" for an "и" that was lost.
    struct Endings: Sendable {
        let texts: [String]
        let sounds: [[UInt8]]

        fileprivate init(_ list: String) {
            let endings = list.split(separator: " ")
            self.texts = endings.map { String($0.drop { $0 == "-" }) }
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
        let kind = letters.count >= 4 && last >= 3 && letters.allSatisfy { ("а"..."я").contains($0) || $0 == "-" || $0 == " " }
            ? Self.kinds.first { letters.count >= $0.shortest && $0.last.contains(where: letters.hasSuffix) } : nil
        self.stem = String(word.dropLast(kind?.cut ?? 0))
        self.endings = kind?.endings ?? Self.fixed
        self.listed = self.endings.texts.firstIndex(of: String(letters.suffix(kind?.cut ?? 0))) ?? 0
    }

    /// The word in another case. "Пётр" is the only name that loses its "ё" there.
    func text(with ending: String) -> String {
        !ending.isEmpty && self.stem.lowercased() == "пётр" ? self.stem.prefix(1) + "етр" + ending : self.stem + ending
    }

    // MARK: - Kinds of words

    private typealias Kind = (last: [String], cut: Int, shortest: Int, endings: Endings)

    private static let fixed = Endings("-")
    private static let hardAdjective = Endings("ый ой ая ое ые ого ому ым ом ую ых ыми")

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

    /// Russian endings follow a consonant. After a vowel the word keeps one form or its ending is longer.
    private static func canTakeEnding(_ letter: Character) -> Bool { "бвгджзклмнпрстфхцчшщ".contains(letter) }
}
