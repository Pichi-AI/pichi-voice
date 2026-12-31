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
        self.lists = [List(words, kind: other.kind, isOwn: true)] + lists.map { list in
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

    func corrected(_ text: String, isRussian: Bool = true, isUnfinished: Bool = false) -> String {
        var result = "", end = text.startIndex
        for correction in self.corrections(in: text, isRussian: isRussian, isUnfinished: isUnfinished) {
            result += text[end..<correction.range.lowerBound] + correction.text
            end = correction.range.upperBound
        }
        return result + text[end...]
    }

    /// Words are compared by sound only in Russian speech: other languages have no list of existing words.
    /// While a text is still being heard, its last word may be only the beginning of one.
    func corrections(in text: String, isRussian: Bool = true, isUnfinished: Bool = false) -> [Correction] {
        let tokens = self.tokens(of: text, isRussian: isRussian)
        var corrections: [Correction] = [], guesses: [String: WordDictionaryIndex.Match?] = [:], position = 0, end = text.startIndex
        while position < tokens.count {
            guard let found = self.replacement(at: position, in: tokens, of: text, guesses: &guesses),
                  case let heard = tokens[position..<position + found.count],
                  case let range = heard[position].range.lowerBound..<heard[heard.endIndex - 1].range.upperBound,
                  !isUnfinished || range.upperBound < text.endIndex || !self.mayGoOn(heard.map(\.spelling)) else {
                position += 1
                continue
            }
            var listed = self.decided(found.text, found.word)
            listed.text = self.withoutRest(listed.text, of: listed.word, heard: heard, before: tokens[(position + found.count)...], in: text)
            let place = Correction(range: range, text: listed.text, in: text[end...]).range
            let correction = Correction(range: place, text: Self.capitalized(listed.text, like: text[place]), word: listed.word)
            if !correction.isMade(in: text), !Self.isAddress(correction, in: text),
               !Self.isCaseForm(correction, in: text) || self.isListedMishearing(heard) { corrections.append(correction) }
            end = correction.range.upperBound
            position = tokens[position...].firstIndex { $0.range.lowerBound >= end } ?? tokens.count
        }
        return corrections
    }

    /// The beginning of a name whose other words follow already is only its beginning: "юникредит" in "юникредит банках"
    /// is "ЮниКредит" and no "ЮниКредит Банк". A name that was said whole keeps all its words before another "банкам".
    private func withoutRest(_ text: String, of word: Int, heard: ArraySlice<Token>, before next: ArraySlice<Token>, in source: String) -> String {
        let written = text.split(separator: " "), listed = self.words[word].text.split(separator: " ").map(String.init)
        // A name with signs takes in what stands beside it already.
        guard heard.count < listed.count, written.count == listed.count, next.count >= listed.count - heard.count, !Correction.hasSign(text[...]) else { return text }
        let isSaid = zip(listed, heard + next).allSatisfy { part, token in
            token.spelling == WordDictionaryIndex.folded(part) || WordForms.isForm(token.spelling, of: part)
        }
        let rest = next.prefix(listed.count - heard.count)
        let isLinked = rest.indices.allSatisfy { index in
            let before = index == next.startIndex ? heard[heard.endIndex - 1] : next[index - 1]
            return Self.isLink(source[before.range.upperBound..<next[index].range.lowerBound], " -")
        }
        return isSaid && isLinked ? written.prefix(heard.count).joined(separator: " ") : text
    }

    /// Whether a list names these very words as a mishearing, which is always replaced.
    private func isListedMishearing(_ heard: ArraySlice<Token>) -> Bool {
        let phrase = Self.phrase(heard.map(\.spelling).joined(separator: " "))
        return self.lists.contains { $0.heard[phrase] != nil }
    }

    /// Whether another word begins with what was heard: "парацетам" is not "Пирацетам" but a "парацетамол" that has not
    /// been said to the end, and "фрагмен" is not "Фрагмин" but "фрагменты".
    private func mayGoOn(_ heard: [String]) -> Bool {
        let beginnings = [heard.joined(), heard.joined(separator: " ")], first = heard[0].prefix(1)
        func goesOn(_ word: String) -> Bool { beginnings.contains { word != $0 && word.hasPrefix($0) } }
        // Without an answer the text stays as recognized. A large dictionary is quick to pass by its first letters.
        return (try? RussianLexicon().hasLongerWord(beginningWith: beginnings[0])) ?? true
            || self.words.contains { WordDictionaryIndex.folded($0.text.prefix(1)) == first && goesOn(WordDictionaryIndex.folded($0.text)) }
            || self.lists.contains { $0.heard.keys.contains(where: goesOn) }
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
        private(set) var heardStems: [String: HeardStem] = [:]
        /// Listed names of several words by the unchanging part of the first one.
        private(set) var names: [String: [Name]] = [:]
        /// Words that are never ordinary ones, though the list of existing words has them: "Газпром", heard as "газпром".
        private(set) var alwaysNames: Set<Int> = []
        /// Ordinary words that are a name only after a certain word, which stays: "(в) магните" and "(в) максе".
        private(set) var placed: [String: [(before: String, word: Int)]] = [:]
        /// Words that the list knows only that way. Elsewhere "max" and "express" are no names.
        private(set) var onlyPlaced: Set<Int> = []
        /// Names with signs between their parts by the first one: "mymeet.ai", "1С:Предприятие" and "Rock & Roll".
        private(set) var signed: [String: [(spelling: String, text: String, count: Int, word: Int)]] = [:]
        /// The person's names with a capital inside by their consonants, see `WordSounds.consonants`.
        private(set) var coined: [[UInt8]: [Coined]] = [:]
        private(set) var longestHeard = 1

        init(_ words: [WordDictionaryFile.Word], kind: (String) -> RussianLexicon.Kind?, isOwn: Bool = false) {
            if isOwn {
                for (position, word) in words.enumerated() where WordSounds.isCoined(word.text) {
                    guard let consonants = WordSounds.consonants(of: word.text) else { continue }
                    self.coined[consonants, default: []].append(Coined(word, at: position))
                }
            }
            let said = words.enumerated().flatMap { position, word in
                (WordForms.isFixed(word) ? WordForms.firstCases(of: word.heardAs.filter { !$0.hasPrefix("(") }) : []).map { ($0, position) }
            }
            self.index = WordDictionaryIndex(words.map(\.text), said: said)
            for (position, word) in words.enumerated() {
                // A phrase is its own exact form: the words are looked up one by one otherwise. A list that tells after
                // which word it is a name says that it is an ordinary phrase elsewhere: "красное и белое".
                let isPhrase = (word.text.contains(" ") || word.text.contains("-") && Self.isName(word.text, kind: kind))
                    && !word.heardAs.contains { $0.hasPrefix("(") }
                if !word.heardAs.isEmpty, word.heardAs.allSatisfy({ $0.hasPrefix("(") }) { self.onlyPlaced.insert(position) }
                for heard in word.heardAs + (isPhrase ? [word.text] : []) {
                    var words = WordDictionaryCorrector.tokens(in: heard).map { WordDictionaryIndex.folded(heard[$0]) }
                    let before = heard.hasPrefix("(") && words.count > 1 ? words.removeFirst() : nil
                    let written = words.joined(separator: " "), spelling = WordDictionaryCorrector.phrase(written)
                    let parts = spelling.split(separator: " ").map(String.init)
                    self.longestHeard = max(self.longestHeard, parts.count)
                    if let before {
                        self.placed[spelling, default: []].append((before, position))
                        continue
                    }
                    guard !spelling.isEmpty, self.heard[spelling] == nil else { continue }
                    // The mishearing of one word may be an earlier one, which then stays as it is.
                    if let listed = self.index.position(ofForm: written), listed < position { continue }
                    self.heard[spelling] = position
                    if heard == word.text, heard.contains(" ") { self.addName(word.text, at: position); continue }
                    if written == WordDictionaryIndex.folded(word.text), heard != word.text { self.alwaysNames.insert(position) }
                    let kinds = parts.map(kind), isPhrase = kinds.count > 1, areOrdinary = kinds.allSatisfy { $0 == .word }
                    // "О зон" may be Ozon, but "о зоне" is ordinary speech, and so is "с лаком" beside "с лак".
                    let isOnlyExact = areOrdinary && (!isPhrase || kinds.count == 2 && WordDictionaryCorrector.functionWords.contains(parts[0]))
                    // "Тех долг" is one, while "тех долгов" is ordinary speech.
                    let isOnlyOne = areOrdinary && ["ех", "их", "ух", "ых"].contains(where: parts[0].hasSuffix)
                    guard !isOnlyExact, !WordForms.isFixed(word) || !word.heardAs.contains(where: { WordForms.isCase(spelling, of: $0) }),
                          let (stem, cases) = HeardStem.cases(
                              of: spelling, for: word, at: position, isName: !isPhrase && kinds[0] == .name, isOnlyOne: isOnlyOne
                          ),
                          // "Джипию" is a GPU, and "джипу" is a car.
                          !cases.isCut || kind(stem) != .word else { continue }
                    // "Гугл док" and "гугл доки" are both Google Docs, so "гугл доке" and "гугл доках" are as well.
                    if let known = self.heardStems[stem], known.word == position {
                        self.heardStems[stem]?.endings = known.endings.flatMap { endings in cases.endings.map { endings + $0 } }
                    } else if self.heardStems[stem] == nil {
                        self.heardStems[stem] = cases
                    }
                }
                guard Correction.hasSign(word.text[...]) else { continue }
                let places = WordDictionaryCorrector.tokens(in: word.text), parts = places.map { WordDictionaryIndex.folded(word.text[$0]) }
                let gaps = zip(places, places.dropFirst()).map { word.text[$0.upperBound..<$1.lowerBound] }
                guard gaps.contains(where: Correction.hasSign) else { continue }
                // The quotes of "«Дом.РФ»" are added only when the list says that the bare name is heard for it.
                let isHeard = self.heard[WordDictionaryCorrector.phrase(parts.joined(separator: " "))] == position && gaps.allSatisfy(WordDictionaryCorrector.isLink)
                let name = word.text[places[0].lowerBound..<places[places.count - 1].upperBound]
                self.signed[parts[0], default: []].append((WordDictionaryIndex.folded(name), isHeard ? word.text : String(name), parts.count, position))
            }
        }

        /// "Но-шпа" is meant by "но шпа" as well, while "но-соль" would be ordinary speech without its hyphen, and so would
        /// "Иван-чай" and "Роферон-А" in "Иван чай пьёт" and "роферон а потом".
        private static func isName(_ text: String, kind: (String) -> RussianLexicon.Kind?) -> Bool {
            let parts = text.lowercased().split(separator: "-").map(String.init)
            return parts.contains { kind($0) == nil } && !parts.contains(where: WordDictionaryCorrector.wordsOfOneLetter.contains)
        }

        private mutating func addName(_ text: String, at position: Int) {
            let name = Name(text, word: position)
            if name.parts.contains(where: { $0.endings.count > 1 }) { self.names[name.parts[0].folded, default: []].append(name) }
        }
    }

    /// A name such as "GigaAM", which recognition spells by ear.
    private struct Coined {
        let word: Int
        /// Whether a correction taught such a spelling, which tells it from a name with the same consonants.
        let isTaught: Bool
        /// Whether consonants alone may stand for it: "GGM". Recognition leaves the vowels out where letters are read out one by
        /// one, as at the end of "GigaAM". For "DeepSeek" it would be some other abbreviation.
        let hasInitials: Bool

        init(_ word: WordDictionaryFile.Word, at position: Int) {
            let consonants = WordSounds.consonants(of: word.text)
            let heard = word.heardAs.filter { WordSounds.isSpelledByEar($0) && WordSounds.consonants(of: $0) == consonants }
            self.word = position
            self.isTaught = !heard.isEmpty
            self.hasInitials = zip(word.text, word.text.dropFirst()).contains { $0.isUppercase && $1.isUppercase }
                || heard.contains { WordSounds($0)?.codes.count == consonants?.count }
        }
    }

    /// What is written for a mishearing that stands in another case.
    private struct HeardStem {
        /// The part of the listed word that stays.
        let text: String
        let word: Int
        /// The endings the mishearing may take, nil for any.
        fileprivate(set) var endings: [String]?
        /// "Slack", "Битрикс24" and "МТС" are written without the ending that was heard.
        let isFixed: Bool
        /// Whether the mishearing is an existing name, as "Данил" is for "Даниил". "Самаре" is no form of "самари".
        let isName: Bool
        /// Whether the mishearing was listed in another case than the first one, so its ending was cut off.
        let isCut: Bool

        /// The part of a mishearing that stays in its other cases, and what they stand for. `isOnlyOne` leaves the plural out.
        static func cases(
            of heard: String, for listedWord: WordDictionaryFile.Word, at position: Int, isName: Bool, isOnlyOne: Bool
        ) -> (stem: String, HeardStem)? {
            let word = listedWord.text, listed = WordForms(name: word), isFixed = WordForms.isFixed(listedWord), short = WordForms(partOfName: heard, isLast: true)
            // "Zoom" and "ЦОД" are short: "в зуме", "в цоде". "Мау" is no form of "ма".
            let isShort = heard.count == 3 && short.stem == heard && (isFixed || word == word.uppercased()), forms = isShort ? short : WordForms(heard)
            // Only the last word of several takes an ending: "в гит хабе", "в альфа банке".
            let endings = forms.endings.texts.filter { ending in
                (isFixed || listed.endings.texts.contains(ending)) && !((isFixed || isOnlyOne) && forms.isPlural(ending))
            }
            if isFixed || isShort || heard.contains(" "), endings.count > 1 {
                let text = isFixed ? word : listed.stem
                return (forms.stem, HeardStem(text: text, word: position, endings: endings, isFixed: isFixed, isName: isName, isCut: false))
            }
            guard !heard.contains(" ") else { return nil }
            // Learned from a place where it stood in another case, such as "слаке".
            // "Пиксо" is Pixso, and "пикса" is not. "Медси" has no other cases either.
            let isAlwaysTheSame = isFixed ? heard.hasSuffix("о") : listed.endings.texts.count == 1 && ["и", "о", "у", "э"].contains(where: word.hasSuffix)
            return isAlwaysTheSame ? nil : WordForms.shared(heard, isFixed ? heard : word).map {
                let endings = isFixed ? WordForms.singularEndings : nil
                return ($0.heard, HeardStem(text: isFixed ? word : $0.word, word: position, endings: endings, isFixed: isFixed, isName: isName, isCut: true))
            }
        }
    }

    /// A listed name of several words. Each may stand in its own case: "в Детском мире", "в Почте России". "Российские
    /// газеты" are several and no "Российская газета".
    private struct Name {
        let parts: [(forms: WordForms, folded: String, endings: [String])]
        let word: Int

        init(_ text: String, word: Int) {
            let words = text.split(separator: " ").map(String.init)
            self.word = word
            self.parts = words.enumerated().map { place, part in
                let forms = WordForms(partOfName: part, isLast: place == words.count - 1)
                return (forms, WordDictionaryIndex.folded(forms.stem), forms.endings.texts.filter { !forms.isPlural($0) })
            }
        }

        /// The name in the case the heard words stand in, nil when they are no form of it.
        func text(for heard: ArraySlice<Token>, in text: String) -> String? {
            guard heard.count == self.parts.count else { return nil }
            var words: [String] = []
            for (part, token) in zip(self.parts, heard) {
                let ending = String(token.spelling.dropFirst(part.folded.count))
                guard token.spelling.hasPrefix(part.folded), part.endings.contains(ending) else { return nil }
                words.append(part.forms.text(with: WordDictionaryCorrector.ending(ending, in: text[token.range])))
            }
            return words.joined(separator: " ")
        }
    }

    /// An ending the way it was written, because "ё" is looked up as "е": "Ильёй". Letters of the other alphabet are not kept.
    private static func ending(_ ending: String, in written: Substring?) -> String {
        guard let said = written?.suffix(ending.count).lowercased(), WordDictionaryIndex.folded(said) == ending else { return ending }
        return said
    }

    /// The words of a phrase are parted by spaces or hyphens: "гугл-календарь" is the listed "гугл календарь".
    private static func phrase(_ spelling: String) -> String {
        spelling.contains("-") ? spelling.replacingOccurrences(of: "-", with: " ") : spelling
    }

    /// The word a known mishearing stands for, unless that would change a word of an earlier list.
    private func word(heardAs spelling: String) -> Int? {
        let phrase = Self.phrase(spelling)
        guard let place = self.lists.firstIndex(where: { $0.heard[phrase] != nil }), let position = self.lists[place].heard[phrase] else { return nil }
        let word = self.lists[place].start + position
        return self.isKept(spelling, from: word, in: place) ? nil : word
    }

    /// The first of equal words, which decides about the spelling: a ready-made list knows that "слак" is "Slack", and the
    /// person writes "SLACK".
    private func first(_ word: Int) -> Int { self.lists.lazy.compactMap { self.equal(word, in: $0) }.first { $0 <= word } ?? word }

    /// A found name as the first list that has it writes it.
    private func decided(_ text: String, _ word: Int) -> (text: String, word: Int) {
        let first = self.first(word)
        return (first == word ? text : Self.respelled(text, as: self.words[first].text), first)
    }

    /// A form of a ready-made name in the letters of the person's one: "в СберБанке" for "в Сбербанке".
    private static func respelled(_ text: String, as listed: String) -> String {
        let places = Self.tokens(in: text), words = Self.tokens(in: listed).map { listed[$0] }
        guard places.count == words.count else { return text }
        var result = "", end = text.startIndex
        for (place, word) in zip(places, words) {
            let same = zip(WordDictionaryIndex.folded(text[place]), WordDictionaryIndex.folded(word)).prefix { $0 == $1 }.count, rest = text[place].dropFirst(same)
            let isInCapitals = same < word.count && !word.contains(where: \.isLowercase)
            result += text[end..<place.lowerBound] + word.prefix(same) + (isInCapitals ? rest.uppercased() : String(rest))
            end = place.upperBound
        }
        return result + text[end...]
    }

    /// The same word in a list, whatever its capital letters.
    private func equal(_ word: Int, in list: List) -> Int? {
        let spelling = WordDictionaryIndex.folded(self.words[word].text), found = list.index.position(ofForm: spelling).map { list.start + $0 }
        return found.flatMap { WordDictionaryIndex.folded(self.words[$0].text) == spelling ? $0 : nil }
    }

    /// The name that an ordinary word is after the one before it: "в Магните" for "в магните" and "в MAX" for "в максе".
    private func name(heardAs spelling: String, after before: Token, as heard: ArraySlice<Token>, in text: String) -> (text: String, word: Int)? {
        let phrase = Self.phrase(spelling), written = text[heard[heard.startIndex].range.lowerBound..<heard[heard.endIndex - 1].range.upperBound]
        for (place, list) in self.lists.enumerated() {
            guard let position = list.placed[phrase]?.first(where: { $0.before == before.spelling })?.word else { continue }
            let word = list.start + position
            if self.isKept(spelling, from: word, in: place) || self.hasRule(for: heard, before: place) { return nil }
            if list.index.form(phrase)?.word == position { return self.listed(phrase, as: written) }
            // "Перекрёсток" loses a vowel: "в Перекрёстке".
            let listed = self.words[word].text
            if WordForms.isForm(phrase, of: listed) { return (String(listed.prefix(1)) + written.lowercased().dropFirst(), word) }
            return (Name(listed, word: word).text(for: heard, in: text) ?? listed, word)
        }
        return nil
    }

    /// Whether a word that would be changed belongs to an earlier list. The same word there only decides about the spelling.
    private func isKept(_ spelling: String, from word: Int, in place: Int) -> Bool {
        guard place > 0 else { return false }
        let written = WordDictionaryIndex.folded(self.words[word].text).split(separator: " ")
        let changed = Self.phrase(spelling).split(separator: " ").filter { !written.contains($0) }.map(String.init) + [spelling]
        let same = self.first(word)
        return self.lists[..<place].contains { list in changed.contains { list.index.position(ofForm: $0).map { list.start + $0 != same } ?? false } }
    }

    /// Whether an earlier list writes something else for a part of a name that was heard right: the person who wants "особом" for
    /// "детском" gets it in "в детском мире" too.
    private func hasRule(for heard: ArraySlice<Token>, before place: Int) -> Bool {
        guard self.lists[..<place].contains(where: { !$0.heard.isEmpty }) else { return false }
        return heard.indices.contains { first in
            var phrase = ""
            return heard[first...].contains { token in
                phrase += (phrase.isEmpty ? "" : " ") + Self.phrase(token.spelling)
                return self.lists[..<place].contains { list in
                    list.heard[phrase].map { Self.phrase(WordDictionaryIndex.folded(self.words[list.start + $0].text)) != phrase } ?? false
                }
            }
        }
    }

    /// Whether a phrase is a listed name itself and a rule for one of its words comes first.
    private func isRuled(_ phrase: String, _ word: Int, as heard: ArraySlice<Token>) -> Bool {
        guard heard.count > 1, Self.phrase(WordDictionaryIndex.folded(self.words[word].text)) == Self.phrase(phrase),
              let place = self.lists.lastIndex(where: { $0.start <= word }) else { return false }
        return self.hasRule(for: heard, before: place)
    }

    private func isHeardRight(_ spelling: String) -> Bool { self.lists.contains { $0.index.isHeardRight(spelling) } }

    private func isOnlyPlaced(_ word: Int) -> Bool { self.lists.contains { $0.onlyPlaced.contains(word - $0.start) } }

    /// What a heard word is looked up by. A name that recognition does not know it may write with letters of both alphabets:
    /// "DNС" is "днс", "Zoomе" is "зуме" and "WhatsAppе" is "WhatsApp" with a Russian ending.
    private func spelling(of word: Substring) -> String {
        let folded = WordDictionaryIndex.folded(word)
        guard let respelled = WordSounds.respelled(folded) else { return folded }
        let name = String(folded.prefix { $0.isASCII })
        let isName = name.count > 2 && WordForms.singularEndings.contains(String(folded.dropFirst(name.count))) && self.position(ofForm: name) != nil
        return [folded, isName ? name : nil, respelled].compactMap { $0 }.first(where: self.isKnown) ?? folded
    }

    private func isKnown(_ spelling: String) -> Bool {
        self.word(heardAs: spelling) != nil || self.position(ofForm: spelling) != nil || self.otherForm(of: spelling) != nil
    }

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
                let word = list.start + match.word, text = self.words[word].text
                (match.text, match.word) = self.decided(match.text, word)
                // Two equal words would compete. The person's one may be heard as only the ready-made list knows.
                if match.word != word, let own = found.firstIndex(where: { $0.word == match.word }) {
                    if match.cost < found[own].cost { found[own] = match }
                } else if match.word != word || !self.lists[..<place].contains(where: { $0.index.holds(text) }) {
                    found.append(match)
                }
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
            Token(range: $0, spelling: self.spelling(of: text[$0]), kind: isRussian ? self.kind(String(text[$0])) : .word)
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
        let name = self.name(at: position, in: tokens, of: text)
        let before = position > 0 && self.lists.contains { !$0.placed.isEmpty }
            && Self.isLinked(tokens[position - 1], tokens[position], by: " ", in: text) ? tokens[position - 1] : nil
        for (count, phrase) in phrases.enumerated().reversed() {
            // The person's own "Дом.РФ" is no mishearing of a "ДОМ.РФ" that another list holds.
            if let word = self.word(heardAs: phrase), count > 0 || word < tokens[position].name?.word ?? .max,
               !self.isRuled(phrase, word, as: tokens[position...position + count]) {
                // "И венты" are "ивенты" heard in two parts, and no single "ивент".
                let parted = count > 0 ? self.listed(phrase.replacingOccurrences(of: " ", with: "")) : nil
                return (parted.flatMap { $0.word == word ? $0.text : nil } ?? self.words[word].text, word, count + 1)
            }
            if count == 0, let name = tokens[position].name { return (name.text, name.word, 1) }
            if let before, let found = self.name(heardAs: phrase, after: before, as: tokens[position...position + count], in: text) {
                return (found.text, found.word, count + 1)
            }
            if let name, name.count == count + 1 { return name }
            if count > 0 || phrase.contains("-"), let form = self.otherForm(of: phrase) { return (form.text, form.word, count + 1) }
        }
        let heard = tokens[position]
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
        if heard.kind == .word, let name = self.alwaysName(heard.spelling, as: written) { return (name.text, name.word, 1) }
        guard heard.kind != .word || canJoin else { return following.flatMap { self.whole(heard, $0) }.map { (self.ended($0.text, $0.word), $0.word, 2) } }
        // A word that was heard right is only written as listed: "Ксарелто" for "ксарелто".
        if self.isHeardRight(heard.spelling) {
            guard heard.kind != .word, let listed = self.listed(heard.spelling, as: written), !self.isOnlyPlaced(listed.word) else { return nil }
            // "Keep it simple" and "It depends" hold no "IT", while "Github actions" names the listed "GitHub".
            let isOrdinary = written == heard.spelling || written.dropFirst() == heard.spelling.dropFirst() && listed.text == listed.text.uppercased()
            return isOrdinary && Self.isBesideEnglish(position, in: tokens, of: text) ? nil : (listed.text, listed.word, 1)
        }
        if heard.kind != .word, let form = self.otherForm(of: heard.spelling, isName: heard.kind == .name) { return (form.text, form.word, 1) }
        if canJoin, let following, let joined = self.joined(heard, following, share: 0.7, guesses: &guesses) {
            return (Self.declined(self.ended(joined.text, joined.word), as: written), joined.word, 2)
        }
        guard heard.kind == nil, !heard.isNumber else { return nil }
        if let name = self.coined(written), !Self.isLatin([heard.spelling]) || !Self.isBesideEnglish(position, in: tokens, of: text) {
            return (self.words[name].text, name, 1)
        }
        // English speech holds no words of the list: "it doesn't matter" is no "Mattermost" and "Sprint Planning" no
        // "планинг". "Sergey Ivanov" are two names when the list knows both.
        let isEnglish = Self.isLatin([heard.spelling]) && Self.isBesideEnglish(position, in: tokens, of: text)
        guard !isEnglish || self.isBesideName(position, in: tokens, of: text, guesses: &guesses) else { return nil }
        if let glued = self.glued(written, guesses: &guesses) { return (glued.text, glued.word, 1) }
        guard let single = self.guess(heard.spelling, guesses: &guesses) else { return nil }
        return (single.text, single.word, 1)
    }

    /// The person's own name that recognition spelled by ear, when only one can be meant.
    private func coined(_ written: Substring) -> Int? {
        guard self.lists.contains(where: { !$0.coined.isEmpty }), WordSounds.isSpelledByEar(written),
              let consonants = WordSounds.consonants(of: written) else { return nil }
        let isInitials = WordSounds(heard: String(written))?.codes.count == consonants.count
        let names = self.lists.flatMap { list in (list.coined[consonants] ?? []).map { (name: $0, word: list.start + $0.word) } }
            .filter { !isInitials || $0.name.hasInitials }
        let taught = names.filter(\.name.isTaught), found = taught.isEmpty ? names : taught
        return found.count == 1 ? found[0].word : nil
    }

    /// Whether this foreign word and the one beside it are two listed names, both written with a capital letter.
    private func isBesideName(
        _ position: Int, in tokens: [Token], of text: String, guesses: inout [String: WordDictionaryIndex.Match?]
    ) -> Bool {
        for place in position - 1...position + 1 where tokens.indices.contains(place) && Self.isLatin([tokens[place].spelling]) {
            guard text[tokens[place].range].first?.isUppercase == true,
                  let name = self.listed(tokens[place].spelling)?.text ?? self.guess(tokens[place].spelling, guesses: &guesses)?.text,
                  name.first?.isUppercase == true else { return false }
        }
        return true
    }

    /// A dictionary word in the case it was heard in, spelled as the dictionary does.
    private func listed(_ spelling: String, as written: Substring? = nil) -> (text: String, word: Int)? {
        for list in self.lists {
            guard let form = list.index.form(spelling) else { continue }
            let word = list.start + form.word, listed = self.words[word].text, forms = WordForms(listed)
            if WordDictionaryIndex.folded(listed) == spelling { return (listed, word) }
            // "Паски" are not several "ПАСК", while "в сдэке" is "в СДЭКе".
            guard form.ending.isEmpty || forms.stem != forms.stem.uppercased() || !WordForms.isFixed(self.words[word]) else { return nil }
            return (forms.text(with: Self.ending(form.ending, in: written)), word)
        }
        return nil
    }

    /// The same for a word that a list calls a name in any place, though it is an existing word: "Газпрома" for "газпрома".
    private func alwaysName(_ spelling: String, as written: Substring) -> (text: String, word: Int)? {
        // Unless the list tells after which word a form is one: "в госте" is "в ГОСТе", and "о госте" is about a guest.
        guard self.lists.contains(where: { !$0.alwaysNames.isEmpty }), !self.lists.contains(where: { $0.placed[spelling] != nil }),
              let name = self.listed(spelling, as: written) else { return nil }
        return self.lists.contains { $0.alwaysNames.contains((self.equal(name.word, in: $0) ?? name.word) - $0.start) } ? name : nil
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
              !halves.contains(where: self.isHeardRight), !self.isOnlyPlaced(whole.word) else { return nil }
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
        // "Не статин" must not become "Нистатин", nor "без нала" "безнала": a lost negation is worse than any misspelling.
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
            guard let found = isSeam ? self.guess(spelling, guesses: &guesses).map({ ($0.text, $0.word) }) : self.listed(spelling),
                  !self.isOnlyPlaced(found.1),
                  // "Спинговать" is a verb of its own and no "с пинговать".
                  !["в", "о", "с", "у"].contains(before.lowercased()) || !WordForms(self.words[found.1].text).isVerb else { continue }
            return (before + " " + found.0, found.1)
        }
        return nil
    }

    /// The right word in the case that was said, when the mishearing is known in another case. "ов" ends surnames, and
    /// "Данилов" is not "Данил". Neither is "Данилой", an ending that "Даниил" does not have. A word that is listed with an
    /// ending of its own, such as "Даниила" or "Янувия", may have any other.
    private func otherForm(of spelling: String, isName: Bool = false) -> (text: String, word: Int)? {
        guard self.lists.contains(where: { !$0.heardStems.isEmpty }) else { return nil }
        let heard = Self.phrase(spelling), isPhrase = heard.contains(" ")
        for ending in WordForms.caseEndings where isPhrase || ending != "ов" && ending != "ев" {
            guard heard.hasSuffix(ending) else { continue }
            let start = String(heard.dropLast(ending.count))
            for (place, list) in self.lists.enumerated() {
                guard let stem = list.heardStems[start], stem.isName || !isName, stem.endings?.contains(ending) ?? true else { continue }
                let word = list.start + stem.word, listed = self.words[word].text
                guard stem.isFixed || stem.endings != nil || listed != stem.text || WordForms(listed).endings.texts.contains(ending),
                      !isPhrase || !self.isKept(spelling, from: word, in: place) else { continue }
                return (stem.isFixed ? stem.text : stem.text + ending, word)
            }
        }
        return nil
    }

    /// A listed name of several words in the case it was said in. Such words were heard right, and only capital letters
    /// are missing: "в детском мире".
    private func name(at position: Int, in tokens: [Token], of text: String) -> (text: String, word: Int, count: Int)? {
        var found: (text: String, word: Int, count: Int)?
        for (place, list) in self.lists.enumerated() where !list.names.isEmpty {
            var stem = Substring(tokens[position].spelling)
            for _ in 0...WordForms.longestEnding where !stem.isEmpty {
                for name in list.names[String(stem)] ?? [] where name.parts.count > found?.count ?? 0 && position + name.parts.count <= tokens.count {
                    let heard = tokens[position..<position + name.parts.count]
                    guard let said = name.text(for: heard, in: text),
                          heard.indices.dropFirst().allSatisfy({ Self.isLinked(tokens[$0 - 1], tokens[$0], by: " ", in: text) }),
                          !self.hasRule(for: heard, before: place) else { continue }
                    found = (said, list.start + name.word, heard.count)
                }
                stem = stem.dropLast()
            }
        }
        return found
    }

    /// Whether one of the characters is all that stands between two words.
    private static func isLinked(_ first: Token, _ second: Token, by links: String, in text: String) -> Bool {
        self.isLink(text[first.range.upperBound..<second.range.lowerBound], links)
    }

    /// The words of a phrase may be joined in several ways: "джи пи ти" and "джи-пи-ти".
    private static func isLink(_ gap: Substring) -> Bool { self.isLink(gap, " .-/&+'’") }

    private static func isLink(_ gap: Substring, _ links: String) -> Bool { gap.count == 1 && links.contains(gap[gap.startIndex]) }

    /// "Из Т-БАНКа" is as right as "из СДЭКа", though names in capitals are listed without endings.
    private static func isCaseForm(_ correction: Correction, in text: String) -> Bool {
        guard let last = correction.text.last, last.isUppercase, WordForms.canTakeEnding(last), text[correction.range].hasPrefix(correction.text) else { return false }
        return WordForms.singularEndings.contains(String(text[correction.range].dropFirst(correction.text.count)))
    }

    /// Whether an address is right as it stands. One with "@", "://" or "www." is never changed, in either alphabet: a listed
    /// name in "user@зум.рф" would lead elsewhere. In another one Latin letters stay for a word that the person writes in
    /// Russian ones ("github.com/lumeko"), and so does a Russian letter among them: "DNС.ru" is no "DNS.ru".
    private static func isAddress(_ correction: Correction, in text: String) -> Bool {
        let place = correction.range, before = text[..<place.lowerBound].suffix(500), after = text[place.upperBound...].prefix(500)
        let start = before[(before.lastIndex(where: \.isWhitespace) ?? before.startIndex)...], end = after.prefix { !$0.isWhitespace }
        if ["@", "://", "www."].contains(where: (start + end).lowercased().contains) { return true }
        func isOther(_ letter: Character) -> Bool { !letter.isASCII && letter.isLetter }
        let written = text[place], isMixed = written.split { !$0.isLetter }.contains { $0.contains(where: isOther) && !$0.allSatisfy(isOther) }
        let isRewritten = isMixed || !written.contains(where: isOther) && correction.text.contains(where: isOther)
        guard isRewritten else { return false }
        // Only a dot inside the word is its own: "apteca.ru" is a listed way to hear "Аптека.ру".
        let word = isMixed ? "aa" : written.replacingOccurrences(of: "[A-Za-z0-9](.*[A-Za-z0-9])?", with: "aa", options: .regularExpression)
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
            let best = isEndForeign ? found.asListed(self.words[found.word].text) : found
            let isAlone = matches.count < 2 || matches[1].cost - best.cost >= Self.clearLead
            // Nobody mishears the end of "тропонинами" as "тропонинемии": that is another word, and so is the adjective
            // "продакшенный" beside "продакшены".
            let endsAlike = (heard.hasSuffix("ми") || !best.said.hasSuffix("ми"))
                && (!Self.adjectiveEndings.contains(where: heard.hasSuffix) || Self.adjectiveEndings.contains(where: best.said.hasSuffix))
            // There is no list of existing English words, so one of them has to sound just like the dictionary word.
            let isForeign = sounds.script == .latin || best.script == .latin
            let isClose = best.cost <= limit(best.length) / (isForeign ? 2 : 1)
            return isAlone && endsAlike && isClose && !best.isSeveral && !self.isOnlyPlaced(best.word) ? best : nil
        }
        guesses[key] = .some(best)
        return best
    }

    /// The dictionary word a text already is, in whichever form it stands.
    func position(of text: String) -> Int? { self.position(ofForm: WordDictionaryIndex.folded(text)) }

    /// Whether a list takes these words for a name after a certain word: "жире" after "в".
    func isPlaced(_ text: String) -> Bool {
        let phrase = Self.phrase(Self.tokens(in: text).map { WordDictionaryIndex.folded(text[$0]) }.joined(separator: " "))
        return self.lists.contains { $0.placed[phrase] != nil }
    }

    // MARK: - Suggestions

    /// What the person may have meant by a word they pointed at, the likeliest first. They decide, so
    /// a suggestion may come from the other alphabet and sound less alike than an automatic correction.
    func suggestions(for text: String, count: Int) -> [String] {
        let tokens = Self.tokens(in: text)
        let spelling = tokens.map { self.spelling(of: text[$0]) }
        let joined = spelling.joined()
        let phrase = spelling.joined(separator: " ")
        let form = self.word(heardAs: phrase).map { (self.words[$0].text, $0) } ?? self.otherForm(of: phrase) ?? self.otherForm(of: joined)
        let known = form.map { self.decided($0.0, $0.1).text }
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
        // "Лента" is an ordinary word as well, so only the person can tell that "в ленте" is a shop.
        let name = tokens.count == 1 ? self.listed(joined, as: text[tokens[0]])?.text : nil
        let isSmall = name.map { $0 != text && $0.contains(where: \.isUppercase) && $0.lowercased() == text } ?? false
        var seen: Set<String> = [WordDictionaryIndex.folded(text)]
        return ((isSmall ? [name] : []).compactMap { $0 } + ([known].compactMap { $0 } + (near ?? []))
            .filter { seen.insert(WordDictionaryIndex.folded($0)).inserted })
            .prefix(count).map { Self.capitalized($0, like: text[...]) }
    }

    /// The same for a word in its text. Recognition splits a word it does not know, so when the word and
    /// its neighbour sound like a dictionary word together, the place takes in both.
    func suggestions(at place: Range<String.Index>, in text: String, count: Int) -> (place: Range<String.Index>, words: [String]) {
        let tokens = Self.tokens(in: text).map {
            Token(range: $0, spelling: self.spelling(of: text[$0]), kind: self.kind(String(text[$0])))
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
            let phrase = half.spelling + " " + other.spelling
            if self.word(heardAs: phrase) != nil || self.otherForm(of: phrase) != nil { return true }
            // Two existing words rarely are one: together they have to sound just like it.
            return self.joined(half, other, share: half.kind == nil || other.kind == nil ? 1 : 0.4, guesses: &guesses) != nil
        }
        guard let first = pairs.first else { return others(at: place) }
        return others(at: tokens[first].range.lowerBound..<tokens[first + 1].range.upperBound)
    }

    // MARK: - Limits

    private static let negations: Set<String> = ["без", "не", "ни"]
    private static let wordsOfOneLetter: Set<String> = ["а", "в", "и", "к", "о", "с", "у", "я"]
    /// Words that stand before any other one.
    private static let functionWords = Self.wordsOfOneLetter.union([
        "без", "бы", "во", "вы", "да", "для", "до", "его", "ее", "за", "из", "или", "их", "как", "ко", "мы", "на", "над", "не", "ни", "но",
        "об", "он", "от", "по", "под", "при", "про", "со", "то", "ты", "что", "это",
    ])
    private static let adjectiveEndings = ["ый", "ая", "ое", "ые", "ого", "ому", "ую", "ых"]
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
