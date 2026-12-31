import Foundation

/// Reduces a written word to the sounds recognition tends to confuse, so two spellings can be compared
/// by how they sound, whichever speech model wrote them. Costs are tenths of one plainly different sound.
nonisolated struct WordSounds: Equatable, Sendable {
    enum Script: CaseIterable, Sendable { case cyrillic, latin }

    let codes: [UInt8]
    let script: Script

    /// Nil for digits, other alphabets and words that mix two alphabets.
    init?(_ word: some StringProtocol) { self.init(word, isMixed: false) }

    /// The sounds of what recognition wrote in Russian speech. A word it does not know it may spell with a number or with
    /// letters of both alphabets: "0 паза" for "Нольпаза" and "Asпенити" for "Аспенити".
    init?(heard word: String) { self.init(Self.spelledOut(word), isMixed: true) }

    private init?(_ word: some StringProtocol, isMixed: Bool) {
        var codes: [UInt8] = [], script: Script?
        let letters = Array(word.lowercased().unicodeScalars)
        codes.reserveCapacity(letters.count)
        var position = 0
        while position < letters.count {
            let letter = letters[position]
            position += 1
            if letter == "-" || letter == "'" || letter == "’" || letter == " " { continue }
            if let code = Self.cyrillic[letter] {
                guard script != .latin || isMixed else { return nil }
                script = .cyrillic
                codes.append(code)
            } else if let sounds = Self.latin[letter] {
                guard script != .cyrillic || isMixed else { return nil }
                script = script ?? .latin
                if position < letters.count, let pair = Self.latinPairs[[letter, letters[position]]] {
                    codes.append(pair)
                    position += 1
                } else {
                    // "Sergey" and "Andrei" end like "Сергей".
                    let isShort = position == letters.count && (letter == "y" || letter == "i") && codes.last.map(Self.vowels.contains) == true
                    codes += isShort ? Self.shortI : sounds
                }
            } else {
                return nil
            }
        }
        guard let script else { return nil }
        self.codes = codes
        self.script = script
    }

    /// A word with letters of both alphabets, spelled the way it sounds: "днс" for "DNС" and "зуме" for "Zoomе". Nil for any other.
    static func respelled(_ word: some StringProtocol) -> String? {
        var scripts: Set<Script> = []
        for letter in word.unicodeScalars {
            if Self.cyrillic[letter] != nil { scripts.insert(.cyrillic) } else if Self.latin[letter] != nil { scripts.insert(.latin) } else { return nil }
        }
        guard scripts.count == 2, let sounds = WordSounds(word, isMixed: true) else { return nil }
        return String(String.UnicodeScalarView(sounds.codes.map { Self.alphabet[Int($0)] }))
    }

    // MARK: - Names no list of words knows

    /// Whether a word is a name by its capitals alone: "GigaAM", "OpenAI" and "ВкусВилл". No ordinary word has one after a small letter.
    static func isCoined(_ word: some StringProtocol) -> Bool {
        zip(word, word.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
    }

    /// Whether recognition spelled a word it does not know: with letters of both alphabets or with capitals past the first letter.
    /// GigaAM writes "GигM", "ГИГМ" and "GGM" for "GigaAM", another way almost every time.
    static func isSpelledByEar(_ word: some StringProtocol) -> Bool {
        word.dropFirst().contains(where: \.isUppercase) || self.respelled(word.lowercased()) != nil
    }

    /// The consonants of one word in the order they are said, whichever alphabet they are written in. They are what such
    /// spellings of a name share. Nil when there are too few of them to tell a name by.
    static func consonants(of word: some StringProtocol) -> [UInt8]? {
        guard word.allSatisfy(\.isLetter), let sounds = WordSounds(word, isMixed: true) else { return nil }
        let codes = sounds.codes.filter { !Self.vowels.contains($0) && !Self.signs.contains($0) }
        return codes.count >= 3 ? codes : nil
    }

    /// Numbers by their Russian names. A large one is never a part of a word.
    static func spelledOut(_ text: String) -> String {
        var result = "", rest = text[...]
        while let start = rest.firstIndex(where: \.isNumber) {
            let number = rest[start...].prefix(while: \.isNumber)
            result += rest[..<start] + (Self.numbers[String(number)] ?? String(number))
            rest = rest[number.endIndex...]
        }
        return result + rest
    }

    private static let numbers: [String: String] = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "ru")
        formatter.numberStyle = .spellOut
        return Dictionary(uniqueKeysWithValues: (0...100).compactMap { number in formatter.string(from: number as NSNumber).map { (String(number), $0) } })
    }()

    // MARK: - Alphabets

    private static let alphabet = Array("абвгдежзийклмнопрстуфхцчшщъыьэюя".unicodeScalars)
    static let size = Self.alphabet.count

    private static func codes(_ letters: String) -> [UInt8] {
        letters.unicodeScalars.compactMap { self.alphabet.firstIndex(of: $0).map(UInt8.init) }
    }

    /// Russian only: the endings and the list of existing words are Russian too.
    private static let cyrillic: [Unicode.Scalar: UInt8] = {
        var codes = Dictionary(uniqueKeysWithValues: Self.alphabet.enumerated().map { ($1, UInt8($0)) })
        codes["ё"] = codes["е"]
        return codes
    }()

    private static let latin: [Unicode.Scalar: [UInt8]] = {
        let sounds = ["а", "б", "к", "д", "е", "ф", "г", "х", "и", "ж", "к", "л", "м", "н", "о", "п", "к", "р", "с", "т", "у", "в", "в", "кс", "и", "з"]
        return Dictionary(uniqueKeysWithValues: zip("abcdefghijklmnopqrstuvwxyz".unicodeScalars, sounds.map(Self.codes)))
    }()

    private static let vowels = Self.codes("аеиоуыэюя")
    private static let shortI = Self.codes("й")
    private static let signs = Self.codes("ьъй")

    private static let latinPairs: [[Unicode.Scalar]: UInt8] = Dictionary(
        uniqueKeysWithValues: zip(["sh", "ch", "ph", "th", "ck", "ee", "oo", "ts", "zh"].map { Array($0.unicodeScalars) }, Self.codes("шчфткиуцж"))
    )

    // MARK: - Costs

    /// The price of hearing one sound as another, in tenths of a plainly different sound.
    struct Costs: Sendable {
        /// `size` by `size`.
        let substitutions: [UInt8]
        private let gaps: [UInt8]

        /// `consonant` is the price of a consonant that is missing, extra or unlike the right one.
        init(consonant: UInt8) {
            var substitutions = [UInt8](repeating: consonant, count: WordSounds.size * WordSounds.size)
            func set(_ letters: String, _ cost: UInt8) {
                let group = WordSounds.codes(letters)
                for first in group { for second in group where first != second { substitutions[Int(first) * WordSounds.size + Int(second)] = cost } }
            }
            set("аеиоуыэюя", 7)
            set("ое", 5)
            for similar in ["ао", "еиэыйя", "ую", "бп", "вф", "гк", "дт", "жш", "зс", "цс", "щш", "чщ", "гх", "кх"] { set(similar, 3) }
            for sound in 0..<WordSounds.size { substitutions[sound * WordSounds.size + sound] = 0 }
            self.substitutions = substitutions
            var gaps = [UInt8](repeating: consonant, count: WordSounds.size)
            for vowel in WordSounds.vowels { gaps[Int(vowel)] = 8 }
            for sign in WordSounds.codes("ьъ") { gaps[Int(sign)] = 2 }
            self.gaps = gaps
        }

        /// What a sound costs when only one of the words has it. A doubled letter sounds almost like one, and so do two that
        /// are easily confused: "ие" is one "е" drawled.
        func gap(_ code: UInt8, after previous: UInt8?) -> Int {
            guard let previous, self.substitutions[Int(previous) * WordSounds.size + Int(code)] <= 3 else { return Int(self.gaps[Int(code)]) }
            return 2
        }
    }

    /// For corrections nobody asked for: recognition confuses vowels and voiced with voiceless sounds,
    /// so a plainly different consonant means another word, and the price is out of reach.
    static let strict = Costs(consonant: 100)
    /// For suggestions, where the person chooses.
    static let loose = Costs(consonant: 10)
}
