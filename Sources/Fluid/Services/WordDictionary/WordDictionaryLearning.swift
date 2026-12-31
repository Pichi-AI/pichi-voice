import Foundation
import PichiRussianMorphology

/// What a correction made by hand teaches the app: the right spelling and, when recognition wrote
/// something that is no word at all, what to replace by it from now on.
nonisolated enum WordDictionaryLearning {
    typealias Entry = SettingsStore.CustomDictionaryEntry

    struct Correction: Equatable, Sendable {
        /// What recognition wrote. An earlier correction may already have changed it.
        let heard: String
        var shown: String
        let written: String
        /// A capital letter here may only mark a new sentence.
        var startsSentence = false

        /// Whether the person wrote what recognition had written.
        var isPutBack: Bool {
            let heard = WordDictionaryLearning.bare(self.heard), written = WordDictionaryLearning.bare(self.written)
            return written == heard || self.startsSentence && written.dropFirst() == heard.dropFirst() && WordDictionaryLearning.isSame(written, heard)
        }
    }

    /// The person's own words, the newest first, after a correction, and the words it taught. Nothing is
    /// taught by a number or by one ordinary word in place of another. A recognized word that is put back is
    /// not changed again. `dictionary` holds the same own words before everything else it knows, and `active`
    /// before the lists that recordings are corrected by, when some are off.
    static func learn(
        _ correction: Correction, into entries: [Entry], from dictionary: WordDictionaryCorrector, active: WordDictionaryCorrector? = nil,
        confirmed: (Entry, String?) -> Void = { _, _ in }, isOrdinary: (String) -> Bool
    ) -> (entries: [Entry], words: [String]) {
        var entries = entries, words: [String] = []
        for part in self.parts(of: correction) {
            if part.isPutBack {
                if part.shown != part.heard { self.keep(part.written, in: &entries, from: active ?? dictionary) }
                continue
            }
            guard let word = self.learnOne(part, into: &entries, from: dictionary, confirmed: confirmed, isOrdinary: isOrdinary) else { continue }
            words.append(word)
        }
        return (entries, words)
    }

    // MARK: - One word

    private static let longestPhrase = 4
    private static let shortestHeard = 4

    /// Several words may hold several corrections, and each is judged by itself.
    private static func parts(of correction: Correction) -> [Correction] {
        let heard = self.words(correction.heard), shown = self.words(correction.shown), written = self.words(correction.written)
        func part(_ match: Match, shown: String) -> Correction {
            Correction(
                heard: self.phrase(heard[match.heard], of: correction.heard),
                shown: shown,
                written: self.phrase(written[match.written], of: correction.written),
                startsSentence: correction.startsSentence && match.written.lowerBound == 0
            )
        }
        guard correction.isPutBack else {
            let matches = self.terms(self.matches(heard, written), heard, written)
            if shown.count == heard.count { return matches.map { part($0, shown: self.phrase(shown[$0.heard], of: correction.shown)) } }
            return matches.map { part($0, shown: correction.shown) }.filter { !$0.isPutBack }
        }
        // What is put back differs only from what the app had written there.
        let start = zip(shown, written).prefix { $0 == $1 }.count
        let end = zip(shown.dropFirst(start).reversed(), written.dropFirst(start).reversed()).prefix { $0 == $1 }.count
        // Only something else was erased there, so the words that stay were heard right.
        let isErased = start + end == written.count
        let range = isErased ? 0..<written.count : start..<written.count - end
        let changed = isErased ? shown[...] : shown[start..<shown.count - end]
        return [part((range, range), shown: self.phrase(changed, of: correction.shown))]
    }

    /// Heard words and what was written for them.
    typealias Match = (heard: Range<Int>, written: Range<Int>)

    /// What was written for which heard words, in their order. Words erased or typed beside them belong to none, and what has
    /// nothing in common is one match as a whole: "COVID-19" for "ковид девятнадцать".
    static func matches(_ heard: [Substring], _ written: [Substring]) -> [Match] {
        let start = zip(heard, written).prefix { $0 == $1 }.count
        let end = zip(heard.dropFirst(start).reversed(), written.dropFirst(start).reversed()).prefix { $0 == $1 }.count
        func same(_ index: Int, _ other: Int) -> Match { (index..<index + 1, other..<other + 1) }
        // Whether a sign was written at one end that cannot be compared with the heard letters. An added letter of their own
        // alphabet does not make the erased word a part of this one: "омепразол" is written for "мепразол", not for "не мепразол".
        func isLonger(_ match: Match, at end: (String) -> Character?) -> Bool {
            let word = self.letters(heard[match.heard].joined()), text = self.letters(written[match.written].joined())
            guard text.count > word.count, let added = end(text), added != end(word) else { return false }
            return WordSounds(String(added))?.script != WordSounds(word)?.script
        }
        var alike = (0..<start).map { same($0, $0) }
        alike += self.alike(heard[start..<heard.count - end], written[start..<written.count - end])
        alike += (0..<end).map { same(heard.count - end + $0, written.count - end + $0) }
        var matches: [Match] = []
        for next in alike + [(heard.count..<heard.count, written.count..<written.count)] {
            var next = next
            let last = matches.last ?? (0..<0, 0..<0)
            let erased = last.heard.upperBound..<next.heard.lowerBound, typed = last.written.upperBound..<next.written.lowerBound
            // Another alphabet cannot be compared, but a number typed after a word was not heard in it: "Xarelto 20 mg".
            let name = typed.prefix { !self.isNumber(written[$0]) }, text = erased.count == 1 ? name : typed
            if erased.count == typed.count || erased.count == name.count {
                matches += zip(erased, typed).map(same)
            } else if !erased.isEmpty, !text.isEmpty {
                matches.append((erased, self.name(in: text, of: written, for: heard[erased])))
            } else if typed.isEmpty, isLonger(next, at: \.first) {
                // "эль карнитин" is "L-карнитин" as a whole.
                next.heard = erased.lowerBound..<next.heard.upperBound
            } else if typed.isEmpty, isLonger(last, at: \.last) {
                matches[matches.count - 1].heard = last.heard.lowerBound..<erased.upperBound
            }
            matches.append(next)
        }
        return matches.dropLast()
    }

    /// An ordinary word teaches nothing, so half of a term would be learned. A term in another alphabet that holds one stays
    /// whole: "pull request" for "пул реквест". With a comma between them, as in "мак, виндовс", they are two names.
    private static func terms(_ matches: [Match], _ heard: [Substring], _ written: [Substring]) -> [Match] {
        func isForeign(_ match: Match) -> Bool {
            let scripts = [heard[match.heard], written[match.written]].map { WordSounds(self.letters($0.joined()))?.script }
            return !scripts.contains(nil) && scripts[0] != scripts[1]
        }
        func isNext(_ next: Range<Int>, to last: Range<Int>, in words: [Substring]) -> Bool {
            guard last.upperBound == next.lowerBound else { return false }
            let first = words[last.upperBound - 1], second = words[next.lowerBound]
            return first.base[first.endIndex..<second.startIndex].allSatisfy(\.isWhitespace)
        }
        return matches.reduce(into: []) { terms, next in
            guard let last = terms.last, isForeign(last), isForeign(next), isNext(next.heard, to: last.heard, in: heard),
                  isNext(next.written, to: last.written, in: written) else { return terms.append(next) }
            let term = last.heard.lowerBound..<next.heard.upperBound
            guard term.count <= self.longestPhrase, heard[term].contains(where: { WordDictionaryCorrector.kind(String($0)) == .word })
            else { return terms.append(next) }
            terms[terms.count - 1] = (term, last.written.lowerBound..<next.written.upperBound)
        }
    }

    /// The typed words that name what was heard, in another alphabet as a rule: "Pichi" in "ООО Pichi" and in "Pichi Voice".
    private static func name(in typed: Range<Int>, of written: [Substring], for heard: ArraySlice<Substring>) -> Range<Int> {
        let word = self.letters(heard.joined()), script = WordSounds(word)?.script
        if let same = typed.first(where: { self.soundsSame(word, self.letters(String(written[$0]))) }) { return same..<same + 1 }
        // Words of the heard alphabet were compared already and are not alike.
        func isForeign(_ index: Int) -> Bool { WordSounds(self.letters(String(written[index]))).map { $0.script != script } ?? false }
        guard let start = typed.first(where: isForeign), let end = typed.last(where: isForeign) else { return typed }
        // A number belongs to a name of several words, and what follows it does not: "iPhone 15 Pro" for "айфон пятнадцать".
        let number = heard.count > 1 ? typed.last { $0 > start && self.isNumber(written[$0]) } : nil
        return start..<(number ?? end) + 1
    }

    /// Words that sound alike, found as the cheapest way to make one text of the other. A word erased or typed there costs its
    /// letters, and in a match a letter that was not heard costs two, so what was typed beside a word stays out of it. Of equal
    /// ways the one that puts more words in place of others is right, then the one with fewer words in a match: when the first
    /// of two neighbours that were heard alike becomes another word, the second one is still there as a whole.
    private static func alike(_ heard: ArraySlice<Substring>, _ written: ArraySlice<Substring>) -> [Match] {
        // A page pasted in place of a word is another text, and comparing it would take long.
        guard max(heard.count, written.count) <= 2 * self.longestPhrase else { return [] }
        let spoken = heard.map { self.letters(String($0)) }, typed = written.map { self.letters(String($0)) }
        var best: [[(cost: Int, matches: [Match])]] = []
        for i in 0...spoken.count {
            best.append([])
            for j in 0...typed.count {
                var way: (cost: Int, matches: [Match]) = (i + j == 0 ? 0 : .max, [])
                func take(_ cost: Int, after earlier: (cost: Int, matches: [Match]), _ match: [Match] = []) {
                    if earlier.cost + cost < way.cost { way = (earlier.cost + cost, earlier.matches + match) }
                }
                if i > 0 { take(spoken[i - 1].count * 100, after: best[i - 1][j]) }
                if j > 0 { take(typed[j - 1].count * 100, after: best[i][j - 1]) }
                if i > 0, j > 0 { take((spoken[i - 1].count + typed[j - 1].count) * 100 - 10, after: best[i - 1][j - 1]) }
                for first in max(0, i - self.longestPhrase)..<i {
                    // Recognition splits a word into different parts. The same word again is a neighbour.
                    guard !(first + 1..<i).contains(where: { self.isAlike(spoken[$0], spoken[first]) }) else { continue }
                    for second in max(0, j - self.longestPhrase)..<j {
                        let said = spoken[first..<i].joined(), text = typed[second..<j].joined(), further = i - first + j - second - 2
                        // Another number beside a word is another dose, however many digits both share.
                        guard further == 0 || self.keepsNumbers(heard.dropFirst(first).prefix(i - first), written.dropFirst(second).prefix(j - second))
                        else { continue }
                        let word = further > 0 ? WordSounds.spelledOut(said) : said
                        // A name in another alphabet shares no letters and has to sound exactly so: "Pichi" for "пичи".
                        let isName = further == 0 && word.count >= self.shortestHeard && self.soundsSame(word, text, abroad: 9)
                        guard isName || self.isAlike(word, text) else { continue }
                        let change = isName ? (missing: 0, extra: 0) : self.change(word, text)
                        take((change.missing + change.extra * 2) * 100 + further, after: best[first][second], [(
                            heard.startIndex + first..<heard.startIndex + i, written.startIndex + second..<written.startIndex + j
                        )])
                    }
                }
                best[i].append(way)
            }
        }
        return best[spoken.count][typed.count].matches
    }

    /// What was written for the heard words alone. A dose after a medicine, a company form before a name or a comma was
    /// not heard there, so it says nothing about the word.
    static func said(_ written: String, as heard: String) -> String {
        let heard = self.words(heard), words = self.words(written), matches = self.matches(heard, words)
        // What was written for a part of the heard words cannot take the place of them all.
        guard let first = matches.first, let last = matches.last, first.heard.lowerBound == 0, last.heard.upperBound == heard.count
        else { return self.bare(written) }
        return self.phrase(words[first.written.lowerBound..<last.written.upperBound], of: written)
    }

    /// Without its rule a word mostly stays as it was heard. It becomes the person's own when the app would still
    /// change it, and so does a name: it is somebody else's. Of several words each is judged by itself.
    private static func keep(_ heard: String, in entries: inout [Entry], from active: WordDictionaryCorrector) {
        var word = heard, isChanged = false
        while true {
            let hadRule = self.removeRule(for: word, from: &entries)
            if hadRule ? WordDictionaryCorrector.kind(word) == .name : isChanged {
                guard !entries.contains(where: { self.isSame($0.replacement, word) }) else { return }
                entries.insert(Entry(triggers: [], replacement: word), at: 0)
            }
            // "Жире" alone is no Jira, but after "в" it would be again.
            if active.isPlaced(word), !entries.contains(where: { self.isSame($0.replacement, word) }) {
                entries.insert(Entry(triggers: [], replacement: word), at: 0)
            }
            guard let change = active.replacingOwn(entries).corrections(in: heard).first else { return }
            (word, isChanged) = (String(heard[change.range]), true)
        }
    }

    private static func learnOne(
        _ correction: Correction, into entries: inout [Entry], from dictionary: WordDictionaryCorrector,
        confirmed: (Entry, String?) -> Void, isOrdinary: (String) -> Bool
    ) -> String? {
        let (shown, written) = (correction.shown, correction.written)
        let heardWords = self.words(correction.heard)[...], writtenWords = self.words(written)[...]
        guard shown != written, !correction.heard.isEmpty, written.contains(where: \.isLetter), written.count <= WordDictionaryFile.maximumLength,
              max(heardWords.count, writtenWords.count) <= self.longestPhrase, self.keepsNumbers(heardWords, writtenWords),
              !self.isAmount(written) else { return nil }
        let isPartOfName = !self.numbers(in: heardWords).isEmpty && self.numbers(in: writtenWords).isEmpty
        guard !isPartOfName || !self.isOrdinary(written, isOrdinary)
            && self.isAlike(self.letters(WordSounds.spelledOut(correction.heard)), self.letters(written)) else { return nil }
        let isOrdinary = isPartOfName ? { _ in false } : isOrdinary
        let isRespelled = self.isSame(shown, written)
        guard !isRespelled || !correction.startsSentence || shown.dropFirst() != written.dropFirst() else { return nil }

        var pair = (heard: correction.heard, word: written), isUnknown = isRespelled || dictionary.position(of: correction.heard) == nil
        var listed = dictionary.position(of: written).map { dictionary.words[$0].text }
        // "Романов" is a name of its own, though it could be a form of "Роман".
        if let first = listed, self.isSurname(written), !self.isSurname(first) { listed = nil }
        if let first = listed {
            guard let known = self.inForm(of: first, pair, { $0.word }) else { return nil }
            pair = (known.heard, isRespelled ? known.word : first)
        }
        var place = entries.firstIndex { self.isSame($0.replacement, pair.word) }
        // The person's own word is right, unless it is now corrected into one they did not have yet.
        if listed == nil, place == nil, !isUnknown, let position = dictionary.position(of: correction.heard),
           let own = entries.firstIndex(where: { self.isSame($0.replacement, dictionary.words[position].text) }),
           let known = self.inForm(of: entries[own].replacement, pair, { $0.heard }), self.isAlmost(known.heard, known.word),
           self.canReplace(known.heard, by: known.word, isOrdinary)
        {
            (pair, place, isUnknown) = (known, own, true)
        }
        // Any other listed word may be right elsewhere, so only a word nobody knows is replaced everywhere.
        let isRule = isUnknown && self.canReplace(pair.heard, by: pair.word, isOrdinary) && (listed != nil || self.isSameCase(pair.heard, pair.word))
        guard isRule || (listed == nil ? self.isWord(pair.word, for: correction.heard) && !self.isOrdinary(pair.word, isOrdinary) : isRespelled)
        else {
            // An existing spelling may be confirmed even when the heard word is ordinary.
            if let place, entries[place].replacement == pair.word { confirmed(entries[place], nil) }
            return nil
        }

        var entry = place.map { entries[$0] } ?? Entry(triggers: [], replacement: pair.word)
        entry.replacement = pair.word
        if let place { entries[place] = entry } else { entries.insert(entry, at: 0) }
        if isRule {
            for heard in [pair.heard, correction.heard] { self.removeRule(for: heard, from: &entries) }
            entries[place ?? 0].triggers.append(pair.heard)
        }
        // Report the exact entry and the rule in its listed form, even on a repeat.
        confirmed(entries[place ?? 0], isRule ? pair.heard : nil)
        return pair.word
    }

    /// A letter, a unit or a shortening such as "т.д." or "мкг" would only fill the list. A name such as "C#" or "ИМТ" has a
    /// capital letter.
    private static func isWord(_ word: String, for heard: String) -> Bool {
        let length = word.filter { $0 != "." }.count
        if word.contains(where: { $0.isUppercase || $0.isNumber }) { return length > 1 }
        let letters = self.letters(word), spoken = self.letters(heard)
        let isShortening = self.change(spoken, letters).extra == 0 && (letters.count <= 3 || letters.count * 2 <= spoken.count)
        return length > 2 && !isShortening
    }

    /// "850 мг" and "10-го" are no words, however they are spelled, while "1С" is a name.
    private static func isAmount(_ text: String) -> Bool {
        text.first?.isNumber == true && text.filter(\.isLetter).count <= 3 && text == text.lowercased()
    }

    /// "ов" ends surnames.
    private static func isSurname(_ word: String) -> Bool { word.hasSuffix("ов") || word.hasSuffix("ев") }

    /// What was heard and the right word in the form one of them is listed in: "Ефремову" and "Эфремову" become
    /// "Ефремов" and "Эфремов". Nil when they were not said in the same case.
    private static func inForm(
        of listed: String, _ pair: (heard: String, word: String), _ known: ((heard: String, word: String)) -> String
    ) -> (heard: String, word: String)? {
        if self.isSame(known(pair), listed) { return pair }
        guard let stems = WordForms.shared(pair.heard, pair.word) else { return nil }
        let ending = listed.dropFirst(known(stems).count)
        return self.isSame(known(stems) + ending, listed) ? (stems.heard + ending, stems.word + ending) : nil
    }

    @discardableResult
    private static func removeRule(for heard: String, from entries: inout [Entry]) -> Bool {
        let holders = entries.indices.filter { entries[$0].triggers.contains { self.isSame($0, heard) } }
        for index in holders { entries[index].triggers.removeAll { self.isSame($0, heard) } }
        return !holders.isEmpty
    }

    // MARK: - Judging a change

    /// A known word in one recording is no mistake in another, an abbreviation has many neighbours, and a
    /// different wording is not a mishearing. A name is replaced only by one that sounds the same.
    private static func canReplace(_ heard: String, by word: String, _ isOrdinary: (String) -> Bool) -> Bool {
        if self.isSpelledByEar(heard, for: word, isOrdinary) { return true }
        guard !self.isOrdinary(heard, isOrdinary), heard.count >= self.shortestHeard, heard != heard.uppercased(),
              WordDictionaryCorrector.capitalized(word, like: heard[...]) != heard,
              WordDictionaryCorrector.kind(heard) != .name || self.soundsSame(heard, word) else { return false }
        if let first = WordSounds(heard.filter(\.isLetter))?.script, let second = WordSounds(word.filter(\.isLetter))?.script, first != second {
            return true
        }
        return self.isAlike(self.letters(WordSounds.spelledOut(heard)), self.letters(word))
    }

    /// Capitals say that recognition did not know the word, and a name such as "GigaAM" is known by its consonants: "ГИГМ" and
    /// "GГМ" are both meant for it, while "МГУ" is an abbreviation of its own. "ЕКГ" and "ЭКГ" are two abbreviations.
    private static func isSpelledByEar(_ heard: String, for word: String, _ isOrdinary: (String) -> Bool) -> Bool {
        guard WordSounds.isCoined(word), WordSounds.isSpelledByEar(heard), !self.isSame(heard, word),
              let consonants = WordSounds.consonants(of: heard), consonants == WordSounds.consonants(of: word) else { return false }
        // A spelling checker passes over words in capitals, so it is asked about the small letters.
        return WordDictionaryCorrector.kind(heard) == nil && (WordSounds.respelled(heard.lowercased()) != nil || !isOrdinary(heard.lowercased()))
    }

    private static func letters(_ text: String) -> String { WordDictionaryIndex.folded(text).filter { $0.isLetter || $0.isNumber } }

    private static func isNumber(_ word: Substring) -> Bool { !word.contains(where: \.isLetter) && word.contains(where: \.isNumber) }

    /// The numbers, inside words as well: "500" and "0.5" of "500/0,5мг".
    private static func numbers(in words: ArraySlice<Substring>) -> [String] {
        words.flatMap { word in
            word.split { !$0.isNumber && $0 != "." && $0 != "," }.filter { $0.contains(where: \.isNumber) }.map { $0.replacingOccurrences(of: ",", with: ".") }
        }
    }

    /// Whether every number that was heard is there. Another one is another dose or date, never a misspelled one. Recognition
    /// writes a part of a name as a number, too, but only before the rest of it: "0 паза" is "Нольпаза", while "ксарелта 100" is
    /// "Ксарелто" and a dose.
    private static func keepsNumbers(_ heard: ArraySlice<Substring>, _ written: ArraySlice<Substring>) -> Bool {
        let spoken = self.numbers(in: heard), typed = self.numbers(in: written)
        return spoken.isEmpty || spoken == typed || typed.isEmpty && heard.first?.first?.isNumber == true
    }

    static func keepsNumbers(_ heard: String, _ written: String) -> Bool { self.keepsNumbers(self.words(heard)[...], self.words(written)[...]) }

    /// Close enough to be one word heard wrong.
    private static func isAlike(_ first: String, _ second: String) -> Bool {
        let most = (first.count + second.count) * 2
        return abs(first.count - second.count) * 5 <= most && self.difference(first, second) * 5 <= most
    }

    /// "Ефремов" and "Эфремов", "Данил" and "Даниил" or "Клод" and "Claude", but not "Алина" and "Алёна" or
    /// "Захаров" and "Сахаров". Alphabets spell one sound in many ways, so a name `abroad` may differ more.
    private static func soundsSame(_ heard: String, _ word: String, abroad most: Int = 20) -> Bool {
        let names = [heard, word].map { WordDictionaryIndex.folded($0).replacingOccurrences(of: "э", with: "е") }
        guard let sounds = WordSounds(names[0]), let script = WordSounds(names[1])?.script else { return false }
        let isTransliterated = script != sounds.script
        return WordDictionaryIndex([names[1]]).nearest(
            sounds, in: script, count: 1, within: isTransliterated ? most : 2, costs: isTransliterated ? WordSounds.loose : WordSounds.strict
        ).contains { $0.text == names[1] }
    }

    /// "Эфренцев" written for "Ефремцева" is another case of the name, and as a pair they would spoil every other one.
    private static func isSameCase(_ heard: String, _ word: String) -> Bool {
        guard let sounds = WordSounds(heard), sounds.script == .cyrillic, WordSounds(word)?.script == .cyrillic,
              let nearest = WordDictionaryIndex([word]).nearest(sounds, count: 1, within: 30, costs: WordSounds.loose).first else { return true }
        return self.isSame(nearest.text, word)
    }

    private static func isOrdinary(_ phrase: String, _ isOrdinary: (String) -> Bool) -> Bool {
        // The spelling checker of iOS accepts any capitals inside a word and letters of two alphabets, so it calls "GigaAM" and
        // "ГигM" ordinary ones.
        WordDictionaryCorrector.tokens(in: phrase).allSatisfy {
            !WordSounds.isCoined(phrase[$0]) && WordSounds.respelled(phrase[$0].lowercased()) == nil && isOrdinary(String(phrase[$0]))
        }
    }

    fileprivate static func isSame(_ first: String, _ second: String) -> Bool {
        WordDictionaryIndex.folded(first) == WordDictionaryIndex.folded(second)
    }

    /// One wrong, missing or extra letter.
    private static func isAlmost(_ first: String, _ second: String) -> Bool {
        self.difference(WordDictionaryIndex.folded(first), WordDictionaryIndex.folded(second)) <= 2
    }

    private static func difference(_ first: String, _ second: String) -> Int {
        let change = self.change(first, second)
        return change.missing + change.extra
    }

    /// Letters of the first text that the second one leaves out, and those it adds.
    private static func change(_ first: String, _ second: String) -> (missing: Int, extra: Int) {
        // A long text is another one, and comparing it would take long.
        guard first.count + second.count <= 1000 else { return (first.count, second.count) }
        let change = Array(second).difference(from: Array(first))
        return (change.removals.count, change.insertions.count)
    }

    private static let marks: Set<Character> = [
        ".", ",", ";", ":", "!", "?", "…", "\"", "'", "’", "«", "»", "“", "”", "„", "(", ")", "[", "]", "-", "\u{2013}", "\u{2014}",
    ]

    private static let pairs: [(opening: Character, closing: Character)] = [
        ("«", "»"), ("“", "”"), ("„", "“"), ("\"", "\""), ("(", ")"), ("[", "]"),
    ]

    /// Words with everything between them. A quote or a bracket that has its pair there is taken along.
    private static func phrase(_ words: ArraySlice<Substring>, of text: String) -> String {
        guard var start = words.first?.startIndex, var end = words.last?.endIndex else { return "" }
        func isSingle(_ mark: Character, without pair: Character) -> Bool {
            let marks = text[start..<end].filter { $0 == mark }.count
            return mark == pair ? marks % 2 == 1 : marks > text[start..<end].filter { $0 == pair }.count
        }
        while let mark = text[end...].first, self.pairs.contains(where: { $0.closing == mark && isSingle($0.opening, without: mark) }) {
            end = text.index(after: end)
        }
        while let mark = text[..<start].last, self.pairs.contains(where: { $0.opening == mark && isSingle($0.closing, without: mark) }) {
            start = text.index(before: start)
        }
        return String(text[start..<end])
    }

    /// The text without the punctuation around it.
    static func bare(_ text: String) -> String {
        let words = self.phrase(self.words(text)[...], of: text)
        return words.isEmpty ? text : words
    }

    /// Punctuation around a word is no part of it, except the dot of ".NET", the minus of "-5" and the last dot of "т.д.".
    private static func words(_ text: String) -> [Substring] {
        text.split(whereSeparator: \.isWhitespace).compactMap { part in
            guard let first = part.firstIndex(where: { !self.marks.contains($0) }), let last = part.lastIndex(where: { !self.marks.contains($0) })
            else { return nil }
            let before = part[..<first], after = part.index(after: last), word = part[first..<after]
            let isSigned = word.first?.isNumber == true && (before == "-" || before == "\u{2013}")
            let isShortened = part[after...].first == "." && word.contains(".") && word.split(separator: ".").allSatisfy { $0.count <= 2 && $0.allSatisfy(\.isLetter) }
            return part[(before == "." || isSigned ? part.startIndex : first)..<(isShortened ? part.index(after: after) : after)]
        }
    }
}
