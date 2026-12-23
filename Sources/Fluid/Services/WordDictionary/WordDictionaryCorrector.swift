import Foundation
import PichiRussianMorphology

/// Restores dictionary words that recognition wrote by ear. Known mishearings change in any language.
/// Otherwise only a Russian word changes, and only when it is neither an existing word nor a form of a
/// listed one and a single dictionary word sounds clearly closest to it. A transcript never bends
/// towards the dictionary just because a similar word is listed there.
nonisolated struct WordDictionaryCorrector: Sendable {
    struct Correction: Equatable, Sendable {
        let range: Range<String.Index>
        let text: String
        /// Position of the dictionary word it was taken for, nil when the person wrote the text.
        var word: Int?

        /// Whether the text stands there already.
        func isMade(in source: String) -> Bool { source[self.range] == self.text }

        static func hasSign(_ text: Substring) -> Bool { text.contains { !$0.isLetter && !$0.isNumber && !$0.isWhitespace } }
    }

    let words: [WordDictionaryFile.Word]
    private let lists: [List]
    private let longestHeard: Int
    private let kind: @Sendable (String) -> RussianLexicon.Kind?

    /// The first of two equal words wins.
    init(words: [WordDictionaryFile.Word], kind: @escaping @Sendable (String) -> RussianLexicon.Kind? = Self.kind) {
        self.words = words
        self.lists = [List(words, kind: kind)]
        self.longestHeard = self.lists[0].longestHeard
        self.kind = kind
    }

    /// The same dictionary after a change of the person's own words, its first list.
    func replacingOwn(_ entries: [SettingsStore.CustomDictionaryEntry]) -> WordDictionaryCorrector {
        WordDictionaryCorrector(words: entries.map { .init(text: $0.replacement, heardAs: $0.triggers) }, before: self, insteadOfItsFirstList: true)
    }

    /// The person's own words before everything another dictionary holds, which is not read again for that.
    init(words: [WordDictionaryFile.Word], before other: WordDictionaryCorrector, insteadOfItsFirstList isReplacing: Bool = false) {
        let lists = other.lists.dropFirst(isReplacing ? 1 : 0), start = lists.first?.start ?? other.words.count
        self.words = words + other.words.dropFirst(start)
        self.lists = [List(words, kind: other.kind)] + lists.map { list in
            var list = list
            list.start += words.count - start
            return list
        }
        self.longestHeard = self.lists.map(\.longestHeard).max() ?? 1
        self.kind = other.kind
    }

    /// A failed lookup counts as an ordinary word: without an answer the text stays as recognized.
    @Sendable static func kind(_ word: String) -> RussianLexicon.Kind? {
        do { return try RussianLexicon().kind(of: word) } catch { return .word }
    }

    func corrected(_ text: String, isRussian: Bool = true) -> String {
        var result = "", end = text.startIndex
        for correction in self.corrections(in: text, isRussian: isRussian) {
            result += text[end..<correction.range.lowerBound] + correction.text
            end = correction.range.upperBound
        }
        return result + text[end...]
    }

    /// Words are compared by sound only in Russian speech: other languages have no list of existing words.
    func corrections(in text: String, isRussian: Bool = true) -> [Correction] {
        let tokens = self.tokens(of: text, isRussian: isRussian)
        var corrections: [Correction] = [], guesses: [String: WordDictionaryIndex.Match?] = [:], position = 0, end = text.startIndex
        while position < tokens.count {
            guard let found = self.replacement(at: position, in: tokens, of: text, guesses: &guesses) else {
                position += 1
                continue
            }
            let range = tokens[position].range.lowerBound..<tokens[position + found.count - 1].range.upperBound
            let place = Correction(range: range, text: found.text, in: text[end...]).range
            let correction = Correction(range: place, text: Self.capitalized(found.text, like: text[place]), word: found.word)
            if !correction.isMade(in: text), !Self.isAddress(correction, in: text) { corrections.append(correction) }
            end = correction.range.upperBound
            position = tokens[position...].firstIndex { $0.range.lowerBound >= end } ?? tokens.count
        }
        return corrections
    }

    // MARK: - Lists

    /// Words that were indexed together. The first list that knows a word decides about it.
    private struct List {
        /// Position of its first word among all words.
        var start = 0
        let index: WordDictionaryIndex
        /// Known mishearings by their folded spelling, words separated by one space.
        private(set) var heard: [String: Int] = [:]
        /// The unchanging parts of mishearings that are not words themselves, to know their other cases.
        private(set) var heardStems: [String: (text: String, word: Int)] = [:]
        /// Names with signs between their parts by the first one: "mymeet.ai", "1С:Предприятие" and "Rock & Roll".
        private(set) var signed: [String: [(spelling: String, text: String, count: Int, word: Int)]] = [:]
        private(set) var longestHeard = 1

        init(_ words: [WordDictionaryFile.Word], kind: (String) -> RussianLexicon.Kind?) {
            self.index = WordDictionaryIndex(words.map(\.text))
            for (position, word) in words.enumerated() {
                // A phrase is its own exact form: the words are looked up one by one otherwise.
                for heard in word.heardAs + (word.text.contains(" ") ? [word.text] : []) {
                    let parts = WordDictionaryCorrector.tokens(in: heard).map { WordDictionaryIndex.folded(heard[$0]) }
                    let spelling = parts.joined(separator: " ")
                    guard !spelling.isEmpty, self.heard[spelling] == nil else { continue }
                    // The mishearing of one word may be an earlier one, which then stays as it is.
                    if let listed = self.index.position(ofForm: spelling), listed < position { continue }
                    self.heard[spelling] = position
                    self.longestHeard = max(self.longestHeard, parts.count)
                    guard parts.count == 1, kind(spelling) != .word, let stems = WordForms.shared(spelling, word.text) else { continue }
                    if self.heardStems[stems.heard] == nil { self.heardStems[stems.heard] = (stems.word, position) }
                }
                guard Correction.hasSign(word.text[...]) else { continue }
                let places = WordDictionaryCorrector.tokens(in: word.text), parts = places.map { WordDictionaryIndex.folded(word.text[$0]) }
                let gaps = zip(places, places.dropFirst()).map { word.text[$0.upperBound..<$1.lowerBound] }
                guard gaps.contains(where: Correction.hasSign) else { continue }
                // The quotes of "«Дом.РФ»" are added only when the list says that the bare name is heard for it.
                let isHeard = self.heard[parts.joined(separator: " ")] == position && gaps.allSatisfy(WordDictionaryCorrector.isLink)
                let name = word.text[places[0].lowerBound..<places[places.count - 1].upperBound]
                self.signed[parts[0], default: []].append((WordDictionaryIndex.folded(name), isHeard ? word.text : String(name), parts.count, position))
            }
        }
    }

    /// The word a known mishearing stands for, unless that would change a word of an earlier list.
    private func word(heardAs phrase: String) -> Int? {
        guard let place = self.lists.firstIndex(where: { $0.heard[phrase] != nil }), let position = self.lists[place].heard[phrase] else { return nil }
        let word = self.lists[place].start + position
        guard place > 0 else { return word }
        let written = WordDictionaryIndex.folded(self.words[word].text).split(separator: " ")
        let changed = phrase.split(separator: " ").filter { !written.contains($0) }.map(String.init) + [phrase]
        return self.lists[..<place].contains { list in changed.contains { list.index.position(ofForm: $0) != nil } } ? nil : word
    }

    private func isHeardRight(_ spelling: String) -> Bool { self.lists.contains { $0.index.isHeardRight(spelling) } }

    private func position(ofForm spelling: String) -> Int? {
        for list in self.lists { if let word = list.index.position(ofForm: spelling) { return list.start + word } }
        return nil
    }

    private func nearest(
        _ sounds: WordSounds, in script: WordSounds.Script? = nil, asListed: Bool = false, count: Int, within maximum: Int, costs: WordSounds.Costs
    ) -> [WordDictionaryIndex.Match] {
        var found: [WordDictionaryIndex.Match] = []
        for (place, list) in self.lists.enumerated() {
            for var match in list.index.nearest(sounds, in: script, asListed: asListed, count: count, within: maximum, costs: costs) {
                match.word += list.start
                let text = self.words[match.word].text
                if !self.lists[..<place].contains(where: { $0.index.holds(text) }) { found.append(match) }
            }
        }
        return Array(found.sorted { ($0.cost, $0.word) < ($1.cost, $1.word) }.prefix(count))
    }

    // MARK: - One place in the text

    private struct Token {
        let range: Range<String.Index>
        let spelling: String
        let kind: RussianLexicon.Kind?
        /// The listed name with signs that stands here.
        var name: (text: String, word: Int)?
        var isNumber: Bool { self.spelling.allSatisfy(\.isNumber) }
    }

    /// The words of a text. A listed name with signs between its parts is one of them: "mymeet.ai" holds no "AI", and "и Cloud.ru"
    /// no "iCloud".
    private func tokens(of text: String, isRussian: Bool) -> [Token] {
        let tokens = Self.tokens(in: text).map {
            Token(range: $0, spelling: WordDictionaryIndex.folded(text[$0]), kind: isRussian ? self.kind(String(text[$0])) : .word)
        }
        guard self.lists.contains(where: { !$0.signed.isEmpty }) else { return tokens }
        var words: [Token] = [], position = 0
        while position < tokens.count {
            var word = tokens[position], count = 1
            for list in self.lists {
                for name in list.signed[tokens[position].spelling] ?? [] where name.count > count && position + name.count <= tokens.count {
                    let parts = tokens[position..<position + name.count], range = parts[position].range.lowerBound..<parts[parts.endIndex - 1].range.upperBound
                    guard WordDictionaryIndex.folded(text[range]) == name.spelling else { continue }
                    word = Token(range: range, spelling: parts.map(\.spelling).joined(separator: " "), kind: nil, name: (name.text, list.start + name.word))
                    count = name.count
                }
            }
            words.append(word)
            position += count
        }
        return words
    }

    private func replacement(
        at position: Int, in tokens: [Token], of text: String, guesses: inout [String: WordDictionaryIndex.Match?]
    ) -> (text: String, word: Int, count: Int)? {
        // A listed mishearing is exact, so the longest one wins over any guess by sound.
        var phrases = [tokens[position].spelling], next = position + 1
        while phrases.count < self.longestHeard, next < tokens.count, Self.isLink(text[tokens[next - 1].range.upperBound..<tokens[next].range.lowerBound]) {
            phrases.append(phrases[phrases.count - 1] + " " + tokens[next].spelling)
            next += 1
        }
        let heard = tokens[position]
        for (count, phrase) in phrases.enumerated().reversed() {
            // The person's own "Дом.РФ" is no mishearing of a "ДОМ.РФ" that another list holds.
            if let word = self.word(heardAs: phrase), count > 0 || word < heard.name?.word ?? .max { return (self.words[word].text, word, count + 1) }
        }
        if let name = heard.name { return (name.text, name.word, 1) }
        // "0 паза" may be "Нольпаза", but not in "12,0 паза".
        let isPartOfNumber = position > 0 && Self.isLinked(tokens[position - 1], heard, by: ".,:/", in: text)
        let isFollowed = position + 1 < tokens.count && tokens[position + 1].name == nil && !isPartOfNumber
            && Self.isLinked(heard, tokens[position + 1], by: " ", in: text)
        let following = isFollowed ? tokens[position + 1] : nil
        // Existing words cost a few lookups. Only a word nobody knows is worth comparing by sound.
        let canJoin = following.map { heard.kind == nil || $0.kind == nil } ?? false
        let written = text[heard.range]
        // "Соловьев" with a capital letter is the listed "Соловьёв" and no nightingales.
        if heard.kind == .word, written.first?.isUppercase == true, let name = self.listed(heard.spelling), self.words[name.word].text == name.text,
           written.lowercased() == heard.spelling, name.text.lowercased() != heard.spelling { return (name.text, name.word, 1) }
        guard heard.kind != .word || canJoin else { return following.flatMap { self.whole(heard, $0) }.map { (self.ended($0.text, $0.word), $0.word, 2) } }
        // A word that was heard right is only written as listed: "Ксарелто" for "ксарелто".
        if self.isHeardRight(heard.spelling) {
            guard heard.kind != .word, let listed = self.listed(heard.spelling, as: written) else { return nil }
            // "Keep it simple" and "It depends" hold no "IT", while "Github actions" names the listed "GitHub".
            let isOrdinary = written == heard.spelling || written.dropFirst() == heard.spelling.dropFirst() && listed.text == listed.text.uppercased()
            return isOrdinary && Self.isBesideEnglish(position, in: tokens, of: text) ? nil : (listed.text, listed.word, 1)
        }
        if heard.kind != .word, let form = self.otherForm(of: heard.spelling) { return (form.text, form.word, 1) }
        if canJoin, let following, let joined = self.joined(heard, following, share: 0.7, guesses: &guesses) {
            return (Self.declined(self.ended(joined.text, joined.word), as: written), joined.word, 2)
        }
        guard heard.kind == nil, !heard.isNumber else { return nil }
        if let glued = self.glued(written, guesses: &guesses) { return (glued.text, glued.word, 1) }
        guard let single = self.guess(heard.spelling, guesses: &guesses) else { return nil }
        return (single.text, single.word, 1)
    }

    /// A dictionary word in the case it was heard in, spelled as the dictionary does.
    private func listed(_ spelling: String, as written: Substring? = nil) -> (text: String, word: Int)? {
        for list in self.lists {
            guard let form = list.index.form(spelling) else { continue }
            let word = list.start + form.word, forms = WordForms(self.words[word].text)
            // "Паски" are not several "ПАСК".
            guard form.ending.isEmpty || forms.stem != forms.stem.uppercased() else { return nil }
            // The ending keeps its "ё": "Ильёй".
            return (forms.text(with: written?.suffix(form.ending.count).lowercased() ?? form.ending), word)
        }
        return nil
    }

    /// The end of a word that was heard in two parts is easily lost: "0 паз" is no case form of "Нольпаза".
    private func ended(_ text: String, _ word: Int) -> String {
        let listed = self.words[word].text
        return listed == text + "а" ? listed : text
    }

    /// A name of two words is declined in both: "Нины Ефремцевой" is right when the list says "Нина Ефремцева".
    private static func declined(_ name: String, as heard: Substring) -> String {
        let listed = name.split(separator: " ", maxSplits: 1).map(String.init), first = WordDictionaryIndex.folded(heard)
        guard listed.count == 2, first != WordDictionaryIndex.folded(listed[0]), WordForms.isForm(first, of: listed[0]) else { return name }
        return (listed[0].first?.isUppercase == true ? heard.prefix(1).uppercased() + heard.dropFirst() : String(heard)) + " " + listed[1]
    }

    /// Two existing words rarely are one: together they have to be spelled just like a listed word, as "ноль паза" is.
    /// Another case form is taken only after "ноль": "с листа там" holds no "Листата".
    private func whole(_ first: Token, _ second: Token) -> (text: String, word: Int)? {
        let halves = [first.spelling, second.spelling]
        guard halves.allSatisfy({ $0.count > 2 }), !Self.isLatin(halves), let whole = self.listed(halves.joined()),
              !halves.contains(where: self.isHeardRight) else { return nil }
        return halves[0] == "ноль" || whole.text == self.words[whole.word].text ? whole : nil
    }

    /// Two English words are never joined: "it is an ace to" is no "Ацетон".
    private static func isLatin(_ halves: [String]) -> Bool { halves.allSatisfy { WordSounds($0)?.script == .latin } }

    /// Whether an English word stands before or after this one. There is no list of existing English words.
    private static func isBesideEnglish(_ position: Int, in tokens: [Token], of text: String) -> Bool {
        [position - 1, position].contains { first in
            guard first >= 0, first + 1 < tokens.count, self.isLinked(tokens[first], tokens[first + 1], by: " ", in: text) else { return false }
            return self.isLatin([tokens[first].spelling, tokens[first + 1].spelling])
        }
    }

    /// The dictionary word that two words sound like only together.
    private func joined(
        _ first: Token, _ second: Token, share: Double, guesses: inout [String: WordDictionaryIndex.Match?]
    ) -> WordDictionaryIndex.Match? {
        let halves = [first.spelling, second.spelling]
        // Nothing is counted by zero, but "3 соли" are three salts and no "Трисоль". A number after a word is its dose.
        let isAmount = second.isNumber || first.isNumber && second.kind == .word && first.spelling != "0"
        // "Не статин" must not become "Нистатин": a lost negation is worse than any misspelling.
        guard !isAmount, !halves.contains(where: { Self.negations.contains($0) || self.isHeardRight($0) }), !Self.isLatin(halves),
              let joined = self.guess(halves.joined(), share: share, guesses: &guesses) else { return nil }
        let apart = halves.compactMap { self.guess($0, guesses: &guesses)?.cost }.min() ?? .max
        return joined.cost + Self.clearLead <= apart ? joined : nil
    }

    /// A dictionary word written together with the word before it: "нашУрсосан", "гарантиейAsпенити" and "иаторвастатин".
    private func glued(_ heard: Substring, guesses: inout [String: WordDictionaryIndex.Match?]) -> (text: String, word: Int)? {
        func script(_ letter: Character?) -> WordSounds.Script? { letter.flatMap { WordSounds(String($0))?.script } }
        for start in heard.indices.dropFirst() {
            let before = heard[..<start], word = heard[start...], spelling = WordDictionaryIndex.folded(word)
            // Another alphabet or a capital letter shows where the space was lost.
            let isSeam = Set([before.last, word.first].compactMap(script)).count == 2
                || word.first?.isUppercase == true && (before.last?.isLowercase == true || word.dropFirst().first?.isLowercase == true)
            guard isSeam || before.count == 1 && spelling.count >= Self.shortestHeard, self.kind(String(before)) == .word,
                  // "Дамиром" is no "Д Амиром".
                  before.count > 1 || Self.wordsOfOneLetter.contains(before.lowercased()) else { continue }
            // Without such a sign only the exact word is taken for one.
            guard let found = isSeam ? self.guess(spelling, guesses: &guesses).map({ ($0.text, $0.word) }) : self.listed(spelling) else { continue }
            return (before + " " + found.0, found.1)
        }
        return nil
    }

    /// The right word in the case that was said, when the mishearing is known in another case. "ов" ends surnames, and
    /// "Данилов" is not "Данил". Neither is "Данилой", an ending that "Даниил" does not have. A word that is listed with an
    /// ending of its own, such as "Даниила" or "Янувия", may have any other.
    private func otherForm(of heard: String) -> (text: String, word: Int)? {
        let lists = self.lists.filter { !$0.heardStems.isEmpty }
        guard !lists.isEmpty else { return nil }
        for ending in WordForms.caseEndings where ending != "ов" && ending != "ев" && heard.hasSuffix(ending) {
            let start = String(heard.dropLast(ending.count))
            for list in lists {
                guard let stem = list.heardStems[start] else { continue }
                let word = list.start + stem.word, listed = self.words[word].text
                if listed != stem.text || WordForms(listed).endings.texts.contains(ending) { return (stem.text + ending, word) }
            }
        }
        return nil
    }

    /// Whether one of the characters is all that stands between two words.
    private static func isLinked(_ first: Token, _ second: Token, by links: String, in text: String) -> Bool {
        self.isLink(text[first.range.upperBound..<second.range.lowerBound], links)
    }

    /// The words of a phrase may be joined in several ways: "джи пи ти" and "джи-пи-ти".
    private static func isLink(_ gap: Substring) -> Bool { self.isLink(gap, " .-/&+'’") }

    private static func isLink(_ gap: Substring, _ links: String) -> Bool { gap.count == 1 && links.contains(gap[gap.startIndex]) }

    /// Whether an address is right as it stands: "hr@mail.ru" names no "HR", "https://asp.net" no ".NET", and Latin letters
    /// stay there for a word that the person writes in Russian ones ("info@lumeko.example", "github.com/lumeko").
    private static func isAddress(_ correction: Correction, in text: String) -> Bool {
        func letters(_ text: some StringProtocol) -> String { WordDictionaryIndex.folded(text).filter { $0.isLetter || $0.isNumber } }
        let place = correction.range, before = text[..<place.lowerBound].suffix(500), after = text[place.upperBound...].prefix(500)
        let isOtherScript = text[place].allSatisfy { $0.isASCII || !$0.isLetter } && correction.text.contains { $0.isLetter && !$0.isASCII }
        guard isOtherScript || letters(text[place]) == letters(correction.text) else { return false }
        let start = before[(before.lastIndex(where: \.isWhitespace) ?? before.startIndex)...], end = after.prefix { !$0.isWhitespace }
        if ["@", "://", "www."].contains(where: (start + end).lowercased().contains) { return true }
        guard isOtherScript else { return false }
        // Only a dot inside the word is its own: "apteca.ru" is a listed way to hear "Аптека.ру".
        let word = text[place].replacingOccurrences(of: "[A-Za-z0-9](.*[A-Za-z0-9])?", with: "aa", options: .regularExpression)
        return "\(start)\(word)\(end)".range(of: "[A-Za-z0-9][.][0-9]{0,2}[A-Za-z]", options: .regularExpression) != nil
    }

    /// The only dictionary word that is close enough, or nil when nothing is or two are. The same
    /// words return throughout a recording, so every spelling is looked for once.
    private func guess(
        _ heard: String, share: Double = 1, guesses: inout [String: WordDictionaryIndex.Match?]
    ) -> WordDictionaryIndex.Match? {
        guard let sounds = WordSounds(heard: heard), sounds.codes.count >= Self.shortestHeard else { return nil }
        let key = share == 1 ? heard : heard + "+\(share)"
        if let known = guesses[key] { return known }
        func limit(_ length: Int) -> Int { Int(Double(Self.limit(length)) * share) }
        // A word in Latin letters stands in no Russian case, so "Alexandra" is no "Александр". The last "e" of "metformine" may be silent.
        let isLatin = sounds.script == .latin, silent = isLatin && heard.hasSuffix("e") ? WordSounds(String(heard.dropLast())) : nil
        // A stem hardly outgrows the heard word, so a short word never needs the widest search.
        let maximum = limit(sounds.codes.count + 2) + Self.clearLead
        var seen: Set<Int> = []
        let matches = ([(sounds, .cyrillic), (sounds, .latin)] + (silent.map { [($0, .cyrillic)] } ?? []) as [(WordSounds, WordSounds.Script)])
            .flatMap { self.nearest($0, in: $1, asListed: isLatin, count: 2, within: maximum, costs: WordSounds.strict) }
            .sorted { ($0.cost, $0.word) < ($1.cost, $1.word) }
            .filter { seen.insert($0.word).inserted }
        let best = matches.first.flatMap { found in
            // Neither do Latin letters end one: "Asпениit" is "Аспенити".
            let isEndForeign = heard.last.flatMap { WordSounds(String($0))?.script } == .latin
            let best = isEndForeign ? .init(word: found.word, text: self.words[found.word].text, cost: found.cost, length: found.length) : found
            let isAlone = matches.count < 2 || matches[1].cost - best.cost >= Self.clearLead
            // Nobody mishears the end of "тропонинами" as "тропонинемии": that is another word.
            let endsAlike = heard.hasSuffix("ми") || !best.text.hasSuffix("ми")
            // There is no list of existing English words, so one of them has to sound just like the dictionary word.
            let isForeign = [sounds, WordSounds(best.text)].contains { $0?.script == .latin }
            return isAlone && endsAlike && best.cost <= limit(best.length) / (isForeign ? 2 : 1) ? best : nil
        }
        guesses[key] = .some(best)
        return best
    }

    /// The dictionary word a text already is, in whichever form it stands.
    func position(of text: String) -> Int? { self.position(ofForm: WordDictionaryIndex.folded(text)) }

    // MARK: - Suggestions

    /// What the person may have meant by a word they pointed at, the likeliest first. They decide, so
    /// a suggestion may come from the other alphabet and sound less alike than an automatic correction.
    func suggestions(for text: String, count: Int) -> [String] {
        let tokens = Self.tokens(in: text)
        let spelling = tokens.map { WordDictionaryIndex.folded(text[$0]) }
        let joined = spelling.joined()
        let known = self.word(heardAs: spelling.joined(separator: " ")).map { self.words[$0].text } ?? self.otherForm(of: joined)?.text
        let own = self.position(ofForm: joined), root = WordForms.root(of: joined)
        let limit = min(30, joined.count * (tokens.count == 1 && self.kind(text) != nil ? 2 : 4))
        // The same word with an ending that nobody listed is no suggestion.
        func isInvented(_ match: WordDictionaryIndex.Match) -> Bool {
            let listed = self.words[match.word].text
            return root != nil && match.text != listed && root == WordForms.root(of: WordDictionaryIndex.folded(listed))
        }
        let near = WordSounds(heard: joined).map { sounds in
            WordSounds.Script.allCases
                .flatMap { self.nearest(sounds, in: $0, count: count + 1, within: limit, costs: WordSounds.loose) }
                .filter { $0.word != own && !isInvented($0) }
                .sorted { ($0.cost, $0.word) < ($1.cost, $1.word) }
                .map { tokens.count == 2 ? Self.declined($0.text, as: text[tokens[0]]) : $0.text }
        }
        var seen: Set<String> = [WordDictionaryIndex.folded(text)]
        return ([known].compactMap { $0 } + (near ?? []))
            .filter { seen.insert(WordDictionaryIndex.folded($0)).inserted }
            .prefix(count).map { Self.capitalized($0, like: text[...]) }
    }

    /// The same for a word in its text. Recognition splits a word it does not know, so when the word and
    /// its neighbour sound like a dictionary word together, the place takes in both.
    func suggestions(at place: Range<String.Index>, in text: String, count: Int) -> (place: Range<String.Index>, words: [String]) {
        let tokens = Self.tokens(in: text).map {
            Token(range: $0, spelling: WordDictionaryIndex.folded(text[$0]), kind: self.kind(String(text[$0])))
        }
        // A word that already stands there with its sign, as ".NET" does, is no suggestion.
        func others(at place: Range<String.Index>) -> (place: Range<String.Index>, words: [String]) {
            let words = self.suggestions(for: String(text[place]), count: count + 1).filter { !Correction(range: place, text: $0, in: text[...]).isMade(in: text) }
            return (place, Array(words.prefix(count)))
        }
        guard let position = tokens.firstIndex(where: { $0.range == place }) else { return others(at: place) }
        var guesses: [String: WordDictionaryIndex.Match?] = [:]
        let pairs = [position - 1, position].filter { first in
            guard first >= 0, first + 1 < tokens.count, Self.isLinked(tokens[first], tokens[first + 1], by: " ", in: text) else { return false }
            let half = tokens[first], other = tokens[first + 1]
            if self.word(heardAs: half.spelling + " " + other.spelling) != nil { return true }
            // Two existing words rarely are one: together they have to sound just like it.
            return self.joined(half, other, share: half.kind == nil || other.kind == nil ? 1 : 0.4, guesses: &guesses) != nil
        }
        guard let first = pairs.first else { return others(at: place) }
        return others(at: tokens[first].range.lowerBound..<tokens[first + 1].range.upperBound)
    }

    // MARK: - Limits

    private static let negations: Set<String> = ["не", "ни"]
    private static let wordsOfOneLetter: Set<String> = ["а", "в", "и", "к", "о", "с", "у", "я"]
    private static let shortestHeard = 6
    private static let clearLead = 5

    /// Short words have near neighbours by chance, so only long ones may differ noticeably.
    private static func limit(_ length: Int) -> Int {
        switch length {
        case ..<6: 0
        case 6: 3
        case 7: 6
        case 8: 9
        case 9: 11
        case 10: 13
        case 11: 14
        default: 18
        }
    }

    // MARK: - Text

    /// Words with digits, inner hyphens and apostrophes and the signs of "C#" and "C++". Everything else in
    /// the text is kept as it is, and so are the labels cleanup leaves in place of private data, such as [ИМЯ].
    static func tokens(in text: String) -> [Range<String.Index>] {
        var tokens: [Range<String.Index>] = [], start: String.Index?, joint: String.Index?, next = text.startIndex
        for position in text.indices where position >= next {
            let character = text[position]
            if character == "[", let end = text[position...].prefix(60).firstIndex(of: "]") { next = end }
            if character.isLetter || character.isNumber {
                start = start ?? position
                joint = nil
            } else if start != nil, joint == nil, "-'’".contains(character) {
                joint = position
            } else if let first = start {
                var end = joint ?? position
                if joint == nil, "#+".contains(character) {
                    // "A+B" are two words.
                    let after = text[position...].firstIndex { !"#+".contains($0) } ?? text.endIndex
                    if after == text.endIndex || !text[after].isLetter && !text[after].isNumber { (end, next) = (after, after) }
                }
                tokens.append(first..<end)
                (start, joint) = (nil, nil)
            }
        }
        if let start { tokens.append(start..<(joint ?? text.endIndex)) }
        return tokens
    }

    /// Keeps a capital letter at the beginning of a sentence. A name stays as the dictionary writes it, and
    /// so does "iPhone". A word listed in small letters says nothing about capital ones: "МРТ" is right for "мрт".
    static func capitalized(_ word: String, like heard: Substring) -> String {
        guard !word.contains(where: \.isUppercase) else { return word }
        if heard.lowercased() == word { return String(heard) }
        return heard.first?.isUppercase == true ? word.prefix(1).uppercased() + word.dropFirst() : word
    }
}

