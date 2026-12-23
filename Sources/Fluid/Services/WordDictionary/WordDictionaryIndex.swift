import Foundation

/// Finds the dictionary words that sound closest to a heard one. Stems are sorted by sound, so words
/// that begin alike share the first steps of the comparison and the whole list is walked as one tree.
nonisolated struct WordDictionaryIndex: Sendable {
    struct Match: Equatable, Sendable {
        /// Position in the list the index was built from.
        var word: Int
        /// The dictionary spelling with the ending that was heard.
        let text: String
        let cost: Int
        /// Sounds in the unchanging part. The longer it is, the more of it may differ.
        let length: Int
    }

    private struct Row {
        let word: Int
        let forms: WordForms
        let start: Int
        let count: Int
        /// How many first sounds repeat the previous row, so they are not compared again.
        let shared: Int
    }

    private static let longestHeard = 40
    private static let longestStem = 60

    /// One alphabet of the list, sorted by sound.
    private struct Tree {
        var rows: [Row] = []
        var sounds: [UInt8] = []
    }

    private var trees: [WordSounds.Script: Tree] = [:]
    /// Words by their unchanging part: every case form is found without storing it. The parts of a word
    /// before its hyphens are listed too, without a position but with what follows them, because
    /// "Ростове-на-Дону" changes inside.
    private var stems: [String: [(word: Int?, endings: [String], rest: String?)]] = [:]

    init(_ words: [String]) {
        var found: [(sounds: WordSounds, word: Int, forms: WordForms)] = []
        found.reserveCapacity(words.count)
        for (position, word) in words.enumerated() {
            let forms = WordForms(word), stem = Self.folded(forms.stem)
            // The same word listed twice would compete with itself and stop every correction.
            guard !self.holds(stem, forms) else { continue }
            self.stems[stem, default: []].append((position, forms.endings.texts, nil))
            // "Нейросетей" may be listed as it was said, and "нейросети" is right as well.
            if let root = WordForms.root(of: Self.folded(word)), root != stem { self.stems[root, default: []].append((nil, [], nil)) }
            var part = word[...]
            while let hyphen = part.lastIndex(of: "-") {
                part = part[..<hyphen]
                let forms = WordForms(String(part)), rest = WordForms(String(word[hyphen...])).stem
                self.stems[Self.folded(forms.stem), default: []].append((nil, forms.endings.texts, Self.folded(rest)))
            }
            guard let sounds = WordSounds(forms.stem), sounds.codes.count <= Self.longestStem else { continue }
            found.append((sounds, position, forms))
        }
        found.sort { $0.sounds.codes.lexicographicallyPrecedes($1.sounds.codes) }
        for (script, found) in Dictionary(grouping: found, by: \.sounds.script) {
            var tree = Tree(), previous: [UInt8] = []
            for (sounds, word, forms) in found {
                let shared = zip(previous, sounds.codes).prefix { $0 == $1 }.count
                tree.rows.append(Row(word: word, forms: forms, start: tree.sounds.count, count: sounds.codes.count, shared: shared))
                tree.sounds += sounds.codes
                previous = sounds.codes
            }
            self.trees[script] = tree
        }
    }

    /// The spelling used to compare words: small letters, "ё" is the same as "е" and so are both apostrophes.
    static func folded(_ word: some StringProtocol) -> String {
        var letters = String.UnicodeScalarView()
        for letter in word.lowercased().unicodeScalars { letters.append(letter == "ё" ? "е" : letter == "’" ? "'" : letter) }
        return String(letters)
    }

    /// Whether the same word is listed, whatever its capital letters are.
    func holds(_ word: String) -> Bool {
        let forms = WordForms(word)
        return self.holds(Self.folded(forms.stem), forms)
    }

    private func holds(_ stem: String, _ forms: WordForms) -> Bool {
        self.stems[stem]?.contains { $0.word != nil && $0.endings == forms.endings.texts } ?? false
    }

    /// The dictionary word a folded spelling already belongs to, in any of its case forms.
    func position(ofForm folded: String) -> Int? { self.form(folded)?.word }

    /// The same with the ending the word stands in.
    func form(_ folded: String) -> (word: Int, ending: String)? {
        self.forms(of: folded) { listed, _, ending in
            listed.first { $0.word != nil && $0.endings.contains(ending) }?.word.map { ($0, ending) }
        }
    }

    /// Whether a spelling is a listed word with any Russian ending or a suffix after a hyphen. Such a word
    /// was heard right, even if its ending is not one the dictionary expects.
    func isHeardRight(_ folded: String) -> Bool { self.isHeardRight(folded, before: "") }

    private func isHeardRight(_ folded: String, before suffix: String) -> Bool {
        self.forms(of: folded) { listed, stem, ending in
            let listed = listed.filter { word in suffix.isEmpty || word.rest.map { Self.isForm(suffix, of: $0) } ?? true }
            let isForm = stem.count >= 5 && !ending.isEmpty && WordForms.anyEnding.contains(ending) && !listed.isEmpty
            return isForm || listed.contains { $0.endings.contains(ending) } ? true : nil
        } ?? folded.lastIndex(of: "-").map { self.isHeardRight(String(folded[..<$0]), before: folded[$0...] + suffix) } ?? false
    }

    private static func isForm(_ text: String, of stem: String) -> Bool { text.hasPrefix(stem) && WordForms.anyEnding.contains(String(text.dropFirst(stem.count))) }

    /// Cuts the spelling letter by letter and asks about every listed stem on the way.
    private func forms<Answer>(of folded: String, _ answer: ([(word: Int?, endings: [String], rest: String?)], Substring, String) -> Answer?) -> Answer? {
        var stem = Substring(folded), ending = ""
        for _ in 0...WordForms.longestEnding {
            if let listed = self.stems[String(stem)], let found = answer(listed, stem, ending) { return found }
            guard let last = stem.popLast() else { return nil }
            ending = String(last) + ending
        }
        return nil
    }

    /// Up to `count` different words of one alphabet, the closest first, none further than `maximum`, in any case form
    /// or only as they are listed.
    func nearest(
        _ heard: WordSounds, in script: WordSounds.Script? = nil, asListed: Bool = false, count: Int, within maximum: Int, costs prices: WordSounds.Costs
    ) -> [Match] {
        guard let tree = self.trees[script ?? heard.script] else { return [] }
        let letters = heard.codes, width = letters.count + 1
        guard !letters.isEmpty, letters.count <= Self.longestHeard else { return [] }
        let gaps = letters.indices.map { prices.gap(letters[$0], after: $0 > 0 ? letters[$0 - 1] : nil) }
        var best: [(row: Int, text: String, cost: Int)] = [], maximum = maximum
        // One line per sound of the stem: the cheapest way to turn its beginning into the heard one's.
        var lines = [Int](repeating: 0, count: width * (Self.longestStem + 1))
        for position in letters.indices { lines[position + 1] = lines[position] + gaps[position] }
        var ending = [Int](repeating: 0, count: width)
        var compared = 0, isTooFar = false
        for (position, row) in tree.rows.enumerated() {
            if isTooFar, row.shared >= compared { continue }
            compared = min(compared, row.shared)
            isTooFar = false
            while compared < row.count, !isTooFar {
                let code = tree.sounds[row.start + compared]
                let gap = prices.gap(code, after: compared > 0 ? tree.sounds[row.start + compared - 1] : nil)
                let above = compared * width, line = above + width, costs = Int(code) * WordSounds.size
                lines[line] = lines[above] + gap
                var least = lines[line]
                for letter in letters.indices {
                    let cost = min(
                        lines[above + letter + 1] + gap,
                        lines[line + letter] + gaps[letter],
                        lines[above + letter] + Int(prices.substitutions[costs + Int(letters[letter])])
                    )
                    lines[line + letter + 1] = cost
                    least = min(least, cost)
                }
                compared += 1
                isTooFar = least > maximum
            }
            guard !isTooFar else { continue }
            let last = row.count * width
            for (form, codes) in row.forms.endings.sounds.enumerated() where !asListed || form == row.forms.listed {
                for letter in 0..<width { ending[letter] = lines[last + letter] }
                for code in codes {
                    let gap = prices.gap(code, after: nil), costs = Int(code) * WordSounds.size
                    var diagonal = ending[0]
                    ending[0] += gap
                    for letter in letters.indices {
                        let cost = min(
                            ending[letter + 1] + gap,
                            ending[letter] + gaps[letter],
                            diagonal + Int(prices.substitutions[costs + Int(letters[letter])])
                        )
                        diagonal = ending[letter + 1]
                        ending[letter + 1] = cost
                    }
                }
                let cost = ending[width - 1]
                guard cost <= maximum else { continue }
                // Other forms of a word, and the same word listed in two forms, are one match.
                let text = row.forms.text(with: row.forms.endings.texts[form]), folded = Self.folded(text)
                func isSame(_ match: (row: Int, text: String, cost: Int)) -> Bool { match.row == position || Self.folded(match.text) == folded }
                guard !best.contains(where: { isSame($0) && $0.cost <= cost }) else { continue }
                best.removeAll(where: isSame)
                best.insert((position, text, cost), at: best.firstIndex { $0.cost > cost } ?? best.count)
                if best.count > count { best.removeLast() }
                if best.count == count { maximum = min(maximum, best[count - 1].cost) }
            }
        }
        return best.map { Match(word: tree.rows[$0.row].word, text: $0.text, cost: $0.cost, length: tree.rows[$0.row].count) }
    }
}
