import AppKit
import SwiftUI

/// Words that the reader searched for before this text opened. All their places in it are marked, and it opens at the
/// first of them. There a click plays and a double click corrects, as everywhere else in the text.
@MainActor final class TranscriptSearch {
    /// What to look for, the best first. A text is marked with the first of them that it has.
    private let choices: [[String]]
    /// How good the words are that the reader was led to. From then on they go where they like.
    private var ledTo: Int?
    /// How good the best words of a longer document are, once it was looked through. Worse ones in sight lead nobody.
    private var best: Int?
    private var texts: [(view: DictionarySelectableTextView, identity: String)] = []

    /// A page finds what was typed in its list as a whole.
    init(_ words: String) { self.choices = [[words]] }

    /// The search of the whole app also finds words that stand apart, and marks each of them in its results. One or two
    /// letters are everywhere, so they count only when nothing longer was typed.
    init(eachWordOf query: String) {
        let words = AppSearchSnippet.words(in: query)
        let telling = words.filter { $0.count > 2 || $0.contains(where: \.isNumber) }
        self.choices = [[words.joined(separator: " ")], telling.isEmpty ? words : telling]
    }

    /// The places in `text`, and how good they are: the first choice is 0.
    func places(in text: String) -> (choice: Int, ranges: [NSRange])? {
        for (choice, terms) in self.choices.enumerated() {
            let ranges = Self.ranges(of: terms, in: text)
            if !ranges.isEmpty { return (choice, ranges) }
        }
        return nil
    }

    /// The places of `terms` in `text`, by the same comparison that finds the meeting or the file in its list.
    nonisolated static func ranges(of terms: [String], in text: String) -> [NSRange] {
        // `localizedStandardRange` starts over with a copy of the rest after each place: seconds in a text of an hour.
        let text = text as NSString
        var ranges: [NSRange] = []
        for term in terms {
            var rest = NSRange(location: 0, length: text.length)
            while case let found = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: rest, locale: .current),
                  found.length > 0 {
                ranges.append(found)
                rest = NSRange(location: NSMaxRange(found), length: text.length - NSMaxRange(found))
            }
        }
        // One of the words can be a part of another.
        return ranges.sorted { $0.location < $1.location }.reduce(into: []) { places, next in
            if let last = places.last, next.location < NSMaxRange(last) {
                places[places.count - 1] = NSUnionRange(last, next)
            } else {
                places.append(next)
            }
        }
    }

    /// The part of a longer document to open at, unless the reader has been led to the words already. The rows in sight may
    /// have led them to worse ones before anybody looked through the rest, which only the first look can change.
    func firstPart(of texts: [String]) -> Int? {
        guard self.ledTo == nil || self.best == nil else { return nil }
        let found = texts.enumerated().compactMap { part, text in self.places(in: text).map { (part: part, choice: $0.choice) } }
        guard let first = found.min(by: { $0.choice < $1.choice }) else { return nil }
        self.best = first.choice
        guard first.choice < self.ledTo ?? .max else { return nil }
        self.ledTo = nil
        return first.part
    }

    /// Several paragraphs can show the words at the same time. The highest of the best is scrolled to.
    func lead(to text: DictionarySelectableTextView) {
        guard self.ledTo == nil else { return }
        // All of them have their places by then.
        if self.texts.isEmpty { DispatchQueue.main.async { self.leadToBest() } }
        self.texts.append((text, text.interactionIdentity))
    }

    private func leadToBest() {
        let shown = self.texts.filter { $0.view.window != nil && $0.view.interactionIdentity == $0.identity }.map { text, _ in
            (text: text, choice: self.places(in: text.string)?.choice ?? .max, top: text.convert(text.bounds, to: nil).maxY)
        }
        self.texts = []
        guard let first = shown.min(by: { ($0.choice, $1.top) < ($1.choice, $0.top) }), first.choice <= self.best ?? .max else { return }
        self.ledTo = first.choice
        first.text.scrollToSearchedWords()
        // A page that builds its rows on the way to this one puts it into the middle once more, and it can be longer than the page.
        let identity = first.text.interactionIdentity
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak text = first.text, choice = first.choice] in
            if self.ledTo == choice, let text, text.interactionIdentity == identity { text.scrollToSearchedWords() }
        }
    }
}

private struct TranscriptSearchKey: EnvironmentKey {
    static let defaultValue: TranscriptSearch? = nil
}

extension EnvironmentValues {
    var transcriptSearch: TranscriptSearch? {
        get { self[TranscriptSearchKey.self] }
        set { self[TranscriptSearchKey.self] = newValue }
    }
}

extension View {
    /// The texts in this view belong to `entry`, which was found with `words` in the list of its page. `elsewhere` tells,
    /// once, what it was found with in the search of the whole app, and is asked again when that has `opened` another result.
    func searched(for words: String, in entry: some Hashable, opened: Int = 0, elsewhere: @escaping () -> String? = { nil }) -> some View {
        self.modifier(SearchedTranscript(words: words.trimmingCharacters(in: .whitespacesAndNewlines), entry: entry, opened: opened, elsewhere: elsewhere))
    }
}

extension View {
    /// Rows out of sight are not built yet, so the first one with the words is asked for by its name.
    func scrolledToSearchedRow<ID: Hashable>(_ ids: [ID], texts: @escaping () -> [String]) -> some View {
        self.modifier(SearchedRow(ids: ids, texts: texts))
    }
}

private struct SearchedRow<ID: Hashable>: ViewModifier {
    let ids: [ID]
    let texts: () -> [String]
    @Environment(\.transcriptSearch) private var search

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content.task(id: self.search.map(ObjectIdentifier.init)) {
                guard let row = self.search?.firstPart(of: self.texts()) else { return }
                proxy.scrollTo(self.ids[row], anchor: .center)
            }
        }
    }
}

private struct SearchedTranscript: ViewModifier {
    let words: String
    let entry: AnyHashable
    /// SwiftUI asks this modifier only when one of its values is new, and the same note can be opened twice.
    let opened: Int
    let elsewhere: () -> String?
    @State private var last = Last()

    private final class Last {
        var words = "", entry: AnyHashable?, search: TranscriptSearch?, isFromElsewhere = false
    }

    func body(content: Content) -> some View {
        content.environment(\.transcriptSearch, self.search)
    }

    /// The same one until the reader opens another entry or searches for something else.
    private var search: TranscriptSearch? {
        let isOther = self.last.entry != self.entry
        if let query = self.elsewhere() {
            self.last.search = TranscriptSearch(eachWordOf: query)
            self.last.isFromElsewhere = true
        } else if isOther || self.last.words != self.words, isOther || !self.words.isEmpty || !self.last.isFromElsewhere {
            // A page empties its own field for what the search of the whole app has found. That is no other search.
            self.last.search = self.words.isEmpty ? nil : TranscriptSearch(self.words)
            self.last.isFromElsewhere = false
        }
        (self.last.entry, self.last.words) = (self.entry, self.words)
        return self.last.search
    }
}