nonisolated extension WordDictionaryCorrector.Correction {
    /// A text may hold signs and words that stand beside the place already: the dot of ".NET", the mark of "Yahoo!" or ".com" after
    /// "Booking". The place takes them in, or they would be written twice.
    init(range: Range<String.Index>, text: String, word: Int? = nil, in source: Substring) {
        self.init(range: Self.whole(range, of: text, in: source), text: text, word: word)
    }

    /// Only whole words and signs are taken in, a quote or a bracket together with its pair, and nothing when no sign is among them:
    /// "очень рад" typed for the "рад" of "очень рад" says it twice.
    private static func whole(_ range: Range<String.Index>, of text: String, in source: Substring) -> Range<String.Index> {
        let before = source[..<range.lowerBound], after = source[range.upperBound...]
        func isWord(_ character: Character?) -> Bool { character.map { $0.isLetter || $0.isNumber } ?? false }
        func isSame(_ part: Substring, _ beside: Substring) -> Bool { WordDictionaryIndex.folded(part) == WordDictionaryIndex.folded(beside) }
        guard text.count <= WordDictionaryFile.maximumLength, self.hasSign(text[...]), !isSame(text[...], source[range]) else { return range }
        let start = text.indices.last { index in
            let part = text[..<index]
            return isSame(part, before.suffix(part.count)) && !(isWord(part.first) && isWord(before.dropLast(part.count).last))
        } ?? text.startIndex
        let end = text[start...].indices.dropFirst().first { index in
            let part = text[index...]
            return isSame(part, after.prefix(part.count)) && !(isWord(part.last) && isWord(after.dropFirst(part.count).first))
        } ?? text.endIndex
        let first = text[..<start], last = text[end...], pairs = (text[start..<end] + source[range]).filter { "«»“”„\"()[]".contains($0) }
        guard self.hasSign(first) || self.hasSign(last), pairs.count.isMultiple(of: 2) else { return range }
        return source.index(range.lowerBound, offsetBy: -first.count)..<source.index(range.upperBound, offsetBy: last.count)
    }
}
